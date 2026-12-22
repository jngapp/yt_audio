import 'package:http/http.dart';
import 'package:yt_innertube/yt_innertube.dart';

/// Base transport for YouTube Music: a WEB_REMIX [InnertubeClient] on
/// `music.youtube.com`, with the headers/context the mixins mutate.
abstract class YtMusicService {
  YtMusicService({InnertubeClient? client})
      : _client = client ??
            InnertubeClient(
              profile: webRemixProfile(),
              apiKey: webRemixApiKey,
              baseHeaders: _defaultHeaders(),
            );

  final InnertubeClient _client;

  static const ytmDomain = 'music.youtube.com';
  static const httpsYtmDomain = 'https://music.youtube.com';
  static const webRemixApiKey =
      'AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30';
  static const userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:88.0) Gecko/20100101 Firefox/88.0';

  /// WEB_REMIX profile with a date-stamped clientVersion, matching what
  /// youtube_music_browse sent (`1.<yyyymmdd>.01.00`).
  static ClientProfile webRemixProfile() {
    final now = DateTime.now();
    final date = '${now.year}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}';
    return ClientProfile(
      id: 'web_remix',
      clientNameId: 67,
      host: ytmDomain,
      requiresJsPlayer: false,
      client: {
        'clientName': 'WEB_REMIX',
        'clientVersion': '1.$date.01.00',
        'userAgent': userAgent,
      },
    );
  }

  static Map<String, String> _defaultHeaders() => {
        'accept': '*/*',
        'content-type': 'application/json',
        'cookie': 'CONSENT=YES+1',
        'Accept-Language': 'en',
      };

  int? signatureTimestamp;

  /// Default request headers, including the visitor id once fetched.
  Map<String, String> get headers => {
        ..._client.baseHeaders,
        'User-Agent': _client.profile.userAgent,
        'Origin': httpsYtmDomain,
        if (_client.visitorData != null)
          'X-Goog-Visitor-Id': _client.visitorData!,
      };

  Map<String, dynamic> get context => _client.buildContext();

  Future<void> init() => _client.ensureVisitorData();

  Future<void> resetVisitorId() async {
    _client.visitorData = null;
    await _client.ensureVisitorData();
  }

  Future<Response> sendGetRequest(String url,
      [Map<String, String>? headers]) {
    return _client.get(url, headers: headers);
  }

  Future<Map<String, dynamic>> sendRequest(
      String endpoint, Map<String, dynamic> body,
      {Map<String, String>? headers, String additionalParams = ''}) {
    return _client.post(endpoint, body,
        additionalParams: additionalParams, extraHeaders: headers);
  }
}
