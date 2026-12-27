import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../resolver/format_selector.dart';
import '../resolver/resolved_audio.dart';

typedef AudioLookup = Future<ResolvedAudio>
    Function(String videoId, AudioPreference pref, {bool forceRefresh});

/// Loopback HTTP server that the audio player opens instead of googlevideo.
///
/// - Adds the headers the upstream URL needs (client User-Agent, API key).
/// - Splits playback into bounded Range requests (googlevideo throttles or
///   cuts very large single ranges).
/// - Re-resolves transparently when the upstream URL expires or returns 403
///   (e.g. after a network change, since URLs are IP-bound).
class LocalAudioProxy {
  static final _log = Logger('yt_audio.LocalAudioProxy');
  static final _rangeRe = RegExp(r'^bytes=(\d*)-(\d*)$');
  static final _contentRangeRe = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  final AudioLookup _lookup;
  final http.Client _http;
  final int chunkSize;
  final Duration requestTimeout;
  final _active = <Completer<void>>{};
  HttpServer? _server;
  Future<void>? _starting;

  LocalAudioProxy(this._lookup,
      {required http.Client httpClient,
      this.chunkSize = 10 * 1024 * 1024,
      this.requestTimeout = const Duration(seconds: 30)})
      : _http = httpClient {
    if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
    if (requestTimeout <= Duration.zero) {
      throw ArgumentError.value(requestTimeout, 'requestTimeout');
    }
  }

  bool get isRunning => _server != null;

  int get port => _server!.port;

  Future<void> start() => _starting ??= _start();

