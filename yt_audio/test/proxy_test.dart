import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:yt_audio/src/proxy/mp4_patch.dart';
import 'package:yt_audio/yt_audio.dart';

/// Minimal googlevideo stand-in: serves [data] with Range support, rejects
/// paths starting with /expired, and records requests.
class Upstream {
  final Uint8List data;
  final requests = <(String path, String? range, String? ua)>[];
  late HttpServer server;

  Upstream(int size)
      : data = Uint8List.fromList(List.generate(size, (i) => i % 251));

  Upstream.bytes(this.data);

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final range = req.headers.value('range');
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
        res.headers.set('content-range', 'bytes $start-$end/${data.length}');
      }
      res.headers.contentLength = end - start + 1;
      res.add(data.sublist(start, end + 1));
      await res.close();
    });
  }

  Uri url(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');
}

Uint8List box(String type, List<int> body) => Uint8List.fromList([
      ...(ByteData(4)..setUint32(0, body.length + 8)).buffer.asUint8List(),
      ...type.codeUnits,
      ...body,
    ]);

/// YouTube-style fragmented m4a: durations in mvhd/mdhd plus fragments.
Uint8List fragmentedMp4(int size, {bool fragmented = true}) {
  final mdhd = ByteData(24)
    ..setUint32(12, 44100)
    ..setUint32(16, 9397248);
  final head = [
    ...box('ftyp', 'dash\x00\x00\x00\x00iso6mp41'.codeUnits),
    ...box('moov', [
      ...box('mvhd', List.filled(100, 7)),
      if (fragmented) ...box('mvex', box('trex', List.filled(24, 0))),
      ...box('trak', [
        ...box('tkhd', List.filled(84, 0)),
        ...box('mdia', box('mdhd', mdhd.buffer.asUint8List())),
      ]),
    ]),
  ];
  return Uint8List.fromList(
      [...head, ...List.generate(size - head.length, (i) => i % 251 + 1)]);
}

void main() {
  group('locateFragmentedMdhdDuration', () {
    test('finds the mdhd duration of a fragmented file', () {
      final data = fragmentedMp4(4000);
      final span = locateFragmentedMdhdDuration(data)!;
      expect(ByteData.sublistView(data).getUint32(span.start), 9397248);
      expect(span.end - span.start, 4);
    });

    test('ignores non-fragmented and truncated files', () {
      expect(
          locateFragmentedMdhdDuration(fragmentedMp4(4000, fragmented: false)),
          isNull);
      expect(locateFragmentedMdhdDuration(fragmentedMp4(4000).sublist(0, 100)),
          isNull);
      expect(locateFragmentedMdhdDuration(Uint8List(64)), isNull);
    });
  });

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

  test('zeroes the mdhd duration of fragmented mp4 (iOS double duration)',
      () async {
    final data = fragmentedMp4(100000);
    final span = locateFragmentedMdhdDuration(data)!;
    final expected = Uint8List.fromList(data)
      ..fillRange(span.start, span.end, 0);
    await upstream.server.close(force: true);
    upstream = Upstream.bytes(data);
    await upstream.start();

    final full = await client.get(playUri());
    expect(full.bodyBytes, expected);

    final probe = await client.get(playUri(), headers: {'Range': 'bytes=0-1'});
    expect(probe.bodyBytes, data.sublist(0, 2));

    final mid = await client.get(playUri(),
        headers: {'Range': 'bytes=${span.start + 1}-${span.start + 99}'});
    expect(mid.bodyBytes, expected.sublist(span.start + 1, span.start + 100));

    final tail =
        await client.get(playUri(), headers: {'Range': 'bytes=50000-'});
    expect(tail.bodyBytes, data.sublist(50000));
  });

  test('unknown paths return 404', () async {
    final res =
        await client.get(Uri.parse('http://127.0.0.1:${proxy.port}/nope'));
    expect(res.statusCode, 404);
  });
}
