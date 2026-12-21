import 'dart:convert';

import '../store.dart';
import 'format_selector.dart';
import 'resolved_audio.dart';

/// Caches resolved URLs until shortly before their `expire` timestamp.
/// Backed by memory plus an optional persistent [KeyValueStore] so URLs
/// survive app restarts.
class UrlCache {
  final KeyValueStore? store;
  final Duration margin;
  final _memory = <String, ResolvedAudio>{};

  UrlCache({this.store, this.margin = const Duration(minutes: 10)});

  String _key(String videoId, AudioPreference pref) =>
      'url:$videoId:${pref.name}';

  Future<ResolvedAudio?> get(String videoId, AudioPreference pref) async {
    final key = _key(videoId, pref);
    var hit = _memory[key];
    if (hit == null && store != null) {
      final raw = await store!.read(key);
      if (raw != null) {
        try {
          hit = ResolvedAudio.fromJson(json.decode(raw));
        } on Object {
          await store!.delete(key);
        }
      }
    }
    if (hit == null) return null;
    if (!hit.isFresh(margin)) {
      await invalidate(videoId, pref);
      return null;
    }
    return _memory[key] = hit;
  }

  Future<void> put(ResolvedAudio audio, AudioPreference pref) async {
    final key = _key(audio.videoId, pref);
    _memory[key] = audio;
    await store?.write(key, json.encode(audio.toJson()));
  }

  Future<void> invalidate(String videoId, [AudioPreference? pref]) async {
    for (final p in pref == null ? AudioPreference.values : [pref]) {
      final key = _key(videoId, p);
      _memory.remove(key);
      await store?.delete(key);
    }
  }
}
