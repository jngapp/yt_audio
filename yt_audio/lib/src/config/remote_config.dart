import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../store.dart';
import 'yt_audio_config.dart';

/// Loads [YtAudioConfig]: newest of (cached remote, bundled) immediately, then
/// refreshes from [url] in the background at most every [maxAge].
class RemoteConfigLoader {
  static final _log = Logger('yt_audio.RemoteConfig');
  static const _key = 'config';
  static const _fetchedKey = 'config_fetched_at';

  final Uri? url;
  final KeyValueStore _store;
  final http.Client _http;
  final Duration maxAge;

  RemoteConfigLoader(
      {this.url,
      required KeyValueStore store,
      required http.Client httpClient,
      this.maxAge = const Duration(hours: 6)})
      : _store = store,
        _http = httpClient;

  Future<YtAudioConfig> loadCached() async {
    final bundled = YtAudioConfig.bundled;
    final raw = await _store.read(_key);
    if (raw == null) return bundled;
    try {
      final cached = YtAudioConfig.fromJson(json.decode(raw));
      return cached.generatedAt.compareTo(bundled.generatedAt) >= 0
          ? cached
          : bundled;
    } on Object catch (e) {
      _log.warning('Discarding invalid cached config: $e');
      await _store.delete(_key);
      return bundled;
    }
  }

  /// Fetches the remote config. Returns null when not due, not configured, or
  /// invalid (the previous config stays in use).
  Future<YtAudioConfig?> refresh({bool force = false}) async {
    if (url == null) return null;
    if (!force) {
      final last = DateTime.tryParse(await _store.read(_fetchedKey) ?? '');
      if (last != null && DateTime.now().difference(last) < maxAge) return null;
    }
    try {
      final res = await _http.get(url!).timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) {
        throw StateError('HTTP ${res.statusCode}');
      }
      final body = utf8.decode(res.bodyBytes);
      final config = YtAudioConfig.fromJson(json.decode(body));
      await _store.write(_key, body);
      await _store.write(_fetchedKey, DateTime.now().toIso8601String());
      _log.fine('Remote config updated (${config.generatedAt})');
      return config;
    } on Object catch (e) {
      _log.warning('Remote config refresh failed: $e');
      return null;
    }
  }
}
