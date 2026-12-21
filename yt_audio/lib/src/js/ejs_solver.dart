import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../config/client_profile.dart';
import '../config/yt_audio_config.dart';
import '../errors.dart';
import '../store.dart';
import 'js_runtime.dart';

/// A YouTube player JS build used to solve challenges for a client.
class PlayerInfo {
  final String id;
  final String path;
  final int signatureTimestamp;

  const PlayerInfo(this.id, this.path, this.signatureTimestamp);

  String get key => '$id/$path';

  Uri get url => Uri.https('www.youtube.com', '/s/player/$id/$path');
}

/// Solves `n` and `sig` challenges with the yt-dlp/ejs solver running in a
/// [JsRuntime]. The preprocessed player is persisted so that, after the first
/// solve of a player version, later solves skip parsing the ~3 MB player.
class EjsSolver {
  static final _log = Logger('yt_audio.EjsSolver');
  static const defaultPlayerPath = 'tv-player-ias.vflset/tv-player-ias.js';

  final JsRuntime runtime;
  final http.Client _http;
  final KeyValueStore _store;
  EjsModules modules;
  final Duration playerIdTtl;

  Future<void>? _ready;
  bool _isReady = false;
  (String, DateTime)? _playerId;
  Future<String>? _playerIdFetch;
  final _sts = <String, int>{};
  final _sources = <String, String>{};
  final _loaded = <String>{};

  EjsSolver({
    required this.runtime,
    required http.Client httpClient,
    required KeyValueStore store,
    required this.modules,
    this.playerIdTtl = const Duration(hours: 1),
  })  : _http = httpClient,
        _store = store;

  bool get isReady => _isReady;

  /// Downloads (or loads cached) solver scripts and boots the runtime.
  Future<void> warmUp() => _ready ??= _init().catchError((Object e) {
        _ready = null;
        throw e;
      });

  Future<void> _init() async {
    final sw = Stopwatch()..start();
    final scripts = await Future.wait(
        [_pinnedScript(modules.lib), _pinnedScript(modules.core)]);
    await runtime.init(_bootstrap(scripts[0], scripts[1]));
    _isReady = true;
    _log.fine('Solver ready in ${sw.elapsedMilliseconds} ms');
  }

  Future<String> _pinnedScript(PinnedScript script) async {
    final key = 'ejs:${script.sha256}';
    final cached = await _store.read(key);
    if (cached != null) return cached;
    final res = await _http.get(Uri.parse(script.url));
    if (res.statusCode != 200) {
      throw YtAudioException(
          'Download ${script.url} failed (${res.statusCode})');
    }
    if (sha256.convert(res.bodyBytes).toString() != script.sha256) {
      throw YtAudioException('Hash mismatch for ${script.url}',
          retryable: false);
    }
    final body = utf8.decode(res.bodyBytes);
    await _store.write(key, body);
    return body;
  }

  /// Current player id, cached for [playerIdTtl].
  Future<String> _currentPlayerId() async {
    final cached = _playerId;
    if (cached != null && DateTime.now().difference(cached.$2) < playerIdTtl) {
      return cached.$1;
    }
    final stored = await _store.read('player_id');
    if (stored != null) {
      final data = json.decode(stored) as Map<String, dynamic>;
      final at = DateTime.parse(data['at'] as String);
      if (DateTime.now().difference(at) < playerIdTtl) {
        _playerId = (data['id'] as String, at);
        return data['id'] as String;
      }
    }
    return _playerIdFetch ??= _fetchPlayerId().whenComplete(() {
      _playerIdFetch = null;
    });
  }

  Future<String> _fetchPlayerId() async {
    final res = await _http
        .get(Uri.https('www.youtube.com', '/iframe_api'))
        .timeout(const Duration(seconds: 5));
    final id = RegExp(r'player\\?/([0-9a-fA-F]{8})\\?/')
        .firstMatch(res.body)
        ?.group(1);
    if (id == null) throw const YtAudioException('Player id not found');
    final now = DateTime.now();
    _playerId = (id, now);
    await _store.write(
        'player_id', json.encode({'id': id, 'at': now.toIso8601String()}));
    return id;
  }

  /// Resolves the player build (and its signature timestamp) for [profile].
  Future<PlayerInfo> player(ClientProfile profile) async {
    final id = await _currentPlayerId();
    final path = profile.playerJsPath ?? defaultPlayerPath;
    final key = '$id/$path';
    var sts = _sts[key] ?? int.tryParse(await _store.read('sts:$key') ?? '');
    if (sts == null) {
      final source = await _playerSource(PlayerInfo(id, path, 0));
      final match = RegExp(r'(?:signatureTimestamp|sts)\s*:\s*([0-9]{5,8})')
          .firstMatch(source);
      if (match == null) {
        throw YtAudioException('signatureTimestamp not found in $key');
      }
      sts = int.parse(match.group(1)!);
      await _store.write('sts:$key', '$sts');
    }
    _sts[key] = sts;
    return PlayerInfo(id, path, sts);
  }

