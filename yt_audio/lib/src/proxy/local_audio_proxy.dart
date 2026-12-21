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

  final AudioLookup _lookup;
  final http.Client _http;
  final int chunkSize;
  HttpServer? _server;
  Future<void>? _starting;

  LocalAudioProxy(this._lookup,
      {required http.Client httpClient, this.chunkSize = 10 * 1024 * 1024})
      : _http = httpClient;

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

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    var headersSent = false;
    try {
      final segments = req.uri.pathSegments;
      if (segments.length != 3 || segments[0] != 'a') {
        res.statusCode = HttpStatus.notFound;
        return;
      }
      final videoId = segments[1];
      final pref = AudioPreference.values.byName(segments[2].split('.').first);
      var audio = await _lookup(videoId, pref);
      final total = audio.contentLength;
      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);

      if (total == null) {
        headersSent = true;
        await _passthrough(req, audio, rangeHeader);
        return;
      }

      var start = 0;
      var end = total - 1;
      final match =
          rangeHeader == null ? null : _rangeRe.firstMatch(rangeHeader);
      if (match != null) {
        final a = match.group(1)!, b = match.group(2)!;
        if (a.isEmpty) {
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
      headersSent = true;
      if (req.method == 'HEAD') return;

      var pos = start;
      var refreshed = false;
      while (pos <= end) {
        final chunkEnd = min(pos + chunkSize - 1, end);
        final upstream = await _fetch(audio, 'bytes=$pos-$chunkEnd');
        if (upstream.statusCode != 206 && upstream.statusCode != 200) {
          await upstream.stream.drain<void>();
          if (refreshed) {
            throw HttpException('Upstream returned ${upstream.statusCode}');
          }
          _log.info(
              'Upstream ${upstream.statusCode} for $videoId, re-resolving');
          final fresh = await _lookup(videoId, pref, forceRefresh: true);
          if (fresh.itag != audio.itag || fresh.contentLength != total) {
            throw const HttpException('Stream changed after re-resolve');
          }
          audio = fresh;
          refreshed = true;
          continue;
        }
        refreshed = false;
        var received = 0;
        await res.addStream(upstream.stream.map((chunk) {
          received += chunk.length;
          return chunk;
        }));
        if (received == 0) throw const HttpException('Empty upstream chunk');
        pos += received;
      }
    } catch (e, s) {
      if (e is SocketException || e is HttpException && headersSent) {
        _log.fine('Proxy stream ended: $e');
      } else {
        _log.warning('Proxy error for ${req.uri}', e, s);
      }
      if (!headersSent) {
        try {
          res.statusCode = HttpStatus.badGateway;
        } on Object {
          // Headers already flushed.
        }
      }
    } finally {
      try {
        await res.close();
      } on Object {
        // Client went away.
      }
    }
  }

  Future<http.StreamedResponse> _fetch(ResolvedAudio audio, String? range) {
    final req = http.Request('GET', audio.url)..headers.addAll(audio.headers);
    if (range != null) req.headers['Range'] = range;
    return _http.send(req);
  }

  /// Used when the total size is unknown: forward the client's range as-is.
  Future<void> _passthrough(
      HttpRequest req, ResolvedAudio audio, String? range) async {
    final upstream = await _fetch(audio, range);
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
      await upstream.stream.drain<void>();
      return;
    }
    await res.addStream(upstream.stream);
  }
}
