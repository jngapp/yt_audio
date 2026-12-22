import 'package:http/http.dart' as http;
import 'package:yt_innertube/yt_innertube.dart';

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
    };
    final client =
        InnertubeClient(httpClient: _http, profile: profile, timeout: timeout);
    final Map<String, dynamic> json;
    try {
      json = await client.post('player', body, visitorData: visitorData);
    } on InnertubeException catch (e) {
      throw YtAudioException(e.message, retryable: e.retryable);
    }
    return PlayerResponse.fromJson(json);
  }
}