  Future<String> _playerSource(PlayerInfo player) async {
    final cached = _sources[player.key];
    if (cached != null) return cached;
    final res =
        await _http.get(player.url).timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw YtAudioException('Player download failed (${res.statusCode})');
    }
    return _sources[player.key] = utf8.decode(res.bodyBytes);
  }

  /// Solves the given challenges. Returns a map challenge -> solution; a
  /// challenge missing from the result could not be solved.
  Future<Map<String, String>> solve(PlayerInfo player,
      {Iterable<String> n = const [], Iterable<String> sig = const []}) async {
    final requests = [
      if (n.isNotEmpty) {'type': 'n', 'challenges': n.toSet().toList()},
      if (sig.isNotEmpty) {'type': 'sig', 'challenges': sig.toSet().toList()},
    ];
    if (requests.isEmpty) return const {};
    await warmUp();
    try {
      return await _solve(player, requests, allowPreprocessed: true);
    } catch (e) {
      _loaded.remove(player.key);
      rethrow;
    }
  }

  Future<Map<String, String>> _solve(
      PlayerInfo player, List<Map<String, Object>> requests,
      {required bool allowPreprocessed}) async {
    final key = player.key;
    var usedStoredPreprocessed = false;
    if (!_loaded.contains(key)) {
      final pre = allowPreprocessed ? await _store.read('pre:$key') : null;
      usedStoredPreprocessed = pre != null;
      final src = pre ?? await _playerSource(player);
      await runtime.eval(
          '__yta.load(${json.encode(key)}, ${json.encode(src)}, ${pre != null})');
      _loaded.add(key);
    }

    final sw = Stopwatch()..start();
    final raw = await runtime
        .eval('__yta.solve(${json.encode(key)}, ${json.encode(requests)})');
    final result = json.decode(raw) as Map<String, dynamic>;
    _log.fine('Solved ${requests.length} request(s) for $key in '
        '${sw.elapsedMilliseconds} ms');

    if (result['type'] != 'result') {
      _loaded.remove(key);
      if (result['error'] == 'no-player') {
        return _solve(player, requests, allowPreprocessed: allowPreprocessed);
      }
      if (usedStoredPreprocessed) {
        await _store.delete('pre:$key');
        return _solve(player, requests, allowPreprocessed: false);
      }
      throw YtAudioException('Challenge solver failed: ${result['error']}');
    }
    if (result['preprocessed'] == true) unawaited(_persistPreprocessed(key));

    final solved = <String, String>{};
    for (final response in (result['responses'] as List).cast<Map>()) {
      if (response['type'] != 'result') {
        _log.warning('Challenge error: ${response['error']}');
        continue;
      }
      (response['data'] as Map).forEach((k, v) {
        if (v is String) solved[k as String] = v;
      });
    }
    return solved;
  }

  Future<void> _persistPreprocessed(String key) async {
    try {
      final pre =
          await runtime.eval('__yta.getPreprocessed(${json.encode(key)})');
      if (pre.isEmpty) return;
      await _store.write('pre:$key', pre);
      _sources.remove(key);
    } catch (e) {
      _log.warning('Could not persist preprocessed player: $e');
    }
  }

  static String _bootstrap(String lib, String core) => '''
$lib
;function require(name) {
  const r = (lib?.lib ?? lib)[name];
  if (!r) throw "Missing library: " + name;
  return r;
}
if (typeof structuredClone !== "function") {
  globalThis.structuredClone = function (x) { return JSON.parse(JSON.stringify(x)); };
}
$core
;globalThis.__yta = (() => {
  const solver = jsc.default;
  const players = {};
  return {
    load(key, src, pre) {
      for (const k of Object.keys(players)) if (k !== key) delete players[k];
      players[key] = { src, pre };
      return "ok";
    },
    solve(key, requests) {
      const p = players[key];
      if (!p) return JSON.stringify({ type: "error", error: "no-player" });
      const input = p.pre
        ? { type: "preprocessed", preprocessed_player: p.src, requests }
        : { type: "player", player: p.src, requests, output_preprocessed: true };
      let r;
      try { r = solver(input); }
      catch (e) { return JSON.stringify({ type: "error", error: String((e && e.stack) || e) }); }
      const out = { type: r.type, error: r.error, responses: r.responses };
      if (r.preprocessed_player) {
        players[key] = { src: r.preprocessed_player, pre: true };
        out.preprocessed = true;
      }
      return JSON.stringify(out);
    },
    getPreprocessed(key) {
      const p = players[key];
      return p && p.pre ? p.src : "";
    },
  };
})();
"ready";
''';
}
