import 'dart:convert';

import 'package:http/http.dart' as http;

import '../errors.dart';
import '../resolver/format_selector.dart';
import '../resolver/resolved_audio.dart';

/// Resolves through the self-hosted `yt_audio_server` (yt-dlp). The server
/// streams the bytes itself because googlevideo URLs are bound to the IP that
/// requested them.
class ServerResolver {
  final Uri baseUri;
  final String? apiKey;
  final http.Client _http;
  final Duration timeout;

  ServerResolver(Uri baseUri,
      {this.apiKey,
      required http.Client httpClient,
      this.timeout = const Duration(seconds: 20)})
      : baseUri = baseUri.path.endsWith('/')
            ? baseUri
            : baseUri.replace(path: '${baseUri.path}/'),
        _http = httpClient;

  Map<String, String> get _auth => {if (apiKey != null) 'X-Api-Key': apiKey!};

  Future<ResolvedAudio> resolve(
      String videoId, AudioPreference pref, AudioPlatform platform) async {
    final query = {
      'pref': pref.name,
      'compat': platform == AudioPlatform.ios ? 'm4a' : 'any',
    };
    final info =
        baseUri.resolve('v1/audio/$videoId').replace(queryParameters: query);
    final res = await _http.get(info, headers: _auth).timeout(timeout);
    if (res.statusCode != 200) {
      throw YtAudioException(
          'Server fallback failed (${res.statusCode}): ${res.body}',
          retryable: res.statusCode != 404);
    }
    final data = json.decode(res.body) as Map<String, dynamic>;
    final itag = int.parse('${data['itag']}');
    return ResolvedAudio(
      videoId: videoId,
      url: baseUri
          .resolve('v1/audio/$videoId/stream')
          .replace(queryParameters: {...query, 'itag': '$itag'}),
      headers: _auth,
      mimeType: data['mime_type'] as String,
      itag: itag,
      bitrate: ((data['abr'] as num? ?? 0) * 1000).round(),
      contentLength: data['content_length'] as int?,
      duration: data['duration'] == null
          ? null
          : Duration(milliseconds: ((data['duration'] as num) * 1000).round()),
      expiresAt: data['expires_at'] is num
          ? DateTime.fromMillisecondsSinceEpoch(
              (data['expires_at'] as num).toInt() * 1000,
              isUtc: true)
          : DateTime.now().add(const Duration(hours: 1)),
      client: 'server:${data['client'] ?? 'yt-dlp'}',
      source: AudioSourceKind.server,
    );
  }
}
