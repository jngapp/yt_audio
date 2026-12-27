import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:yt_audio/yt_audio.dart';

import 'helpers.dart';

class _NoopRuntime implements JsRuntime {
  @override
  Future<void> init(String bootstrap) async {}

  @override
  Future<String> eval(String code) async => '';

  @override
  Future<void> dispose() async {}
}

class FakeSolver extends EjsSolver {
  final solveCalls = <(List<String>, List<String>)>[];

  FakeSolver()
      : super(
            runtime: _NoopRuntime(),
            httpClient: MockClient((_) async => http.Response('', 500)),
            store: MemoryStore(),
            modules: YtAudioConfig.bundled.ejs);

  @override
  bool get isReady => true;

  @override
  Future<void> warmUp() async {}

  @override
  Future<PlayerInfo> player(ClientProfile profile) async =>
      const PlayerInfo('abcd1234', 'player.js', 20000);

  @override
  Future<Map<String, String>> solve(PlayerInfo player,
      {Iterable<String> n = const [], Iterable<String> sig = const []}) async {
    solveCalls.add((n.toList(), sig.toList()));
    return {
      for (final c in [...n, ...sig]) c: 'SOL$c'
    };
  }
}

/// Fake YouTube: per-client player responses and a googlevideo validator.
class FakeYouTube {
  final responses = <int, Map<String, dynamic>>{};
  final delays = <int, Duration>{};
  final playerCalls = <int>[];
  final playerBodies = <int, Map<String, dynamic>>{};
  bool Function(Uri url) gvAccepts = (_) => true;
  final gvCalls = <(Uri, DateTime)>[];

  late final client = MockClient((req) async {
    if (req.url.path == '/youtubei/v1/player') {
      final id = int.parse(req.headers['X-Youtube-Client-Name']!);
      playerCalls.add(id);
      playerBodies[id] = json.decode(req.body) as Map<String, dynamic>;
      await Future<void>.delayed(delays[id] ?? Duration.zero);
      final body = responses[id];
      return body == null
          ? http.Response('{}', 500)
          : http.Response(json.encode(body), 200);
    }
    if (req.url.path == '/videoplayback') {
      gvCalls.add((req.url, DateTime.now()));
      return http.Response('ab', gvAccepts(req.url) ? 206 : 403);
    }
    return http.Response('not found', 404);
  });
}

AudioResolver _resolver(FakeYouTube yt,
        {YtAudioConfig? config,
        EjsSolver? solver,
        AudioPlatform platform = AudioPlatform.ios,
        Duration hedgeDelay = const Duration(milliseconds: 200)}) =>
    AudioResolver(
      httpClient: yt.client,
      config: () => config ?? testConfig(),
      selector: FormatSelector(platform),
      solver: solver,
      hedgeDelay: hedgeDelay,
    );

