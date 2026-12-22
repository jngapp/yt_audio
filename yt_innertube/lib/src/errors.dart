/// Exception thrown by InnerTube transports.
class InnertubeException implements Exception {
  final String message;

  /// HTTP status code when the failure came from a response, else null.
  final int? statusCode;

  /// Whether retrying later (or with another path) may succeed.
  final bool retryable;

  const InnertubeException(this.message,
      {this.statusCode, this.retryable = true});

  @override
  String toString() => 'InnertubeException: $message';
}
