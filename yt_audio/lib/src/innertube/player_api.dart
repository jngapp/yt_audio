import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/client_profile.dart';
import '../errors.dart';
import 'player_response.dart';

/// Calls `POST /youtubei/v1/player` directly (no watch page round-trip).
class PlayerApi {
  final http.Client _http;
  final Duration timeout;

  PlayerApi(this._http, {this.timeout = const Duration(seconds: 8)});

  Future<PlayerResponse> fetch(
    String videoId,
    ClientProfile profile, {
    int? signatureTimestamp,
    String? visitorData,
    String? poToken,
  }) async {
    final body = {
      'context': {
        'client': {
          ...profile.client,
          'hl': 'en',
          'gl': 'US',
          'timeZone': 'UTC',
          'utcOffsetMinutes': 0,
          if (visitorData != null) 'visitorData': visitorData,
        },
      },
      'videoId': videoId,
      'playbackContext': {
        'contentPlaybackContext': {
          'html5Preference': 'HTML5_PREF_WANTS',
          if (signatureTimestamp != null)
            'signatureTimestamp': signatureTimestamp,
        },
      },
      'contentCheckOk': true,
      'racyCheckOk': true,
      if (poToken != null) 'serviceIntegrityDimensions': {'poToken': poToken},
      ...profile.extraBody,
    };
    final uri = Uri.https(
        profile.host, '/youtubei/v1/player', {'prettyPrint': 'false'});
    final res = await _http
        .post(uri,
            headers: {
              'Content-Type': 'application/json',
              'User-Agent': profile.userAgent,
              'X-Youtube-Client-Name': '${profile.clientNameId}',
              'X-Youtube-Client-Version': profile.clientVersion,
              'Origin': 'https://${profile.host}',
              if (visitorData != null) 'X-Goog-Visitor-Id': visitorData,
            },
            body: json.encode(body))
        .timeout(timeout);
    if (res.statusCode != 200) {
      throw YtAudioException(
          '${profile.id}: player request failed (HTTP ${res.statusCode})',
          retryable: res.statusCode >= 500 || res.statusCode == 429);
    }
    return PlayerResponse.fromJson(
        json.decode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>);
  }
}
