import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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

  /// Whether [uriFor] hands out an HLS playlist for MP4 streams.
  ///
  /// AVPlayer (iOS/macOS) cannot progressively index a DASH fragmented MP4:
  /// it downloads the file looking for samples instead of becoming ready.
  /// Serving a playlist generated from the file's `sidx` index lets AVPlayer
  /// fetch only the segments it actually needs.
  final bool preferHls;
  final _active = <Completer<void>>{};
  final _playlists = <String, Future<Uint8List?>>{};
  HttpServer? _server;
  Future<void>? _starting;
  int? _lastPort;

  LocalAudioProxy(this._lookup,
      {required http.Client httpClient,
      this.chunkSize = 10 * 1024 * 1024,
      this.requestTimeout = const Duration(seconds: 30),
      this.preferHls = false})
      : _http = httpClient {
    if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
    if (requestTimeout <= Duration.zero) {
      throw ArgumentError.value(requestTimeout, 'requestTimeout');
    }
  }

  bool get isRunning => _server != null;

  int get port =>
      _server?.port ??
      (throw StateError('LocalAudioProxy is not running'));

  Future<void> start() async {
    try {
      await (_starting ??= _start());
    } catch (_) {
      _starting = null;
      rethrow;
    }
  }

  /// Starts the server if it is not accepting connections.
  ///
  /// Mobile operating systems can reclaim the listening socket while the app
  /// is suspended; [_server] then stays non-null but nothing can connect. A
  /// loopback probe detects that case and rebinds — preferring the previous
  /// port so already-issued URLs and HLS playlists keep working.
  Future<void> ensureRunning() async {
    final server = _server;
    if (server != null && await _accepting(server.port)) return;
    if (server != null) {
      _log.info('Loopback listener unresponsive, rebinding');
      await server.close(force: true);
      _server = null;
      _starting = null;
    }
    await start();
  }

  static Future<bool> _accepting(int port) async {
    try {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port,
          timeout: const Duration(milliseconds: 500));
      await socket.close();
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _start() async {
    final preferred = _lastPort;
    HttpServer server;
    try {
      server = await HttpServer.bind(
          InternetAddress.loopbackIPv4, preferred ?? 0);
    } on SocketException {
      if (preferred == null) rethrow;
      _log.fine('Port $preferred unavailable, falling back to ephemeral');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    server.autoCompress = false;
    server.listen((req) => unawaited(_handle(req)),
        onDone: _listenerDied, onError: _listenerDied, cancelOnError: true);
    _server = server;
    _lastPort = server.port;
    _log.fine('Listening on 127.0.0.1:${server.port}');
  }

  void _listenerDied([Object? _]) {
    _log.info('Loopback listener closed');
    _server = null;
    _starting = null;
  }

  Future<void> stop() async {
    for (final abort in _active.toList()) {
      _cancel(abort);
    }
    await _server?.close(force: true);
    _server = null;
    _starting = null;
    _playlists.clear();
  }

  Uri uriFor(ResolvedAudio audio, AudioPreference pref) {
    final media = '/a/${audio.videoId}/${pref.name}.${audio.extension}';
    final hls = preferHls &&
        audio.mimeType.contains('mp4') &&
        audio.contentLength != null;
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: port,
      path: hls ? '/p/${audio.videoId}/${pref.name}.m3u8' : media,
    );
  }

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
      if (segments.length != 3 ||
          segments[0] != 'a' && segments[0] != 'p') {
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
      if (segments[0] == 'p') {
        await _playlist(req, res, videoId, pref, abort);
        return;
      }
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
        http.StreamedResponse upstream;
        try {
          upstream = await _fetch(audio, 'bytes=$pos-$chunkEnd', abort);
        } on Object catch (e) {
          // Stale keep-alive socket or dead upstream after a suspend/network
          // change: re-resolve once and retry on a fresh connection.
          if (abort.isCompleted || refreshed || e is! SocketException && e is! http.ClientException && e is! TimeoutException) {
            rethrow;
          }
          _log.info('Upstream ${e.runtimeType} for $videoId, re-resolving');
          audio = await _reResolve(videoId, pref, audio.itag, total);
          refreshed = true;
          continue;
        }
        if (upstream.statusCode != 206 && upstream.statusCode != 200) {
          await upstream.stream.listen(null).cancel();
          if (refreshed) {
            throw HttpException('Upstream returned ${upstream.statusCode}');
          }
          _log.info(
              'Upstream ${upstream.statusCode} for $videoId, re-resolving');
          audio = await _reResolve(videoId, pref, audio.itag, total);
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

  /// Re-resolves after an upstream failure; throws if the stream identity
  /// changed (byte offsets would no longer match what the player expects).
  Future<ResolvedAudio> _reResolve(
      String videoId, AudioPreference pref, int itag, int total) async {
    final fresh =
        await _lookup(videoId, pref, forceRefresh: true).timeout(requestTimeout);
    if (fresh.itag != itag || fresh.contentLength != total) {
      throw const HttpException('Stream changed after re-resolve');
    }
    return fresh;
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
    var forwarded = 0;
    await for (final bytes in _body(upstream, length)) {
      if (abort.isCompleted) break;
      res.add(bytes);
      forwarded += bytes.length;
      if (await _clientGone(res, abort)) {
        _log.fine('  client went away after $forwarded bytes');
        break;
      }
    }
  }

  /// Waits until [res] has flushed or the client went away.
  /// Returns true if the client can no longer be written to.
  Future<bool> _clientGone(HttpResponse res, Completer<void> abort) {
    final flushed = res.flush().then((_) => false, onError: (_) => true);
    final gone = abort.future.then((_) => true);
    return Future.any([flushed, gone]);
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

  /// Serves an HLS playlist built from the file's `sidx` box, so AVPlayer
  /// can fetch `moof`/`mdat` fragments on demand instead of scanning the
  /// whole DASH stream. Redirects to the plain stream when the file is not
  /// an indexed fragmented MP4.
  Future<void> _playlist(HttpRequest req, HttpResponse res, String videoId,
      AudioPreference pref, Completer<void> abort) async {
    final audio = await _lookup(videoId, pref).timeout(requestTimeout);
    if (abort.isCompleted) return;
    final key = '${audio.videoId}:${pref.name}:${audio.itag}';
    final body = await (_playlists[key] ??=
        _buildPlaylist(videoId, pref, audio, abort).whenComplete(() {
      _playlists.remove(key);
    }));
    if (abort.isCompleted) return;
    if (body == null) {
      res.statusCode = HttpStatus.found;
      res.headers.set(HttpHeaders.locationHeader,
          '/a/$videoId/${pref.name}.${audio.extension}');
      return;
    }
    res.statusCode = HttpStatus.ok;
    res.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    res.headers.contentLength = body.length;
    if (req.method == 'GET') res.add(body);
  }

  /// Returns the playlist text, or null when the stream has no `sidx`.
  Future<Uint8List?> _buildPlaylist(String videoId, AudioPreference pref,
      ResolvedAudio audio, Completer<void> abort) async {
    var head = await _fetchBytes(audio, 0, 65535, abort);
    _log.fine('head fetch returned ${head?.length} bytes');
    if (head == null) return null;
    var sidxOffset = -1;
    var sidxSize = 0;
    var pos = 0;
    while (pos + 8 <= head.length) {
      var size = _u32(head, pos);
      final type = String.fromCharCodes(head, pos + 4, pos + 8);
      var header = 8;
      if (size == 1) {
        if (pos + 16 > head.length) return null;
        size = _u64(head, pos + 8);
        header = 16;
      } else if (size == 0) {
        return null; // box extends to EOF: not an indexed file
      }
      if (size < header) return null;
      if (type == 'sidx') {
        sidxOffset = pos;
        sidxSize = size;
        break;
      }
      if (type == 'mdat' || type == 'moof') return null; // no index
      pos += size;
    }
    if (sidxOffset < 0) return null;
    final sidxEnd = sidxOffset + sidxSize;
    if (head.length < sidxEnd) {
      head = await _fetchBytes(audio, 0, sidxEnd - 1, abort);
      if (head == null || head.length < sidxEnd) return null;
    }
    final index = _parseSidx(head, sidxOffset, sidxSize);
    if (index == null) return null;

    // Absolute URIs: when just_audio fronts this playlist with its own
    // header-injection proxy it would otherwise need to register every
    // nested URI, which it only does for non-comment lines under specific
    // conditions. Absolute URIs let AVPlayer reach this server directly.
    final media = 'http://127.0.0.1:$port'
        '/a/$videoId/${pref.name}.${audio.extension}';
    final out = BytesBuilder();
    void line(String s) => out.add(utf8.encode('$s\n'));
    line('#EXTM3U');
    line('#EXT-X-VERSION:7');
    line('#EXT-X-TARGETDURATION:${index.targetDuration}');
    line('#EXT-X-MEDIA-SEQUENCE:0');
    line('#EXT-X-PLAYLIST-TYPE:VOD');
    line('#EXT-X-MAP:URI="$media",BYTERANGE="$sidxOffset@0"');
    var offset = index.firstByte;
    for (final seg in index.segments) {
      line('#EXTINF:${seg.seconds.toStringAsFixed(6)},');
      line('#EXT-X-BYTERANGE:${seg.length}@$offset');
      line(media);
      offset += seg.length;
    }
    line('#EXT-X-ENDLIST');
    return out.takeBytes();
  }

  Future<Uint8List?> _fetchBytes(
      ResolvedAudio audio, int start, int end, Completer<void> abort) async {
    final total = audio.contentLength;
    if (total != null) end = min(end, total - 1);
    final upstream = await _fetch(audio, 'bytes=$start-$end', abort);
    if (upstream.statusCode != 206) {
      await upstream.stream.listen(null).cancel();
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in _body(upstream, end - start + 1)) {
      if (abort.isCompleted) break;
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  static int _u16(Uint8List d, int o) => (d[o] << 8) | d[o + 1];

  static int _u32(Uint8List d, int o) =>
      (d[o] << 24) | (d[o + 1] << 16) | (d[o + 2] << 8) | d[o + 3];

  static int _u64(Uint8List d, int o) => (_u32(d, o) << 32) | _u32(d, o + 4);

  /// Parses a `sidx` box. [sidxOffset] is where the box starts inside [head].
  static _Sidx? _parseSidx(Uint8List head, int sidxOffset, int sidxSize) {
    var p = sidxOffset + 8; // past size+type
    if (sidxSize < 32 || p + 24 > head.length) return null;
    final version = head[p];
    p += 8; // version+flags, reference_ID
    final timescale = _u32(head, p);
    p += 4;
    if (timescale == 0) return null;
    int firstOffset;
    if (p + (version == 0 ? 8 : 16) > head.length) return null;
    if (version == 0) {
      p += 4; // earliest_presentation_time
      firstOffset = _u32(head, p);
      p += 4;
    } else {
      p += 8;
      firstOffset = _u64(head, p);
      p += 8;
    }
    p += 2; // reserved
    if (p + 2 > head.length) return null;
    final count = _u16(head, p);
    p += 2;
    if (count == 0 || p + count * 12 > sidxOffset + sidxSize) return null;
    final segments = <_Segment>[];
    var maxDur = 0.0;
    for (var i = 0; i < count; i++) {
      final size = _u32(head, p) & 0x7FFFFFFF;
      final dur = _u32(head, p + 4) / timescale;
      p += 12; // skip starts_with_SAP/SAP_type/SAP_delta_time
      if (size <= 0) return null;
      if (dur > maxDur) maxDur = dur;
      segments.add(_Segment(size, dur));
    }
    if (maxDur <= 0) return null;
    return _Sidx(
        sidxOffset + sidxSize + firstOffset, segments, maxDur.ceil());
  }
}

class _Segment {
  final int length;
  final double seconds;
  const _Segment(this.length, this.seconds);
}

class _Sidx {
  final int firstByte;
  final List<_Segment> segments;
  final int targetDuration;
  const _Sidx(this.firstByte, this.segments, this.targetDuration);
}
