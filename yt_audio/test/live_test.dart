@Tags(['live'])
library;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:yt_audio/yt_audio.dart';

/// Videos covering common cases. Override with YTA_LIVE_IDS=id1,id2.
final _ids = (Platform.environment['YTA_LIVE_IDS'] ?? 'dQw4w9WgXcQ,jNQXAC9IVRw')
    .split(',');

String? _nodeOrDeno() {
  for (final exe in ['node', 'deno']) {
    try {
      if (Process.runSync(exe, ['--version']).exitCode == 0) return exe;
    } on ProcessException {
      continue;
    }
  }
  return null;
}

JsRuntime _runtime(String exe) =>
    exe == 'node' ? ProcessJsRuntime.node() : ProcessJsRuntime.deno();

Future<void> _expectPlayable(ResolvedAudio audio, Uri uri,
    [Map<String, String> headers = const {}]) async {
  final res =
      await http.get(uri, headers: {...headers, 'Range': 'bytes=0-65535'});
  expect(res.statusCode, 206, reason: 'GET $uri');
  expect(res.bodyBytes.length, 65536);
  if (audio.contentLength != null) {
    expect(res.headers['content-range'], endsWith('/${audio.contentLength}'));
  }
}

void main() {
  Logger.root.level = Level.FINE;
  Logger.root.onRecord.listen((r) => print('${r.loggerName}: ${r.message}'));

  final js = _nodeOrDeno();

  group('JS-less fast path', () {
    for (final id in _ids) {
      test(id, () async {
        final yt = YtAudio(useProxy: false, platform: AudioPlatform.ios);
        addTearDown(yt.dispose);
        final sw = Stopwatch()..start();
        final audio = await yt.resolve(id);
        print('fast path $id: ${sw.elapsedMilliseconds} ms -> $audio');
        expect(audio.mimeType, startsWith('audio/mp4'));
        expect(yt.config.clients[audio.client]!.requiresJsPlayer, isFalse);
        await _expectPlayable(audio, audio.playbackUri, audio.headers);
      });
    }
  });

  group('JS solver path', () {
    for (final id in _ids) {
      test(id, () async {
        final client = http.Client();
        final store = MemoryStore();
        final runtime = _runtime(js!);
        addTearDown(() async {
          await runtime.dispose();
          client.close();
        });
        final base = YtAudioConfig.bundled;
        final jsOnly = YtAudioConfig(
          generatedAt: base.generatedAt,
          clients: base.clients,
          defaultClients: base.defaultClients
              .where((c) => base.clients[c]!.requiresJsPlayer)
              .toList(),
          jslessClients: const [],
          ejs: base.ejs,
        );
        final solver = EjsSolver(
            runtime: runtime,
            httpClient: client,
            store: store,
            modules: base.ejs);
        await solver.warmUp();
        final resolver = AudioResolver(
          httpClient: client,
          config: () => jsOnly,
          selector: const FormatSelector(AudioPlatform.android),
          solver: solver,
        );
        var sw = Stopwatch()..start();
        final ResolvedAudio audio;
        try {
          audio = await resolver.resolve(id, AudioPreference.bestQuality);
        } on VideoUnplayableException catch (e) {
          // IP reputation (common on CI/datacenter IPs), not a code failure.
          if (!e.message.contains('bot')) rethrow;
          markTestSkipped('Bot check for this IP: ${e.message}');
          return;
        }
        print('js path cold $id: ${sw.elapsedMilliseconds} ms -> $audio');
        await _expectPlayable(audio, audio.url, audio.headers);

        sw = Stopwatch()..start();
        final again = await resolver.resolve(id, AudioPreference.bestQuality);
        print('js path warm $id: ${sw.elapsedMilliseconds} ms');
        expect(again.itag, audio.itag);
      });
    }
  }, skip: js == null ? 'node/deno not installed' : null);

  test('local proxy streams with ranges', () async {
    final yt = YtAudio(platform: AudioPlatform.android);
    addTearDown(yt.dispose);
    final audio = await yt.resolve(_ids.first);
    expect(audio.playbackUri.host, '127.0.0.1');
    await _expectPlayable(audio, audio.playbackUri);

    final total = audio.contentLength!;
    final tail = await http
        .get(audio.playbackUri, headers: {'Range': 'bytes=${total - 1000}-'});
    expect(tail.statusCode, 206);
    expect(tail.bodyBytes.length, 1000);

    final full = await http.get(audio.playbackUri);
    expect(full.statusCode, 200);
    expect(full.bodyBytes.length, total);
  });
}
