import 'dart:convert';
import 'dart:io';

import 'package:yt_audio/yt_audio.dart';

Map<String, dynamic> fixture(String name) =>
    json.decode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

/// Test config with one JS-less client, one JS client and one fallback.
YtAudioConfig testConfig({
  List<String> defaultClients = const ['jsclient', 'fast'],
  List<String> jslessClients = const ['fast'],
  List<String> fallbackClients = const ['fallback'],
}) {
  ClientProfile p(String id, int nameId, {bool js = false, bool pot = false}) =>
      ClientProfile(
        id: id,
        client: {
          'clientName': id.toUpperCase(),
          'clientVersion': '1.0',
          'userAgent': 'UA-$id',
        },
        clientNameId: nameId,
        requiresJsPlayer: js,
        requiresPoToken: pot,
      );
  return YtAudioConfig(
    generatedAt: '2000-01-01T00:00:00Z',
    clients: {
      for (final c in [
        p('fast', 1),
        p('jsclient', 2, js: true),
        p('fallback', 3),
        p('needspot', 4, pot: true),
      ])
        c.id: c,
    },
    defaultClients: defaultClients,
    jslessClients: jslessClients,
    fallbackClients: fallbackClients,
    ejs: YtAudioConfig.bundled.ejs,
  );
}

/// Builds a `/player` response with the given audio formats.
Map<String, dynamic> playerJson(List<Map<String, dynamic>> formats,
        {String status = 'OK', String? reason}) =>
    {
      'playabilityStatus': {
        'status': status,
        if (reason != null) 'reason': reason,
      },
      'streamingData': {
        'expiresInSeconds': '21540',
        'adaptiveFormats': formats
      },
      'videoDetails': {'videoId': 'dQw4w9WgXcQ', 'isLive': false},
    };

Map<String, dynamic> audioFormat(int itag,
    {String host = 'gv.test',
    String mime = 'audio/mp4; codecs="mp4a.40.2"',
    int bitrate = 128000,
    String? cipherS,
    String? n}) {
  final expire =
      DateTime.now().add(const Duration(hours: 6)).millisecondsSinceEpoch ~/
          1000;
  final url =
      'https://$host/videoplayback?itag=$itag&expire=$expire${n == null ? '' : '&n=$n'}';
  return {
    'itag': itag,
    'mimeType': mime,
    'bitrate': bitrate,
    'contentLength': '1000',
    'approxDurationMs': '60000',
    if (cipherS == null)
      'url': url
    else
      'signatureCipher':
          's=${Uri.encodeQueryComponent(cipherS)}&sp=sig&url=${Uri.encodeQueryComponent(url)}',
  };
}
