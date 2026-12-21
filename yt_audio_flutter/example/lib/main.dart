import 'dart:async';

import 'package:just_audio/just_audio.dart';
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yt_audio_flutter/yt_audio_flutter.dart';

final yt = createYtAudio(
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

  PlayTiming(this.audio, this.toUrl, this.toFirstAudio);

  @override
  String toString() =>
      'URL in ${toUrl.inMilliseconds} ms, audio in '
      '${toFirstAudio.inMilliseconds} ms\n$audio';
}

/// Resolves [input] and starts playback, returning the timings.
Future<PlayTiming> resolveAndPlay(
  AudioPlayer player,
  String input, {
  AudioPreference preference = AudioPreference.balanced,
}) async {
  final sw = Stopwatch()..start();
  final audio = await yt.resolve(input, preference: preference);
  final toUrl = sw.elapsed;
  await player.setUrl(audio.playbackUri.toString());
  unawaited(player.play());
  await player.positionStream
      .firstWhere((p) => p > Duration.zero)
      .timeout(const Duration(seconds: 30));
  return PlayTiming(audio, toUrl, sw.elapsed);
}

class DemoPage extends StatefulWidget {
  const DemoPage({super.key});

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  final _player = AudioPlayer();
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
      );
      setState(() => _status = timing.toString());
    } catch (e) {
      setState(() => _status = 'Error: $e');
    } finally {
      setState(() => _busy = false);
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
