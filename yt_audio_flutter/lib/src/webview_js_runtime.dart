import 'dart:async';
import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:yt_audio/yt_audio.dart';

const _channel = 'YtaBridge';

/// Host page. All solver code runs inside a Web Worker: the YouTube player
/// script executed by the solver must not see `window`/`document` (it can
/// reset the page), and the worker keeps heavy parsing off the page thread.
const _html = '''
<!DOCTYPE html><html><head><script>
const workerSrc = `
const indirectEval = eval;
self.onmessage = (e) => {
  const { id, code } = e.data;
  let out;
  try {
    const r = indirectEval(code);
    out = { id, ok: true, result: typeof r === "string" ? r : JSON.stringify(r ?? null) };
  } catch (err) {
    out = { id, ok: false, error: String((err && err.stack) || err) };
  }
  self.postMessage(out);
};`;
const worker = new Worker(URL.createObjectURL(new Blob([workerSrc], { type: "text/javascript" })));
worker.onmessage = (e) => $_channel.postMessage(JSON.stringify(e.data));
worker.onerror = (e) => $_channel.postMessage(JSON.stringify({ id: -1, ok: false, error: String(e.message || e) }));
function __ytaSend(id, code) { worker.postMessage({ id, code }); }
$_channel.postMessage(JSON.stringify({ id: -2, ok: true, result: "ready" }));
</script></head><body></body></html>
''';

/// [JsRuntime] backed by an off-screen system WebView: V8 (with JIT) on
/// Android and JavaScriptCore via WKWebView on iOS/macOS. Much faster than an
/// interpreter-only engine for the ~3 MB YouTube player script.
///
/// The WebView never needs to be mounted in the widget tree. It is created
/// lazily, evaluations are serialized, and it is recreated (and
/// re-bootstrapped) after a failure.
class WebViewJsRuntime implements JsRuntime {
  static final _log = Logger('yt_audio.WebViewJsRuntime');

  final Duration startTimeout;
  final Duration evalTimeout;
  WebViewController? _controller;
  Future<void>? _starting;
  Completer<void>? _ready;
  String? _bootstrap;
  Future<void> _queue = Future.value();
  var _nextId = 0;
  final _pending = <int, Completer<String>>{};

  WebViewJsRuntime({
    this.startTimeout = const Duration(seconds: 15),
    this.evalTimeout = const Duration(seconds: 60),
  });

  @override
  Future<void> init(String bootstrap) {
    _bootstrap = bootstrap;
    return _serialized(() async {});
  }

  Future<void> _ensureStarted() {
    if (_controller != null) return Future.value();
    return _starting ??= _start().whenComplete(() {
      _starting = null;
    });
  }

  Future<void> _start() async {
    final sw = Stopwatch()..start();
    final ready = _ready = Completer<void>();
    final controller = WebViewController();
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.addJavaScriptChannel(_channel,
        onMessageReceived: (m) => _onMessage(m.message));
    await controller.loadHtmlString(_html, baseUrl: 'https://localhost/');
    await ready.future.timeout(startTimeout);
    _controller = controller;
    if (_bootstrap != null) await _evaluate(_bootstrap!);
    _log.fine('WebView JS runtime ready in ${sw.elapsedMilliseconds} ms');
  }

  void _onMessage(String message) {
    final msg = json.decode(message) as Map<String, dynamic>;
    final id = msg['id'] as int;
    if (id == -2) {
      if (!(_ready?.isCompleted ?? true)) _ready!.complete();
      return;
    }
    if (id == -1) {
      _fail(JsEvalException(msg['error'] as String));
      return;
    }
    final completer = _pending.remove(id);
    if (completer == null) return;
    if (msg['ok'] == true) {
      completer.complete(msg['result'] as String);
    } else {
      completer.completeError(JsEvalException(msg['error'] as String));
    }
  }

  void _fail(Object error) {
    _log.warning('WebView JS runtime failed, recreating: $error');
    _controller = null;
    for (final c in _pending.values) {
      c.completeError(error);
    }
    _pending.clear();
  }

  Future<String> _evaluate(String code) async {
    final id = _nextId++;
    final completer = _pending[id] = Completer<String>();
    try {
      await _controller!.runJavaScript('__ytaSend($id, ${json.encode(code)})');
      return await completer.future.timeout(evalTimeout);
    } on TimeoutException catch (e) {
      _pending.remove(id);
      _fail(e);
      rethrow;
    } catch (e) {
      if (_pending.remove(id) != null) _fail(e);
      rethrow;
    }
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _queue.then((_) async {
      await _ensureStarted();
      return action();
    });
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<String> eval(String code) => _serialized(() => _evaluate(code));

  @override
  Future<void> dispose() async {
    final controller = _controller;
    _controller = null;
    _pending.clear();
    await controller?.loadRequest(Uri.parse('about:blank'));
  }
}
