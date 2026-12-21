final _idRe = RegExp(r'^[A-Za-z0-9_-]{11}$');
final _urlRes = [
  RegExp(r'youtube\..+?/watch.*?[?&]v=([A-Za-z0-9_-]{11})'),
  RegExp(r'youtu\.be/([A-Za-z0-9_-]{11})'),
  RegExp(r'youtube\..+?/(?:embed|shorts|live|v|e)/([A-Za-z0-9_-]{11})'),
  RegExp(r'youtube-nocookie\..+?/embed/([A-Za-z0-9_-]{11})'),
];

/// Extracts the 11-character video id from an id or any common YouTube URL.
/// Returns null when [input] is not recognised.
String? tryParseVideoId(String input) {
  final value = input.trim();
  if (_idRe.hasMatch(value)) return value;
  for (final re in _urlRes) {
    final match = re.firstMatch(value);
    if (match != null) return match.group(1);
  }
  return null;
}

/// Same as [tryParseVideoId] but throws an [ArgumentError] on invalid input.
String parseVideoId(String input) =>
    tryParseVideoId(input) ??
    (throw ArgumentError.value(
        input, 'input', 'Not a YouTube video id or URL'));
