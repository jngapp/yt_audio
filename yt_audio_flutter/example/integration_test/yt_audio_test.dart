// ignore_for_file: avoid_print

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:logging/logging.dart';
import 'package:yt_audio_example/main.dart';
import 'package:yt_audio_flutter/yt_audio_flutter.dart';

/// On-device checks (run with `flutter test integration_test -d <device>`):
/// WebView JS runtime boots and solves challenges, the fast path resolves,
/// and just_audio actually plays through the loopback proxy.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  Logger.root.level = Level.FINE;
  Logger.root.onRecord.listen((r) => print('${r.loggerName}: ${r.message}'));

  testWidgets('WebView runtime boots the ejs solver and solves challenges', (
    tester,
  ) async {
    final runtime = WebViewJsRuntime();
    final client = YtAudioConfig.bundled;
    final solver = EjsSolver(
      runtime: runtime,
      httpClient: http.Client(),
      store: MemoryStore(),
      modules: client.ejs,
    );
    final sw = Stopwatch()..start();
    await solver.warmUp();
    print('solver warm-up: ${sw.elapsedMilliseconds} ms');
    expect(await runtime.eval('typeof __yta.solve'), 'function');

    final jsClient = client
        .profiles(client.defaultClients)
        .firstWhere((p) => p.requiresJsPlayer);
    final player = await solver.player(jsClient);
    final pr = await PlayerApi(http.Client()).fetch(
      'dQw4w9WgXcQ',
      jsClient,
      signatureTimestamp: player.signatureTimestamp,
    );
    final f = pr.audioFormats.firstWhere(
      (f) => f.signatureCipher != null || f.url != null,
    );
    final n = Uri.parse(f.baseUrl!).queryParameters['n'];
    final s = f.signatureCipher?['s'];
    sw.reset();
    final cold = await solver.solve(player, n: [?n], sig: [?s]);
    print('cold solve: ${sw.elapsedMilliseconds} ms ${json.encode(cold)}');
    if (n != null) expect(cold[n], isNotNull);
    if (s != null) expect(cold[s], isNotNull);

    sw.reset();
    await solver.solve(player, n: [?n], sig: [?s]);
    print('warm solve: ${sw.elapsedMilliseconds} ms');
    await runtime.dispose();
  });

  testWidgets('resolves and plays through the proxy', (tester) async {
    final player = createDemoPlayer();
    final timing = await resolveAndPlay(player, 'https://youtu.be/dQw4w9WgXcQ');
    print('PLAY TIMING: $timing');
    expect(timing.audio.playbackUri.host, '127.0.0.1');
    expect(player.playing, isTrue);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(player.position, greaterThan(const Duration(seconds: 1)));

    // Second resolve hits the cache.
    final sw = Stopwatch()..start();
    await yt.resolve('dQw4w9WgXcQ');
    print('cached resolve: ${sw.elapsedMilliseconds} ms');
    expect(sw.elapsed, lessThan(const Duration(milliseconds: 200)));
    await player.dispose();
  });

  const longVideo = String.fromEnvironment('YTA_LONG_VIDEO_ID');
  testWidgets(
    'long audio starts, seeks both ways, resumes and replaces',
    (tester) async {
      final player = createDemoPlayer();
      addTearDown(player.dispose);
      final timing = await resolveAndPlay(
        player,
        longVideo,
        onStatus: (status) => print('LONG AUDIO: $status'),
      );
      print('LONG AUDIO TIMING: $timing');
      final duration = player.duration;
      expect(duration, isNotNull);
      expect(duration!, greaterThan(const Duration(hours: 20)));

      Future<void> advancesFrom(Duration position) async {
        await player.seek(position).timeout(const Duration(seconds: 30));
        await player.positionStream
            .firstWhere(
              (p) =>
                  p > position + const Duration(seconds: 1) &&
                  p < position + const Duration(seconds: 30),
            )
            .timeout(const Duration(seconds: 30));
      }

      await advancesFrom(
        Duration(milliseconds: duration.inMilliseconds * 3 ~/ 4),
      );
      await advancesFrom(const Duration(minutes: 1));
      await player.pause();
      final pausedAt = player.position;
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(
        (player.position - pausedAt).abs(),
        lessThan(const Duration(seconds: 1)),
      );
      final resumed = player.positionStream
          .firstWhere((p) => p > pausedAt + const Duration(seconds: 1))
          .timeout(const Duration(seconds: 30));
      final playback = player.play();
      await resumed;
      await player.stop();
      await playback;
      final replacement = await resolveAndPlay(player, 'dQw4w9WgXcQ');
      expect(replacement.audio.videoId, 'dQw4w9WgXcQ');
      expect(player.playing, isTrue);
    },
    skip: longVideo.isEmpty,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
