import 'dart:async';
import 'dart:io';

import 'package:just_audio/just_audio.dart';
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yt_audio_flutter/yt_audio_flutter.dart';

final yt = createYtAudio(
  proxyChunkSize: Platform.isIOS ? 512 * 1024 : 10 * 1024 * 1024,
  // Optional: point these at your yt_audio_server deployment.
  remoteConfigUrl: const String.fromEnvironment('YTA_CONFIG_URL').isEmpty
      ? null
      : Uri.parse(const String.fromEnvironment('YTA_CONFIG_URL')),
  serverFallback: const String.fromEnvironment('YTA_SERVER').isEmpty
      ? null
      : Uri.parse(const String.fromEnvironment('YTA_SERVER')),
  serverApiKey: const String.fromEnvironment('YTA_API_KEY').isEmpty
      ? null
      : const String.fromEnvironment('YTA_API_KEY'),
);

void main() {
  Logger.root.level = Level.FINE;
  Logger.root.onRecord.listen(
    (r) => debugPrint('${r.loggerName}: ${r.message}'),
  );
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(yt.warmUp());
  runApp(const MaterialApp(home: DemoPage()));
}

/// Result of one resolve + play measurement.
class PlayTiming {
  final ResolvedAudio audio;
  final Duration toUrl;
  final Duration toFirstAudio;
  final Duration toPrepared;

  PlayTiming(this.audio, this.toUrl, this.toFirstAudio, this.toPrepared);

  @override
  String toString() =>
      'URL in ${toUrl.inMilliseconds} ms, prepared in '
      '${toPrepared.inMilliseconds} ms, audio in '
      '${toFirstAudio.inMilliseconds} ms\n$audio\n'
      'size: ${audio.contentLength ?? 'unknown'} bytes, '
      'duration: ${audio.duration ?? 'unknown'}';
}

/// Resolves [input] and starts playback, returning the timings.
Future<PlayTiming> resolveAndPlay(
  AudioPlayer player,
  String input, {
  AudioPreference preference = AudioPreference.balanced,
  void Function(String)? onStatus,
}) async {
  final sw = Stopwatch()..start();
  onStatus?.call('Resolving audio URL...');
  final audio = await yt
      .resolve(input, preference: preference)
      .timeout(
        const Duration(seconds: 45),
        onTimeout: () =>
            throw TimeoutException('Audio URL resolution timed out'),
      );
  final toUrl = sw.elapsed;
  onStatus?.call(
    'URL resolved in ${toUrl.inMilliseconds} ms. '
    'Preparing ${audio.mimeType}, ${audio.bitrate ~/ 1000} kbps, '
    '${audio.contentLength ?? 'unknown'} bytes...',
  );
  try {
    await player
        .setUrl(audio.playbackUri.toString())
        .timeout(
          const Duration(seconds: 30),
          onTimeout: () =>
              throw TimeoutException('Player preparation timed out'),
        );
    final toPrepared = sw.elapsed;
    onStatus?.call('Player prepared. Waiting for first audio...');
    final started = Completer<void>();
    final positions = player.positionStream.listen(
      (p) {
        if (p > Duration.zero && !started.isCompleted) started.complete();
      },
      onError: (Object e, StackTrace s) {
        if (!started.isCompleted) started.completeError(e, s);
      },
    );
    unawaited(
      player.play().catchError((Object e, StackTrace s) {
        if (!started.isCompleted) started.completeError(e, s);
      }),
    );
    try {
      await started.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw TimeoutException('First audio timed out'),
      );
    } finally {
      await positions.cancel();
    }
    return PlayTiming(audio, toUrl, sw.elapsed, toPrepared);
  } on Object {
    await player.stop();
    rethrow;
  }
}

AudioPlayer createDemoPlayer() => AudioPlayer(
  audioLoadConfiguration: Platform.isIOS
      ? const AudioLoadConfiguration(
          darwinLoadControl: DarwinLoadControl(
            preferredForwardBufferDuration: Duration(seconds: 30),
            automaticallyWaitsToMinimizeStalling: bool.fromEnvironment(
              'YTA_IOS_WAIT_TO_MINIMIZE_STALLING',
              defaultValue: true,
            ),
          ),
        )
      : null,
);

class DemoPage extends StatefulWidget {
  const DemoPage({super.key});

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  final _player = createDemoPlayer();
  final _input = TextEditingController(text: 'https://youtu.be/dQw4w9WgXcQ');
  var _pref = AudioPreference.balanced;
  String _status = 'Idle';
  bool _busy = false;

  Future<void> _play() async {
    setState(() {
      _busy = true;
      _status = 'Resolving...';
    });
    try {
      final timing = await resolveAndPlay(
        _player,
        _input.text,
        preference: _pref,
        onStatus: (status) {
          if (mounted) setState(() => _status = status);
        },
      );
      if (mounted) setState(() => _status = timing.toString());
    } catch (e) {
      if (mounted) setState(() => _status = 'Error: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _player.dispose();
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('yt_audio demo')),
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _input,
            decoration: const InputDecoration(labelText: 'YouTube URL or id'),
          ),
          const SizedBox(height: 12),
          SegmentedButton<AudioPreference>(
            segments: [
              for (final p in AudioPreference.values)
                ButtonSegment(value: p, label: Text(p.name)),
            ],
            selected: {_pref},
            onSelectionChanged: (s) => setState(() => _pref = s.first),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy ? null : _play,
            child: const Text('Play'),
          ),
          OutlinedButton(onPressed: _player.stop, child: const Text('Stop')),
          const SizedBox(height: 12),
          Text('JS solver ready: ${yt.solverReady}'),
          const SizedBox(height: 12),
          SelectableText(_status),
        ],
      ),
    ),
  );
}
