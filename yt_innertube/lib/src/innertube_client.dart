import 'dart:convert';

import 'package:http/http.dart' as http;

import 'client_profile.dart';
import 'errors.dart';

/// Low-level InnerTube transport: POSTs JSON to `/youtubei/v1/<endpoint>` on
/// [profile]'s host with the headers YouTube expects (client name/version,
/// origin, visitor id) and merges the `context.client` block into the body.
///
/// Callers keep full control of the request body; this class only injects
/// `context` (caller-supplied `context` keys win over the defaults).
class InnertubeClient {
  final http.Client _http;
  final ClientProfile profile;

  /// Optional `key=` query param (WEB_REMIX requires one).
  final String? apiKey;

  /// Extra headers sent on every POST (e.g. cookies, Accept-Language).
  final Map<String, String> baseHeaders;

  final Duration timeout;

  /// Cached visitor data for `X-Goog-Visitor-Id` / `context.client.visitorData`.
  String? visitorData;

  InnertubeClient({
    http.Client? httpClient,
    required this.profile,
    this.apiKey,
    this.baseHeaders = const {},
    this.timeout = const Duration(seconds: 10),
  }) : _http = httpClient ?? http.Client();

  static final _ytcfgRegex = RegExp(r'ytcfg\.set\s*\(\s*({.+?})\s*\)\s*;');

  /// GET `https://<host>` and extract `VISITOR_DATA` from `ytcfg.set(...)`.
  Future<String?> fetchVisitorData() async {
    final res = await _http
        .get(Uri.https(profile.host, '/'), headers: baseHeaders)
        .timeout(timeout);
    final match = _ytcfgRegex.firstMatch(utf8.decode(res.bodyBytes));
    if (match == null) return null;
    final ytcfg = json.decode(match.group(1)!) as Map<String, dynamic>;
    return ytcfg['VISITOR_DATA']?.toString();
  }

  /// Populates [visitorData] once; safe to call repeatedly.
  Future<String?> ensureVisitorData() async =>
      visitorData ??= await fetchVisitorData();

  /// GET an arbitrary absolute URL (e.g. playback tracking pings).
  Future<http.Response> get(String url, {Map<String, String>? headers}) {
    return _http.get(Uri.parse(url), headers: headers);
  }

  Map<String, dynamic> buildContext({String? visitorData}) => {
        'client': {
          ...profile.client,
          'hl': 'en',
          'gl': 'US',
          'timeZone': 'UTC',
          'utcOffsetMinutes': 0,
          if (visitorData != null) 'visitorData': visitorData,
        },
        'user': {},
      };

  /// POSTs [body] to `/youtubei/v1/<endpoint>` and returns the decoded JSON.
  ///
  /// [additionalParams] is appended verbatim to the query string (used for
  /// `&ctoken=...&continuation=...` pagination).
  Future<Map<String, dynamic>> post(
    String endpoint,
    Map<String, dynamic> body, {
    String additionalParams = '',
    String? visitorData,
    Map<String, String>? extraHeaders,
  }) async {
    final merged = Map<String, dynamic>.of(body);
    final callerContext =
        merged.remove('context') as Map<String, dynamic>? ?? {};
    final context = buildContext(
        visitorData: visitorData ?? this.visitorData);
    (context['client'] as Map<String, dynamic>)
        .addAll(callerContext['client'] as Map<String, dynamic>? ?? {});
    context.addAll(
        Map.fromEntries(callerContext.entries.where((e) => e.key != 'client')));
    merged['context'] = context;
    merged.addAll(profile.extraBody);

    final uri = Uri.parse(Uri.https(profile.host, '/youtubei/v1/$endpoint', {
      'prettyPrint': 'false',
      if (apiKey != null) 'key': apiKey!,
    }).toString() + additionalParams);

    final res = await _http
        .post(uri,
            headers: {
              'Content-Type': 'application/json',
              'User-Agent': profile.userAgent,
              'X-Youtube-Client-Name': '${profile.clientNameId}',
              'X-Youtube-Client-Version': profile.clientVersion,
              'Origin': 'https://${profile.host}',
              if (context['client']['visitorData'] != null)
                'X-Goog-Visitor-Id': context['client']['visitorData'] as String,
              ...baseHeaders,
              ...?extraHeaders,
            },
            body: json.encode(merged))
        .timeout(timeout);
    if (res.statusCode != 200) {
      throw InnertubeException(
          '${profile.id}: $endpoint request failed (HTTP ${res.statusCode})',
          statusCode: res.statusCode,
          retryable: res.statusCode >= 500 || res.statusCode == 429);
    }
    return json.decode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
  }

  void close() => _http.close();
}