  Future<void> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.autoCompress = false;
    server.listen((req) => unawaited(_handle(req)));
    _server = server;
    _log.fine('Listening on 127.0.0.1:${server.port}');
  }

  Future<void> stop() async {
    for (final abort in _active.toList()) {
      _cancel(abort);
    }
    await _server?.close(force: true);
    _server = null;
    _starting = null;
  }

  Uri uriFor(ResolvedAudio audio, AudioPreference pref) => Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: '/a/${audio.videoId}/${pref.name}.${audio.extension}',
      );

  static void _cancel(Completer<void> abort) {
    if (!abort.isCompleted) abort.complete();
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response..bufferOutput = false;
    final abort = Completer<void>();
    _active.add(abort);
    unawaited(res.done.then<void>((_) => _cancel(abort),
        onError: (Object _) => _cancel(abort)));
    final sw = Stopwatch()..start();
    var headersSent = false;
    try {
      final segments = req.uri.pathSegments;
      if (segments.length != 3 || segments[0] != 'a') {
        res.statusCode = HttpStatus.notFound;
        return;
      }
      if (req.method != 'GET' && req.method != 'HEAD') {
        res.statusCode = HttpStatus.methodNotAllowed;
        res.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        return;
      }
      final videoId = segments[1];
      final pref = AudioPreference.values.byName(segments[2].split('.').first);
      var audio = await _lookup(videoId, pref).timeout(requestTimeout);
      if (abort.isCompleted) return;
      final total = audio.contentLength;
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);

      if (total == null) {
        await _passthrough(req, audio, rangeHeader, abort);
        return;
      }

      var start = 0;
      var end = total - 1;
      final match =
          rangeHeader == null ? null : _rangeRe.firstMatch(rangeHeader);
      if (match != null) {
        final a = match.group(1)!, b = match.group(2)!;
        if (a.isEmpty && b.isEmpty) {
          start = total;
        } else if (a.isEmpty) {
          start = max(0, total - int.parse(b));
        } else {
          start = int.parse(a);
          if (b.isNotEmpty) end = min(int.parse(b), total - 1);
        }
      }
      if (start >= total || start > end) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        return;
      }

      void setHeaders() {
        res.statusCode =
            match == null ? HttpStatus.ok : HttpStatus.partialContent;
        res.headers
          ..contentType = ContentType.parse(audio.mimeType.split(';').first)
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..contentLength = end - start + 1;
        if (match != null) {
          res.headers
              .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
        }
      }

      _log.fine('${req.method} $videoId bytes=$start-$end/$total');
      if (req.method == 'HEAD') {
        setHeaders();
        return;
      }

      var pos = start;
      var refreshed = false;
      while (pos <= end && !abort.isCompleted) {
        final chunkEnd = min(pos + chunkSize - 1, end);
        final upstream = await _fetch(audio, 'bytes=$pos-$chunkEnd', abort);
        if (upstream.statusCode != 206 && upstream.statusCode != 200) {
          await upstream.stream.listen(null).cancel();
          if (refreshed) {
            throw HttpException('Upstream returned ${upstream.statusCode}');
          }
          _log.info(
              'Upstream ${upstream.statusCode} for $videoId, re-resolving');
          final fresh = await _lookup(videoId, pref, forceRefresh: true)
              .timeout(requestTimeout);
          if (fresh.itag != audio.itag || fresh.contentLength != total) {
            throw const HttpException('Stream changed after re-resolve');
          }
          audio = fresh;
          refreshed = true;
          continue;
        }
        final count = _rangeLength(upstream, pos, chunkEnd, total);
        if (count == null) {
          await upstream.stream.listen(null).cancel();
          throw const HttpException('Upstream did not honor the byte range');
        }
        if (!headersSent) {
          setHeaders();
          headersSent = true;
        }
        refreshed = false;
        await _forward(res, upstream, count, abort);
        pos += count;
      }
    } catch (e, s) {
      if (e is SocketException || e is HttpException && headersSent) {
        _log.fine('Proxy stream ended (${e.runtimeType})');
      } else {
        _log.warning('Proxy request failed (${e.runtimeType})', null, s);
      }
      if (!headersSent) {
        try {
          res.statusCode = HttpStatus.badGateway;
        } on Object {
          // Headers already flushed.
        }
      }
    } finally {
      _cancel(abort);
      _active.remove(abort);
      try {
        await res.close().timeout(requestTimeout);
      } on Object {
        // Client went away.
      }
      _log.fine('${req.method} completed in ${sw.elapsedMilliseconds} ms');
    }
  }

  int? _rangeLength(
      http.StreamedResponse response, int start, int end, int total) {
    final length = response.contentLength;
    if (response.statusCode == 200) {
      return start == 0 && end == total - 1 && length == total ? total : null;
    }
    final range =
        _contentRangeRe.firstMatch(response.headers['content-range'] ?? '');
    if (range == null) return null;
    final first = int.parse(range[1]!);
    final last = int.parse(range[2]!);
    final size = int.parse(range[3]!);
    final count = last - first + 1;
    if (first != start ||
        last > end ||
        count <= 0 ||
        size != total ||
        length != null && length != count) {
      return null;
    }
    return count;
  }

  Future<void> _forward(HttpResponse res, http.StreamedResponse upstream,
      int? length, Completer<void> abort) async {
    await for (final bytes in _body(upstream, length)) {
      if (abort.isCompleted) break;
      res.add(bytes);
      await res.flush().timeout(requestTimeout);
    }
  }

  Stream<List<int>> _body(http.StreamedResponse response, int? length) async* {
    var received = 0;
    await for (final bytes in response.stream.timeout(requestTimeout)) {
      received += bytes.length;
      if (length != null && received > length) {
        throw const HttpException('Upstream exceeded the byte range');
      }
      yield bytes;
      if (length != null && received == length) return;
    }
    if (length != null && received != length) {
      throw const HttpException('Incomplete upstream byte range');
    }
  }

  Future<http.StreamedResponse> _fetch(
      ResolvedAudio audio, String? range, Completer<void> abort,
      {String method = 'GET'}) async {
    if (abort.isCompleted) throw const HttpException('Request cancelled');
    final req =
        http.AbortableRequest(method, audio.url, abortTrigger: abort.future)
          ..headers.addAll(audio.headers);
    if (range != null) req.headers['Range'] = range;
    final pending = _http.send(req);
    var abandoned = false;
    unawaited(pending.then<void>((response) async {
      if (abandoned) await response.stream.listen(null).cancel();
    }, onError: (Object _) {}));
    return pending.timeout(requestTimeout, onTimeout: () {
      abandoned = true;
      _cancel(abort);
      throw TimeoutException('Upstream response timed out');
    });
  }

  /// Used when the total size is unknown: forward the client's range as-is.
  Future<void> _passthrough(HttpRequest req, ResolvedAudio audio, String? range,
      Completer<void> abort) async {
    final upstream = await _fetch(audio, range, abort, method: req.method);
    if (req.method != 'HEAD' && range != null && upstream.statusCode == 200) {
      await upstream.stream.listen(null).cancel();
      throw const HttpException('Upstream ignored the byte range');
    }
    final res = req.response..statusCode = upstream.statusCode;
    for (final h in [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
    ]) {
      final v = upstream.headers[h];
      if (v != null) res.headers.set(h, v);
    }
    if (req.method == 'HEAD') {
      await upstream.stream.listen(null).cancel();
      return;
    }
    await _forward(res, upstream, upstream.contentLength, abort);
  }
}
