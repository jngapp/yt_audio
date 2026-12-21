/// An audio-only adaptive format from a `/player` response.
class AudioFormat {
  final int itag;
  final String mimeType;
  final int bitrate;
  final int? contentLength;
  final int? approxDurationMs;

  /// Direct URL (may still need the `n` challenge solved).
  final String? url;

  /// Ciphered URL parts (`s`, `sp`, `url`) when [url] is null.
  final Map<String, String>? signatureCipher;
  final String? audioTrackId;
  final bool isDefaultAudioTrack;
  final bool isDrc;

  const AudioFormat({
    required this.itag,
    required this.mimeType,
    required this.bitrate,
    this.contentLength,
    this.approxDurationMs,
    this.url,
    this.signatureCipher,
    this.audioTrackId,
    this.isDefaultAudioTrack = true,
    this.isDrc = false,
  });

  /// `audio/mp4` or `audio/webm`.
  String get container => mimeType.split(';').first.trim();

  String get extension => container == 'audio/webm' ? 'webm' : 'm4a';

  bool get isMp4a => container == 'audio/mp4';

  /// The raw URL before challenges are solved.
  String? get baseUrl => url ?? signatureCipher?['url'];

  factory AudioFormat.fromJson(Map<String, dynamic> json) {
    final cipher = (json['signatureCipher'] ?? json['cipher']) as String?;
    final track = json['audioTrack'] as Map?;
    final xtags = json['xtags'] as String? ?? '';
    return AudioFormat(
      itag: json['itag'] as int,
      mimeType: json['mimeType'] as String,
      bitrate: (json['bitrate'] ?? json['averageBitrate'] ?? 0) as int,
      contentLength: int.tryParse('${json['contentLength']}'),
      approxDurationMs: int.tryParse('${json['approxDurationMs']}'),
      url: json['url'] as String?,
      signatureCipher: cipher == null ? null : Uri.splitQueryString(cipher),
      audioTrackId: track?['id'] as String?,
      isDefaultAudioTrack: track == null || track['audioIsDefault'] == true,
      isDrc: json['isDrc'] == true || xtags.contains('drc'),
    );
  }
}

/// The subset of a `/player` response needed for audio playback.
class PlayerResponse {
  final String status;
  final String? reason;
  final List<AudioFormat> audioFormats;
  final String? hlsManifestUrl;
  final int? expiresInSeconds;
  final bool isLive;
  final String? title;
  final int? lengthSeconds;

  /// Seconds of pre-roll ads (or until they become skippable). googlevideo
  /// answers 403 until this time has passed (same as yt-dlp's
  /// `available_at`). JS-less clients usually have none.
  final int adWaitSeconds;

  const PlayerResponse({
    required this.status,
    this.reason,
    this.audioFormats = const [],
    this.hlsManifestUrl,
    this.expiresInSeconds,
    this.isLive = false,
    this.title,
    this.lengthSeconds,
    this.adWaitSeconds = 0,
  });

  bool get isPlayable => status == 'OK';

  static int _adWait(Map json) {
    final renderers = <Map>[];
    for (final p in (json['adPlacements'] as List? ?? const [])) {
      final r = (p as Map)['adPlacementRenderer'] as Map?;
      if (r?['config']?['adPlacementConfig']?['kind'] !=
          'AD_PLACEMENT_KIND_START') {
        continue;
      }
      final iv = (r!['renderer'] as Map?)?['instreamVideoAdRenderer'];
      if (iv is Map) renderers.add(iv);
    }
    for (final s in (json['adSlots'] as List? ?? const [])) {
      final r = (s as Map)['adSlotRenderer'] as Map?;
      if (r?['adSlotMetadata']?['triggerEvent'] !=
          'SLOT_TRIGGER_EVENT_BEFORE_CONTENT') {
        continue;
      }
      final content = r!['fulfillmentContent']?['fulfilledLayout']
          ?['playerBytesAdLayoutRenderer']?['renderingContent'] as Map?;
      if (content == null) continue;
      final contents = [
        content,
        for (final l in (content['playerBytesSequentialLayoutRenderer']
                ?['sequentialLayouts'] as List? ??
            const []))
          (l as Map)['playerBytesAdLayoutRenderer']?['renderingContent']
      ];
      for (final c in contents) {
        final iv = (c as Map?)?['instreamVideoAdRenderer'];
        if (iv is Map) renderers.add(iv);
      }
    }
    var wait = 0.0;
    for (final iv in renderers) {
      final vars = Uri.splitQueryString(iv['playerVars'] as String? ?? '');
      double? duration = double.tryParse(vars['length_seconds'] ?? '');
      final skipMs = iv['skipOffsetMilliseconds'];
      if (skipMs is num) duration = skipMs / 1000;
      if (duration != null) wait += duration;
    }
    return wait.ceil();
  }

  factory PlayerResponse.fromJson(Map<String, dynamic> json) {
    final playability = json['playabilityStatus'] as Map? ?? const {};
    final streaming = json['streamingData'] as Map? ?? const {};
    final details = json['videoDetails'] as Map? ?? const {};
    final reason = playability['reason'] as String? ??
        ((playability['errorScreen'] as Map?)?['playerErrorMessageRenderer']
            as Map?)?['reason']?['simpleText'] as String?;
    return PlayerResponse(
      status: playability['status'] as String? ?? 'UNKNOWN',
      reason: reason,
      audioFormats: [
        for (final f in (streaming['adaptiveFormats'] as List? ?? const []))
          if (((f as Map)['mimeType'] as String? ?? '').startsWith('audio/'))
            AudioFormat.fromJson(Map<String, dynamic>.from(f)),
      ],
      hlsManifestUrl: streaming['hlsManifestUrl'] as String?,
      expiresInSeconds: int.tryParse('${streaming['expiresInSeconds']}'),
      isLive: details['isLive'] == true,
      title: details['title'] as String?,
      lengthSeconds: int.tryParse('${details['lengthSeconds']}'),
      adWaitSeconds: _adWait(json),
    );
  }
}
