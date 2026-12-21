import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import 'js_runtime.dart';

const _bridge = r'''
import readline from 'node:readline';
const indirectEval = eval;
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  let msg;
  try { msg = JSON.parse(line); } catch (_) { return; }
  let out;
  try {
    const r = indirectEval(msg.code);
    out = { id: msg.id, ok: true, result: typeof r === 'string' ? r : JSON.stringify(r ?? null) };
  } catch (e) {
    out = { id: msg.id, ok: false, error: String((e && e.stack) || e) };
  }
  process.stdout.write(JSON.stringify(out) + '\n');
});
''';

/// Runs JavaScript in a long-lived `node` or `deno` subprocess.
/// Intended for desktop, servers and tests (not available on iOS/Android).
class ProcessJsRuntime implements JsRuntime {
  static final _log = Logger('yt_audio.ProcessJsRuntime');

  final String executable;
  final List<String> Function(String scriptPath) _args;

  Process? _process;
  Directory? _tmp;
  String? _bootstrap;
  Future<void>? _starting;
  var _disposed = false;
  var _nextId = 0;
  final _pending = <int, Completer<String>>{};

  ProcessJsRuntime.node({this.executable = 'node'})
      : _args = ((script) => [script]);

  ProcessJsRuntime.deno({this.executable = 'deno'})
      : _args = ((script) => ['run', '--quiet', '--no-prompt', script]);

  @override
  Future<void> init(String bootstrap) async {
    _bootstrap = bootstrap;
    await _ensureStarted();
  }

  Future<void> _ensureStarted() {
    if (_starting != null) return _starting!;
    if (_process != null) return Future.value();
    return _starting = _start().whenComplete(() {
      _starting = null;
    });
  }

  Future<void> _start() async {
    _tmp ??= await Directory.systemTemp.createTemp('yt_audio_js_');
    final script = File('${_tmp!.path}${Platform.pathSeparator}bridge.mjs');
    await script.writeAsString(_bridge);
    final proc = await Process.start(executable, _args(script.path),
        environment: {'NO_COLOR': '1'});
    _process = proc;
    // Writing to a process that already exited reports errors here.
    unawaited(proc.stdin.done.catchError((Object _) {}));
    _log.fine('Started $executable (pid ${proc.pid})');
    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine);
    proc.stderr
        .transform(utf8.decoder)
        .listen((e) => _log.warning('$executable stderr: $e'));
    unawaited(proc.exitCode.then((code) {
      _log.info('$executable exited with $code');
      if (identical(_process, proc)) _process = null;
      for (final c in _pending.values) {
        c.completeError(StateError('$executable exited ($code)'));
      }
      _pending.clear();
    }));
    if (_bootstrap != null) await _send(_bootstrap!);
  }

  void _onLine(String line) {
    final Map<String, dynamic> msg;
    try {
      msg = json.decode(line) as Map<String, dynamic>;
    } on FormatException {
      _log.fine('Ignoring output: $line');
      return;
    }
    final completer = _pending.remove(msg['id']);
    if (completer == null) return;
    if (msg['ok'] == true) {
      completer.complete(msg['result'] as String);
    } else {
      completer.completeError(JsEvalException(msg['error'] as String));
    }
  }

  Future<String> _send(String code) {
    final id = _nextId++;
    final completer = _pending[id] = Completer<String>();
    _process!.stdin.writeln(json.encode({'id': id, 'code': code}));
    return completer.future;
  }

  @override
  Future<String> eval(String code) async {
    if (_disposed) throw StateError('ProcessJsRuntime disposed');
    await _ensureStarted();
    return _send(code);
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _process?.kill();
    _process = null;
    await _tmp?.delete(recursive: true).catchError((_) => _tmp!);
    _tmp = null;
  }
}

class JsEvalException implements Exception {
  final String message;

  JsEvalException(this.message);

  @override
  String toString() => 'JsEvalException: $message';
}
