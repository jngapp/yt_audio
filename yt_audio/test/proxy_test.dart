import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:yt_audio/yt_audio.dart';

/// Minimal googlevideo stand-in: serves [data] with Range support, rejects
/// paths starting with /expired, and records requests.
class Upstream {
  Uint8List data;
  final requests = <(String path, String? range, String? ua)>[];
  late HttpServer server;
  bool ignoreRanges = false;
  String? contentRangeOverride;
  final methods = <String>[];

  Upstream(int size)
      : data = Uint8List.fromList(List.generate(size, (i) => i % 251));

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      methods.add(req.method);
      final range = ignoreRanges ? null : req.headers.value('range');
      requests.add((req.uri.path, range, req.headers.value('user-agent')));
      final res = req.response;
      if (req.uri.path.startsWith('/expired')) {
        res.statusCode = 403;
        await res.close();
        return;
      }
      var start = 0, end = data.length - 1;
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range ?? '');
      if (m != null) {
        start = int.parse(m.group(1)!);
        if (m.group(2)!.isNotEmpty) end = min(int.parse(m.group(2)!), end);
        res.statusCode = 206;
        res.headers.set('content-range',
            contentRangeOverride ?? 'bytes $start-$end/${data.length}');
      }
      res.headers.contentLength = end - start + 1;
      res.add(data.sublist(start, end + 1));
      await res.close();
    });
  }

  Uri url(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');
}

/// Builds a minimal DASH fragmented MP4: ftyp, moov, sidx (3 segments),
/// then moof+mdat payloads. [moovAtEnd] moves moov after mdat instead.
Uint8List fmp4() {
  final out = BytesBuilder();
  void box(String type, List<int> payload) {
    out.add([0, 0, 0, (8 + payload.length) & 0xFF]);
    out.add(ascii.encode(type));
    out.add(payload);
  }

  box('ftyp', ascii.encode('dash........'));
  box('moov', List.filled(60, 0));
  final sidx = BytesBuilder()
    ..add([0, 0, 0, 0]) // version + flags
    ..add([0, 0, 0, 1]) // reference_ID
    ..add([0, 0, 3, 232]) // timescale = 1000
    ..add([0, 0, 0, 0]) // earliest_presentation_time
    ..add([0, 0, 0, 0]) // first_offset
    ..add([0, 0]) // reserved
    ..add([0, 3]); // reference_count
  List<int> u32(int v) =>
      [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];
  for (final size in [100, 200, 300]) {
    sidx.add(u32(size)); // reference (type bit clear)
    sidx.add(u32(5000)); // subsegment_duration = 5000 ms
    sidx.add(u32(0)); // sap
  }
  box('sidx', sidx.takeBytes());
  for (final size in [100, 200, 300]) {
    out.add(List.filled(size, size ~/ 100));
  }
  return out.takeBytes();
}

