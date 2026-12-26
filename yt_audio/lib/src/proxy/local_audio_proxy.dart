import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../resolver/format_selector.dart';
import '../resolver/resolved_audio.dart';
import 'mp4_patch.dart';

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

  /// Prefix of an MP4 that must hold the whole `moov` box to be patched.
  static const _headSize = 8192;

  final AudioLookup _lookup;
  final http.Client _http;
  final int chunkSize;
  final _patches = <String, Future<ByteSpan?>>{};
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

      final mp4 = audio.mimeType.startsWith('audio/mp4');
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
        final body = mp4 && pos < _headSize
            ? _patchHead(upstream.stream, pos, audio)
            : upstream.stream;
        await res.addStream(body.map((chunk) {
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

  static String _patchKey(ResolvedAudio audio) =>
      '${audio.videoId}:${audio.itag}:${audio.contentLength}';

  /// Zeroes the `mdhd` duration in [stream] (starting at file offset [at]) so
  /// AVFoundation reports the real length (see
  /// [locateFragmentedMdhdDuration]). A stream starting at 0 is inspected
  /// directly; otherwise the head is fetched once and cached.
  Stream<List<int>> _patchHead(
      Stream<List<int>> stream, int at, ResolvedAudio audio) async* {
    final key = _patchKey(audio);
    final it = StreamIterator(stream);
    try {
      if (at == 0 && !_patches.containsKey(key)) {
        final head = BytesBuilder(copy: false);
        while (head.length < _headSize && await it.moveNext()) {
          head.add(it.current);
        }
        final bytes = head.takeBytes();
        final span = locateFragmentedMdhdDuration(bytes);
        if (span != null || bytes.length >= _headSize) {
          _patches[key] = Future.value(span);
        }
        if (bytes.isNotEmpty) {
          yield span == null ? bytes : zeroSpan(bytes, 0, span);
        }
        at = bytes.length;
      }
      Future<ByteSpan?>? span;
      while (await it.moveNext()) {
        var chunk = it.current;
        if (at < _headSize) {
          final s = await (span ??= _mdhdPatch(audio));
          if (s != null) chunk = zeroSpan(chunk, at, s);
        }
        at += chunk.length;
        yield chunk;
      }
    } finally {
      await it.cancel();
    }
  }

  Future<ByteSpan?> _mdhdPatch(ResolvedAudio audio) {
    final key = _patchKey(audio);
    return _patches[key] ??= () async {
      try {
        final res = await _fetch(audio, 'bytes=0-${_headSize - 1}');
        final head = await res.stream.toBytes();
        if (res.statusCode != 206 && res.statusCode != 200) {
          throw HttpException('Upstream returned ${res.statusCode}');
        }
        return locateFragmentedMdhdDuration(head);
      } on Object catch (e) {
        _log.fine('mdhd patch lookup failed for ${audio.videoId}: $e');
        _patches.remove(key);
        return null;
      }
    }();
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
