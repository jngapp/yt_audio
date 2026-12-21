/// Base exception thrown by yt_audio.
class YtAudioException implements Exception {
  final String message;

  /// Whether retrying later (or with another path) may succeed.
  final bool retryable;

  const YtAudioException(this.message, {this.retryable = true});

  @override
  String toString() => 'YtAudioException: $message';
}

/// The video itself is not playable (private, removed, region locked, ...).
class VideoUnplayableException extends YtAudioException {
  final String videoId;
  final String status;

  const VideoUnplayableException(this.videoId, this.status, String reason)
      : super(reason, retryable: false);

  @override
  String toString() => 'VideoUnplayableException($videoId, $status): $message';
}

/// Every resolution path failed; [errors] holds the per-path causes.
class ResolveFailedException extends YtAudioException {
  final String videoId;
  final Map<String, Object> errors;

  ResolveFailedException(this.videoId, this.errors)
      : super('Could not resolve audio for $videoId: '
            '${errors.entries.map((e) => '${e.key}: ${e.value}').join('; ')}');
}