void main() {
  late Upstream upstream;
  late LocalAudioProxy proxy;
  late http.Client client;
  var lookups = <bool>[];
  var current = '/ok';

  ResolvedAudio audio(String path, {int? length}) => ResolvedAudio(
        videoId: 'vid',
        url: upstream.url(path),
        headers: const {'User-Agent': 'UA-test'},
        mimeType: 'audio/mp4; codecs="mp4a.40.2"',
        itag: 140,
        bitrate: 128000,
        contentLength: length ?? upstream.data.length,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        client: 'fast',
      );

  setUp(() async {
    upstream = Upstream(100000);
    await upstream.start();
    client = http.Client();
    lookups = [];
    current = '/ok';
    proxy = LocalAudioProxy((id, pref, {bool forceRefresh = false}) async {
      lookups.add(forceRefresh);
      if (forceRefresh) current = '/ok';
      return audio(current);
    }, httpClient: client, chunkSize: 30000);
    await proxy.start();
  });

  tearDown(() async {
    await proxy.stop();
    await upstream.server.close(force: true);
    client.close();
  });

  Uri playUri() => proxy.uriFor(audio('/ok'), AudioPreference.balanced);

  test('serves the full body in bounded upstream chunks with headers',
      () async {
    final res = await client.get(playUri());
    expect(res.statusCode, 200);
    expect(res.bodyBytes, upstream.data);
    expect(res.headers['content-type'], 'audio/mp4');
    expect(res.headers['accept-ranges'], 'bytes');
    expect(upstream.requests.map((r) => r.$2), [
      'bytes=0-29999',
      'bytes=30000-59999',
      'bytes=60000-89999',
      'bytes=90000-99999',
    ]);
    expect(upstream.requests.every((r) => r.$3 == 'UA-test'), isTrue);
  });

  test('honours range requests', () async {
    final res =
        await client.get(playUri(), headers: {'Range': 'bytes=1000-1999'});
    expect(res.statusCode, 206);
    expect(res.headers['content-range'], 'bytes 1000-1999/100000');
    expect(res.bodyBytes, upstream.data.sublist(1000, 2000));

    final open =
        await client.get(playUri(), headers: {'Range': 'bytes=99000-'});
    expect(open.bodyBytes, upstream.data.sublist(99000));

    final suffix = await client.get(playUri(), headers: {'Range': 'bytes=-10'});
    expect(suffix.bodyBytes, upstream.data.sublist(99990));

    final bad =
        await client.get(playUri(), headers: {'Range': 'bytes=200000-'});
    expect(bad.statusCode, 416);
  });

  test('re-resolves and resumes when upstream returns 403', () async {
    current = '/expired';
    final res = await client.get(playUri(), headers: {'Range': 'bytes=0-999'});
    expect(res.statusCode, 206);
    expect(res.bodyBytes, upstream.data.sublist(0, 1000));
    expect(lookups, [false, true]);
    expect(upstream.requests.map((r) => r.$1), ['/expired', '/ok']);
  });

  test('HEAD returns headers only', () async {
    final res = await client.head(playUri());
    expect(res.statusCode, 200);
    expect(res.headers['content-length'], '100000');
    expect(upstream.requests, isEmpty);
  });

  test('does not serve a full-file 200 response as a seek range', () async {
    upstream.ignoreRanges = true;
    final response =
        await client.get(playUri(), headers: {'Range': 'bytes=90000-90001'});
    expect(response.statusCode, 502);
    expect(response.bodyBytes, isEmpty);
  });

  test('rejects mismatched upstream Content-Range before sending audio',
      () async {
    upstream.contentRangeOverride = 'bytes 0-1/100000';
    final response =
        await client.get(playUri(), headers: {'Range': 'bytes=90000-90001'});
    expect(response.statusCode, 502);
    expect(response.bodyBytes, isEmpty);
  });

  test('rejects empty and zero suffix ranges', () async {
    for (final range in ['bytes=-', 'bytes=-0']) {
      final response = await client.get(playUri(), headers: {'Range': range});
      expect(response.statusCode, 416);
    }
    expect(upstream.requests, isEmpty);
  });

  test('unknown-length HEAD sends HEAD upstream, not GET', () async {
    await proxy.stop();
    proxy = LocalAudioProxy((id, pref, {bool forceRefresh = false}) async {
      final known = audio('/ok');
      return ResolvedAudio(
        videoId: known.videoId,
        url: known.url,
        mimeType: known.mimeType,
        itag: known.itag,
        bitrate: known.bitrate,
        expiresAt: known.expiresAt,
        client: known.client,
      );
    }, httpClient: client);
    await proxy.start();
    final response = await client.head(playUri());
    expect(response.statusCode, 200);
    expect(response.headers['content-length'], '100000');
    expect(upstream.methods, ['HEAD']);
  });

  test('serves sparse multi-gigabyte tail and backward probes without scanning',
      () async {
    await proxy.stop();
    const total = 5 * 1024 * 1024 * 1024;
    final ranges = <String>[];
    final mock = MockClient.streaming((req, _) async {
      final range = req.headers['Range']!;
      ranges.add(range);
      final parts = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(parts[1]!);
      final end = int.parse(parts[2]!);
      return http.StreamedResponse(Stream.value([1, 2]), 206,
          contentLength: 2,
          headers: {'content-range': 'bytes $start-$end/$total'});
    });
    addTearDown(mock.close);
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async =>
            audio('/ok', length: total),
        httpClient: mock);
    await proxy.start();
    for (final range in ['bytes=-2', 'bytes=0-1']) {
      final response = await client.get(playUri(), headers: {'Range': range});
      expect(response.statusCode, 206);
      expect(response.bodyBytes, [1, 2]);
    }
    expect(ranges, ['bytes=${total - 2}-${total - 1}', 'bytes=0-1']);
  });

  test('stalled upstream bodies time out and cancel their subscription',
      () async {
    await proxy.stop();
    final cancelled = Completer<void>();
    final body = StreamController<List<int>>(onCancel: cancelled.complete);
    addTearDown(() => unawaited(body.close()));
    final mock = MockClient.streaming((req, _) async => http.StreamedResponse(
        body.stream, 206,
        contentLength: 2, headers: {'content-range': 'bytes 0-1/100000'}));
    addTearDown(mock.close);
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: mock,
        requestTimeout: const Duration(milliseconds: 100));
    await proxy.start();
    await expectLater(
        client.get(playUri(), headers: {'Range': 'bytes=0-1'}).timeout(
            const Duration(seconds: 2)),
        throwsA(isA<http.ClientException>()));
    await cancelled.future.timeout(const Duration(seconds: 1));
  });

  test('stop aborts active upstream requests', () async {
    await proxy.stop();
    final aborted = Completer<void>();
    final body = StreamController<List<int>>();
    addTearDown(() => unawaited(body.close()));
    final mock = MockClient.streaming((req, _) async {
      unawaited((req as http.Abortable).abortTrigger!.then((_) {
        if (!aborted.isCompleted) aborted.complete();
        unawaited(body.close());
      }));
      body.add([1, 2]);
      return http.StreamedResponse(body.stream, 206,
          contentLength: 100000,
          headers: {'content-range': 'bytes 0-99999/100000'});
    });
    addTearDown(mock.close);
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: mock,
        chunkSize: 100000);
    await proxy.start();
    final socket = await Socket.connect('127.0.0.1', proxy.port);
    addTearDown(socket.destroy);
    socket.write('GET ${playUri().path} HTTP/1.1\r\nHost: localhost\r\n\r\n');
    final subscription = socket.listen((_) {});
    addTearDown(subscription.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await proxy.stop();
    await aborted.future.timeout(const Duration(seconds: 1));
    final head = await client.head(upstream.url('/ok'));
    expect(head.statusCode, 200);
  });

  test('header timeout aborts the request and cancels a late response',
      () async {
    await proxy.stop();
    final pending = Completer<http.StreamedResponse>();
    final cancelled = Completer<void>();
    final body = StreamController<List<int>>(onCancel: cancelled.complete);
    addTearDown(() => unawaited(body.close()));
    Future<void>? abort;
    final mock = MockClient.streaming((req, _) {
      abort = (req as http.Abortable).abortTrigger;
      return pending.future;
    });
    addTearDown(mock.close);
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: mock,
        requestTimeout: const Duration(milliseconds: 50));
    await proxy.start();
    final response =
        await client.get(playUri()).timeout(const Duration(seconds: 1));
    expect(response.statusCode, 502);
    await abort!.timeout(const Duration(seconds: 1));
    pending.complete(http.StreamedResponse(body.stream, 206));
    await cancelled.future.timeout(const Duration(seconds: 1));
  });

  test('accepts a 200 only for an entire requested resource', () async {
    await proxy.stop();
    upstream.ignoreRanges = true;
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: client,
        chunkSize: 100000);
    await proxy.start();
    final response = await client.get(playUri());
    expect(response.statusCode, 200);
    expect(response.bodyBytes, upstream.data);
  });

  test('rejects invalid proxy limits', () {
    for (final size in [0, -1]) {
      expect(
          () => LocalAudioProxy(
              (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
              httpClient: client,
              chunkSize: size),
          throwsArgumentError);
    }
    expect(
        () => LocalAudioProxy(
            (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
            httpClient: client,
            requestTimeout: Duration.zero),
        throwsArgumentError);
  });

  test('serves an HLS playlist generated from the sidx index', () async {
    await proxy.stop();
    upstream = Upstream(0);
    upstream.data = fmp4();
    await upstream.start();
    addTearDown(() => upstream.server.close(force: true));
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: client,
        preferHls: true);
    await proxy.start();
    final playlistUri =
        proxy.uriFor(audio('/ok'), AudioPreference.balanced);
    expect(playlistUri.path, '/p/vid/balanced.m3u8');

    final res = await client.get(playlistUri);
    expect(res.statusCode, 200);
    expect(res.headers['content-type'],
        contains('application/vnd.apple.mpegurl'));
    final lines = const LineSplitter().convert(res.body);
    final media =
        'http://127.0.0.1:${proxy.port}/a/vid/balanced.m4a';
    expect(lines, containsAllInOrder([
      '#EXTM3U',
      '#EXT-X-VERSION:7',
      '#EXT-X-TARGETDURATION:5',
      '#EXT-X-PLAYLIST-TYPE:VOD',
      '#EXT-X-MAP:URI="$media",BYTERANGE="88@0"',
      '#EXTINF:5.000000,',
      '#EXT-X-BYTERANGE:100@156',
      media,
      '#EXTINF:5.000000,',
      '#EXT-X-BYTERANGE:200@256',
      media,
      '#EXTINF:5.000000,',
      '#EXT-X-BYTERANGE:300@456',
      media,
      '#EXT-X-ENDLIST',
    ]));
    // The playlist fetch only reads the head of the file.
    expect(upstream.requests.map((r) => r.$2), ['bytes=0-755']);

    // A segment request as AVPlayer would send it.
    upstream.requests.clear();
    final seg = await client.get(
        Uri.parse('http://127.0.0.1:${proxy.port}/a/vid/balanced.m4a'),
        headers: {'Range': 'bytes=156-255'});
    expect(seg.statusCode, 206);
    expect(seg.bodyBytes, List.filled(100, 1));
    expect(upstream.requests.map((r) => r.$2), ['bytes=156-255']);
  });

  test('redirects to the plain stream when there is no sidx', () async {
    await proxy.stop();
    upstream = Upstream(0);
    upstream.data = Uint8List.fromList(
        [0, 0, 0, 24, ...ascii.encode('ftyp'), ...List.filled(16, 0)]);
    await upstream.start();
    addTearDown(() => upstream.server.close(force: true));
    proxy = LocalAudioProxy(
        (id, pref, {bool forceRefresh = false}) async => audio('/ok'),
        httpClient: client,
        preferHls: true);
    await proxy.start();
    final req = await HttpClient()
        .getUrl(Uri.parse('http://127.0.0.1:${proxy.port}'
            '/p/vid/balanced.m3u8'))
        .then((r) => r.close());
    expect(req.statusCode, 200); // redirected to /a/...
  });

  test('re-resolves and retries once on a transport error', () async {
    await proxy.stop();
    var calls = 0;
    final mock = MockClient.streaming((req, _) async {
      calls++;
      if (calls == 1) {
        throw http.ClientException('connection reset', req.url);
      }
      return http.StreamedResponse(
          Stream.value(upstream.data.sublist(0, 2)), 206,
          contentLength: 2,
          headers: {'content-range': 'bytes 0-1/100000'});
    });
    addTearDown(mock.close);
    proxy = LocalAudioProxy((id, pref, {bool forceRefresh = false}) async {
      lookups.add(forceRefresh);
      return audio('/ok');
    }, httpClient: mock, chunkSize: 30000);
    await proxy.start();
    final res =
        await client.get(playUri(), headers: {'Range': 'bytes=0-1'});
    expect(res.statusCode, 206);
    expect(res.bodyBytes, upstream.data.sublist(0, 2));
    expect(lookups, [false, true]);
  });

  test('transport error still fails after a re-resolve', () async {
    await proxy.stop();
    final mock = MockClient.streaming((req, _) =>
        throw http.ClientException('connection reset', req.url));
    addTearDown(mock.close);
    proxy = LocalAudioProxy((id, pref, {bool forceRefresh = false}) async {
      lookups.add(forceRefresh);
      return audio('/ok');
    }, httpClient: mock);
    await proxy.start();
    final res = await client.get(playUri());
    expect(res.statusCode, 502);
    expect(lookups, [false, true]);
  });

  test('ensureRunning restarts a stopped proxy on the same port', () async {
    final port = proxy.port;
    await proxy.stop();
    expect(proxy.isRunning, isFalse);
    await proxy.ensureRunning();
    expect(proxy.isRunning, isTrue);
    expect(proxy.port, port);
    final res = await client.get(playUri());
    expect(res.statusCode, 200);
  });

  test('ensureRunning falls back to an ephemeral port when taken', () async {
    final port = proxy.port;
    await proxy.stop();
    // Occupy the previous port so rebind must fall back.
    final blocker = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    addTearDown(() => blocker.close(force: true));
    await proxy.ensureRunning();
    expect(proxy.isRunning, isTrue);
    expect(proxy.port, isNot(port));
    final res = await client.get(playUri());
    expect(res.statusCode, 200);
  });

  test('ensureRunning is a no-op while healthy', () async {
    await proxy.ensureRunning();
    expect(proxy.isRunning, isTrue);
  });

  test('unknown paths return 404', () async {
    final res =
        await client.get(Uri.parse('http://127.0.0.1:${proxy.port}/nope'));
    expect(res.statusCode, 404);
  });
}
