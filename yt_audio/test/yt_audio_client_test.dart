import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:yt_audio/yt_audio.dart';

import 'helpers.dart';

void main() {
  late int playerCalls;
  late int serverCalls;
  late bool deviceWorks;
  late Map<String, dynamic>? remoteConfig;

  MockClient mock() => MockClient((req) async {
        if (req.url.path == '/youtubei/v1/player') {
          playerCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return deviceWorks
              ? http.Response(json.encode(playerJson([audioFormat(140)])), 200)
              : http.Response('{}', 500);
        }
        if (req.url.path == '/videoplayback') return http.Response('ab', 206);
        if (req.url.path == '/yta/v1/audio/dQw4w9WgXcQ') {
          serverCalls++;
          expect(req.headers['X-Api-Key'], 'secret');
          expect(
              req.url.queryParameters, {'pref': 'balanced', 'compat': 'm4a'});
          return http.Response(
              json.encode({
                'itag': 140,
                'mime_type': 'audio/mp4',
                'abr': 129.5,
                'content_length': 3449447,
                'duration': 213.1,
                'expires_at': DateTime.now()
                        .add(const Duration(hours: 5))
                        .millisecondsSinceEpoch ~/
                    1000,
                'client': 'tv_samsung',
              }),
              200);
        }
        if (req.url.path == '/config.json') {
          return remoteConfig == null
              ? http.Response('nope', 500)
              : http.Response(json.encode(remoteConfig), 200);
        }
        return http.Response('not found', 404);
      });

  setUp(() {
    playerCalls = 0;
    serverCalls = 0;
    deviceWorks = true;
    remoteConfig = null;
  });

  YtAudio create({KeyValueStore? store, bool useProxy = false}) => YtAudio(
        httpClient: mock(),
        store: store,
        useProxy: useProxy,
        platform: AudioPlatform.ios,
        serverFallback: Uri.parse('https://srv.test/yta'),
        serverApiKey: 'secret',
      );

  test('caches results and de-duplicates concurrent requests', () async {
    final yt = create();
    final results = await Future.wait([
      yt.resolve('dQw4w9WgXcQ'),
      yt.resolve('https://youtu.be/dQw4w9WgXcQ'),
    ]);
    expect(results[0].itag, 140);
    final callsAfterFirst = playerCalls;
    await yt.resolve('dQw4w9WgXcQ');
    expect(playerCalls, callsAfterFirst);
    await yt.resolve('dQw4w9WgXcQ', forceRefresh: true);
    expect(playerCalls, greaterThan(callsAfterFirst));
    await yt.dispose();
  });

  test('URL cache survives restarts through the store', () async {
    final store = MemoryStore();
    await create(store: store).resolve('dQw4w9WgXcQ');
    final calls = playerCalls;
    final audio = await create(store: store).resolve('dQw4w9WgXcQ');
    expect(playerCalls, calls);
    expect(audio.client, YtAudioConfig.bundled.jslessClients.first);
  });

  test('falls back to the server when the device path fails', () async {
    deviceWorks = false;
    final yt = create();
    final audio = await yt.resolve('dQw4w9WgXcQ');
    expect(audio.source, AudioSourceKind.server);
    expect(audio.url.toString(),
        'https://srv.test/yta/v1/audio/dQw4w9WgXcQ/stream?pref=balanced&compat=m4a&itag=140');
    expect(audio.headers, {'X-Api-Key': 'secret'});
    expect(audio.bitrate, 129500);
    expect(serverCalls, 1);
  });

  test('returns a loopback proxy URL when useProxy is set', () async {
    final yt = create(useProxy: true);
    final audio = await yt.resolve('dQw4w9WgXcQ');
    expect(audio.playbackUri.host, '127.0.0.1');
    expect(audio.playbackUri.path, '/p/dQw4w9WgXcQ/balanced.m3u8');
    expect(audio.url.host, 'gv.test');
    await yt.dispose();
  });

  test('forwards configured proxy chunk size to upstream requests', () async {
    final ranges = <String>[];
    final upstream = MockClient((req) async {
      if (req.url.path == '/youtubei/v1/player') {
        return http.Response(json.encode(playerJson([audioFormat(140)])), 200);
      }
      final range = req.headers['Range']!;
      ranges.add(range);
      final parts = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(parts[1]!);
      final end = int.parse(parts[2]!);
      return http.Response.bytes(List.filled(end - start + 1, 7), 206,
          headers: {'content-range': 'bytes $start-$end/1000'});
    });
    addTearDown(upstream.close);
    final yt = YtAudio(
        httpClient: upstream,
        platform: AudioPlatform.android,
        proxyChunkSize: 64);
    addTearDown(yt.dispose);
    final audio = await yt.resolve('dQw4w9WgXcQ');
    ranges.clear();
    final response =
        await http.get(audio.playbackUri, headers: {'Range': 'bytes=100-199'});
    expect(response.statusCode, 206);
    expect(response.bodyBytes, List.filled(100, 7));
    expect(ranges, ['bytes=100-163', 'bytes=164-199']);
  });

  test('validates public proxy limits', () {
    expect(() => YtAudio(proxyChunkSize: 0), throwsArgumentError);
    expect(() => YtAudio(proxyChunkSize: -1), throwsArgumentError);
    expect(
        () => YtAudio(proxyRequestTimeout: Duration.zero), throwsArgumentError);
  });

  group('RemoteConfigLoader', () {
    test('uses bundled config, then stores a valid remote config', () async {
      final store = MemoryStore();
      final loader = RemoteConfigLoader(
          url: Uri.parse('https://cfg.test/config.json'),
          store: store,
          httpClient: mock());
      expect((await loader.loadCached()).generatedAt,
          YtAudioConfig.bundled.generatedAt);

      remoteConfig = {
        ...YtAudioConfig.bundled.toJson(),
        'generatedAt': '2999-01-01T00:00:00Z',
        'jslessClients': ['ios_producer'],
      };
      final fresh = await loader.refresh();
      expect(fresh!.jslessClients, ['ios_producer']);
      expect((await loader.loadCached()).jslessClients, ['ios_producer']);
      expect(await loader.refresh(), isNull, reason: 'not due yet');
    });

    test('ignores invalid remote config', () async {
      remoteConfig = {'schemaVersion': 42};
      final loader = RemoteConfigLoader(
          url: Uri.parse('https://cfg.test/config.json'),
          store: MemoryStore(),
          httpClient: mock());
      expect(await loader.refresh(), isNull);
      expect((await loader.loadCached()).generatedAt,
          YtAudioConfig.bundled.generatedAt);
    });
  });

  test('UrlCache expires entries before the URL does', () async {
    final cache = UrlCache(margin: const Duration(minutes: 10));
    ResolvedAudio a(Duration ttl) => ResolvedAudio(
        videoId: 'v',
        url: Uri.parse('https://x'),
        mimeType: 'audio/mp4',
        itag: 140,
        bitrate: 1,
        expiresAt: DateTime.now().add(ttl),
        client: 'c');
    await cache.put(a(const Duration(minutes: 5)), AudioPreference.balanced);
    expect(await cache.get('v', AudioPreference.balanced), isNull);
    await cache.put(a(const Duration(hours: 1)), AudioPreference.balanced);
    expect(await cache.get('v', AudioPreference.balanced), isNotNull);
    expect(await cache.get('v', AudioPreference.bestQuality), isNull);
  });
}
