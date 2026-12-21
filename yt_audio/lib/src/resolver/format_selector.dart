import 'dart:io';

import '../innertube/player_response.dart';

enum AudioPreference {
  /// Lowest acceptable bitrate (e.g. itag 139/249): smallest first chunk.
  fastStart,

  /// Universal AAC 128k (itag 140) first: plays everywhere, quick to start.
  balanced,

  /// Highest bitrate the platform can decode.
  bestQuality,
}

enum AudioPlatform {
  /// AVPlayer: AAC (audio/mp4) only.
  ios,

  /// ExoPlayer: AAC and Opus.
  android,

  other;

  static AudioPlatform get current => Platform.isIOS || Platform.isMacOS
      ? AudioPlatform.ios
      : Platform.isAndroid
          ? AudioPlatform.android
          : AudioPlatform.other;
}

class FormatSelector {
  final AudioPlatform platform;

  const FormatSelector(this.platform);

  static const _balancedOrder = {
    AudioPlatform.ios: [140, 139],
    AudioPlatform.android: [140, 251, 250, 249, 139],
    AudioPlatform.other: [140, 251, 250, 249, 139],
  };

  bool isSupported(AudioFormat f) => platform != AudioPlatform.ios || f.isMp4a;

  /// Returns playable formats, best candidate first.
  List<AudioFormat> rank(List<AudioFormat> formats, AudioPreference pref) {
    final candidates =
        formats.where((f) => isSupported(f) && f.baseUrl != null).toList();
    int trackScore(AudioFormat f) =>
        (f.isDefaultAudioTrack ? 0 : 2) + (f.isDrc ? 1 : 0);
    final order = _balancedOrder[platform]!;
    int orderIndex(AudioFormat f) {
      final i = order.indexOf(f.itag);
      return i < 0 ? order.length : i;
    }

    candidates.sort((a, b) {
      final t = trackScore(a).compareTo(trackScore(b));
      if (t != 0) return t;
      switch (pref) {
        case AudioPreference.fastStart:
          return a.bitrate.compareTo(b.bitrate);
        case AudioPreference.bestQuality:
          return b.bitrate.compareTo(a.bitrate);
        case AudioPreference.balanced:
          final o = orderIndex(a).compareTo(orderIndex(b));
          return o != 0 ? o : b.bitrate.compareTo(a.bitrate);
      }
    });
    return candidates;
  }
}