void main() {
  for (final status in [200, 206]) {
    test('validation cancels a $status body after the probe bytes', () async {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      addTearDown(() => unawaited(body.close()));
      final client = MockClient.streaming((req, _) async {
        if (req.url.path == '/videoplayback') {
          body.add([1, 2, 3, 4]);
          return http.StreamedResponse(body.stream, status);
        }
        return http.StreamedResponse(
          Stream.value(
              utf8.encode(json.encode(playerJson([audioFormat(140)])))),
          200,
        );
      });
      final resolver = AudioResolver(
        httpClient: client,
        config: () => testConfig(jslessClients: ['fast']),
        selector: const FormatSelector(AudioPlatform.ios),
      );
      final audio = await resolver
          .resolve('vid', AudioPreference.balanced)
          .timeout(const Duration(seconds: 1));
      expect(audio.itag, 140);
      expect(cancelled, isTrue);
    });
  }

  test('validation times out when response headers arrive but body stalls',
      () async {
    var cancelled = false;
    final body = StreamController<List<int>>(
      onCancel: () => cancelled = true,
    );
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming((req, _) async {
      if (req.url.path == '/videoplayback') {
        return http.StreamedResponse(body.stream, 206);
      }
      return http.StreamedResponse(
        Stream.value(utf8.encode(json.encode(playerJson([audioFormat(140)])))),
        200,
      );
    });
    final resolver = AudioResolver(
      httpClient: client,
      config: () => testConfig(jslessClients: ['fast'], fallbackClients: []),
      selector: const FormatSelector(AudioPlatform.ios),
      validateTimeout: const Duration(milliseconds: 50),
    );
    await expectLater(
      resolver
          .resolve('vid', AudioPreference.balanced)
          .timeout(const Duration(seconds: 1)),
      throwsA(isA<ResolveFailedException>()),
    );
    expect(cancelled, isTrue);
  });

  test('JS-less client wins without starting the JS client', () async {
    final yt = FakeYouTube()
      ..responses[1] = playerJson([
        audioFormat(140),
        audioFormat(251, mime: 'audio/webm; codecs="opus"')
      ]);
    final audio = await _resolver(yt, solver: FakeSolver())
        .resolve('vid', AudioPreference.balanced);
    expect(audio.client, 'fast');
    expect(audio.itag, 140);
    expect(audio.headers['User-Agent'], 'UA-fast');
    expect(
        audio.expiresAt.isAfter(DateTime.now().add(const Duration(hours: 5))),
        isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(yt.playerCalls, [1]);
  });

  test('hedged JS client starts as soon as JS-less clients fail', () async {
    final solver = FakeSolver();
    final yt = FakeYouTube()
      ..responses[1] = playerJson([], status: 'LOGIN_REQUIRED', reason: 'bot')
      ..responses[2] = playerJson([audioFormat(140, cipherS: 'S1', n: 'N1')])
      ..gvAccepts = (u) =>
          u.queryParameters['sig'] == 'SOLS1' &&
          u.queryParameters['n'] == 'SOLN1';
    final sw = Stopwatch()..start();
    final audio = await _resolver(yt,
            solver: solver, hedgeDelay: const Duration(seconds: 5))
        .resolve('vid', AudioPreference.balanced);
    expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    expect(audio.client, 'jsclient');
    expect(audio.url.queryParameters['sig'], 'SOLS1');
    expect(solver.solveCalls.single.$1, ['N1']);
    expect(solver.solveCalls.single.$2, ['S1']);
    expect(
        yt.playerBodies[2]!['playbackContext']['contentPlaybackContext']
            ['signatureTimestamp'],
        20000);
  });

  test('hedge timer starts JS client when the fast path is slow', () async {
    final yt = FakeYouTube()
      ..responses[1] = playerJson([audioFormat(140)])
      ..delays[1] = const Duration(seconds: 2)
      ..responses[2] = playerJson([audioFormat(140, n: 'N')]);
    final audio = await _resolver(yt, solver: FakeSolver())
        .resolve('vid', AudioPreference.balanced);
    expect(audio.client, 'jsclient');
  });

  test('without solver only JS-less clients are used, then fallbacks',
      () async {
    final yt = FakeYouTube()
      ..responses[1] = playerJson([], status: 'UNPLAYABLE', reason: 'kids')
      ..responses[3] = playerJson([audioFormat(140)]);
    final audio = await _resolver(yt).resolve('vid', AudioPreference.balanced);
    expect(audio.client, 'fallback');
    expect(yt.playerCalls, isNot(contains(2)));
  });

  test('skips formats rejected by googlevideo', () async {
    final yt = FakeYouTube()
      ..responses[1] =
          playerJson([audioFormat(140), audioFormat(139, bitrate: 48000)])
      ..gvAccepts = (u) => u.queryParameters['itag'] != '140';
    final audio = await _resolver(yt).resolve('vid', AudioPreference.balanced);
    expect(audio.itag, 139);
  });

  test('throws VideoUnplayableException when every client says so', () async {
    final yt = FakeYouTube()
      ..responses[1] =
          playerJson([], status: 'ERROR', reason: 'Video unavailable')
      ..responses[3] =
          playerJson([], status: 'ERROR', reason: 'Video unavailable');
    await expectLater(_resolver(yt).resolve('vid', AudioPreference.balanced),
        throwsA(isA<VideoUnplayableException>()));
  });

  test('aggregates errors when everything fails', () async {
    final yt = FakeYouTube()
      ..responses[1] = playerJson([audioFormat(140)])
      ..gvAccepts = (_) => false;
    await expectLater(
        _resolver(yt).resolve('vid', AudioPreference.balanced),
        throwsA(isA<ResolveFailedException>().having((e) => e.errors.keys,
            'errors', containsAll(['fast', 'fallback']))));
  });

  test('never uses clients that need a PO token', () async {
    final yt = FakeYouTube()..responses[1] = playerJson([audioFormat(140)]);
    await _resolver(yt, config: testConfig(jslessClients: ['needspot', 'fast']))
        .resolve('vid', AudioPreference.balanced);
    expect(yt.playerCalls, isNot(contains(4)));
  });

  test('waits for pre-roll ads before validating', () async {
    final yt = FakeYouTube()
      ..responses[1] = {
        ...playerJson([audioFormat(140)]),
        'adPlacements': [
          {
            'adPlacementRenderer': {
              'config': {
                'adPlacementConfig': {'kind': 'AD_PLACEMENT_KIND_START'}
              },
              'renderer': {
                'instreamVideoAdRenderer': {'playerVars': 'length_seconds=1'}
              }
            }
          }
        ],
      };
    final start = DateTime.now();
    await _resolver(yt).resolve('vid', AudioPreference.balanced);
    expect(yt.gvCalls.single.$2.difference(start),
        greaterThanOrEqualTo(const Duration(seconds: 1)));
  });
}
