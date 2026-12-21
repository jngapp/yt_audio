enum AudioSourceKind { device, server }

/// A playable audio stream for one video.
class ResolvedAudio {
  final String videoId;

  /// Upstream URL (googlevideo, or the fallback server's stream endpoint).
  final Uri url;

  /// Headers that must accompany requests to [url].
  final Map<String, String> headers;
  final String mimeType;
  final int itag;
  final int bitrate;
  final int? contentLength;
  final Duration? duration;
  final DateTime expiresAt;

  /// Client id that produced the URL (e.g. `visionos`) or `server`.
  final String client;
  final AudioSourceKind source;

  /// What the player should open: [url] or the local proxy URL.
  final Uri playbackUri;

  ResolvedAudio({
    required this.videoId,
    required this.url,
    this.headers = const {},
    required this.mimeType,
    required this.itag,
    required this.bitrate,
    this.contentLength,
    this.duration,
    required this.expiresAt,
    required this.client,
    this.source = AudioSourceKind.device,
    Uri? playbackUri,
  }) : playbackUri = playbackUri ?? url;

  String get extension => mimeType.contains('webm') ? 'webm' : 'm4a';

  bool isFresh([Duration margin = const Duration(minutes: 10)]) =>
      DateTime.now().add(margin).isBefore(expiresAt);

  ResolvedAudio withPlaybackUri(Uri uri) => ResolvedAudio(
        videoId: videoId,
        url: url,
        headers: headers,
        mimeType: mimeType,
        itag: itag,
        bitrate: bitrate,
        contentLength: contentLength,
        duration: duration,
        expiresAt: expiresAt,
        client: client,
        source: source,
        playbackUri: uri,
      );

  factory ResolvedAudio.fromJson(Map<String, dynamic> json) => ResolvedAudio(
        videoId: json['videoId'] as String,
        url: Uri.parse(json['url'] as String),
        headers: Map<String, String>.from(json['headers'] as Map? ?? {}),
        mimeType: json['mimeType'] as String,
        itag: json['itag'] as int,
        bitrate: json['bitrate'] as int,
        contentLength: json['contentLength'] as int?,
        duration: json['durationMs'] == null
            ? null
            : Duration(milliseconds: json['durationMs'] as int),
        expiresAt: DateTime.parse(json['expiresAt'] as String),
        client: json['client'] as String,
        source: AudioSourceKind.values.byName(json['source'] as String),
      );

  Map<String, dynamic> toJson() => {
        'videoId': videoId,
        'url': url.toString(),
        'headers': headers,
        'mimeType': mimeType,
        'itag': itag,
        'bitrate': bitrate,
        'contentLength': contentLength,
        'durationMs': duration?.inMilliseconds,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'client': client,
        'source': source.name,
      };

  @override
  String toString() =>
      'ResolvedAudio($videoId, itag $itag, $mimeType, ${bitrate ~/ 1000}kbps, '
      'via $client/${source.name}, expires $expiresAt)';
}
