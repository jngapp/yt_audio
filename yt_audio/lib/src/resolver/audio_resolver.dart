import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../config/client_profile.dart';
import '../config/yt_audio_config.dart';
import '../errors.dart';
import '../innertube/player_api.dart';
import '../innertube/player_response.dart';
import '../js/ejs_solver.dart';
import 'format_selector.dart';
import 'resolved_audio.dart';

/// Resolves a playable audio URL on-device by racing InnerTube clients.
///
/// JS-less clients start immediately. Clients that need the player JS start
/// after [hedgeDelay] (or as soon as every JS-less client failed), so the
/// solver only spends CPU when the fast path is slow or broken.
class AudioResolver {
  static final _log = Logger('yt_audio.AudioResolver');

  final http.Client _http;
  final PlayerApi _api;
  final FormatSelector selector;
  final YtAudioConfig Function() _config;
  final EjsSolver? solver;
  final Duration hedgeDelay;
  final Duration validateTimeout;
  final Duration solverWaitTimeout;

  /// Clients whose stream is gated behind a longer pre-roll ad are skipped.
  final Duration maxAdWait;

  AudioResolver({
    required http.Client httpClient,
    required YtAudioConfig Function() config,
    required this.selector,
    this.solver,
    this.hedgeDelay = const Duration(milliseconds: 700),
    this.validateTimeout = const Duration(seconds: 5),
    this.solverWaitTimeout = const Duration(seconds: 10),
    this.maxAdWait = const Duration(seconds: 30),
    PlayerApi? api,
  })  : _http = httpClient,
        _config = config,
        _api = api ?? PlayerApi(httpClient);

  bool _usable(ClientProfile p, bool jsReady) =>
      !p.requiresPoToken && (!p.requiresJsPlayer || jsReady);

  Future<ResolvedAudio> resolve(String videoId, AudioPreference pref) async {
    final cfg = _config();
    final errors = <String, Object>{};
    final tried = <String>{};

    Future<ResolvedAudio?> phase(Iterable<String> ids, bool jsReady) async {
      final profiles = cfg
          .profiles(ids)
          .where((p) => _usable(p, jsReady) && !tried.contains(p.id))
          .toList();
      if (profiles.isEmpty) return null;
      tried.addAll(profiles.map((p) => p.id));
      try {
        return await _race(videoId, pref, profiles, errors);
      } on _AllFailed {
        return null;
      }
    }

    final jsReady = solver?.isReady ?? false;
    var result =
        await phase(jsReady ? cfg.defaultClients : cfg.jslessClients, jsReady);
    if (result != null) return result;

    // Second phase: fallback clients (e.g. "made for kids" videos) and, if the
    // solver was still warming up, the JS clients.
    var solverReady = jsReady;
    if (!solverReady && solver != null) {
      try {
        await solver!.warmUp().timeout(solverWaitTimeout);
        solverReady = true;
      } catch (e) {
        errors['solver'] = e;
      }
    }
    result = await phase(
        [...cfg.defaultClients, ...cfg.fallbackClients], solverReady);
    if (result != null) return result;

    if (_allUnplayable(errors)) {
      throw errors.values.whereType<VideoUnplayableException>().first;
    }
    throw ResolveFailedException(videoId, errors);
  }

  bool _allUnplayable(Map<String, Object> errors) {
    final relevant = errors.entries.where((e) => e.key != 'solver');
    return relevant.isNotEmpty &&
        relevant.every((e) => e.value is VideoUnplayableException);
  }

  Future<ResolvedAudio> _race(String videoId, AudioPreference pref,
      List<ClientProfile> profiles, Map<String, Object> errors) {
    final completer = Completer<ResolvedAudio>();
    final fast = profiles.where((p) => !p.requiresJsPlayer).toList();
    final hedged = profiles.where((p) => p.requiresJsPlayer).toList();
    var failures = 0;
    var fastFailures = 0;
    var hedgedStarted = false;
    Timer? timer;
    late final void Function() startHedged;

    void start(ClientProfile p) {
      final sw = Stopwatch()..start();
      _tryClient(videoId, p, pref).then((audio) {
        _log.fine('${p.id} resolved $videoId in ${sw.elapsedMilliseconds} ms');
        if (!completer.isCompleted) {
          timer?.cancel();
          completer.complete(audio);
        }
      }, onError: (Object e) {
        _log.fine('${p.id} failed for $videoId: $e');
        errors[p.id] = e;
        failures++;
        if (!p.requiresJsPlayer) fastFailures++;
        if (completer.isCompleted) return;
        if (failures == profiles.length) {
          timer?.cancel();
          completer.completeError(_AllFailed());
        } else if (fastFailures == fast.length) {
          startHedged();
        }
      });
    }

    startHedged = () {
      if (hedgedStarted) return;
      hedgedStarted = true;
      timer?.cancel();
      hedged.forEach(start);
    };

    fast.forEach(start);
    if (fast.isEmpty) {
      startHedged();
    } else if (hedged.isNotEmpty) {
      timer = Timer(hedgeDelay, startHedged);
    }
    return completer.future;
  }

  Future<ResolvedAudio> _tryClient(
      String videoId, ClientProfile profile, AudioPreference pref) async {
    final requestedAt = DateTime.now();
    PlayerInfo? player;
    if (profile.requiresJsPlayer) player = await solver!.player(profile);

    final pr = await _api.fetch(videoId, profile,
        signatureTimestamp: player?.signatureTimestamp);
    if (!pr.isPlayable) {
      throw VideoUnplayableException(
          videoId, pr.status, pr.reason ?? 'Status ${pr.status}');
    }
    if (pr.isLive && pr.hlsManifestUrl != null) {
      return ResolvedAudio(
        videoId: videoId,
        url: Uri.parse(pr.hlsManifestUrl!),
        headers: {'User-Agent': profile.userAgent},
        mimeType: 'application/x-mpegURL',
        itag: 0,
        bitrate: 0,
        expiresAt: _expiry(Uri.parse(pr.hlsManifestUrl!), pr),
        client: profile.id,
      );
    }

    final ranked = selector.rank(pr.audioFormats, pref).take(3).toList();
    if (ranked.isEmpty) {
      throw YtAudioException('${profile.id}: no supported audio formats');
    }

    var solved = const <String, String>{};
    if (player != null) {
      final n = <String>[];
      final sig = <String>[];
      for (final f in ranked) {
        final nParam = Uri.parse(f.baseUrl!).queryParameters['n'];
        if (nParam != null) n.add(nParam);
        final s = f.signatureCipher?['s'];
        if (s != null) sig.add(s);
      }
      solved = await solver!.solve(player, n: n, sig: sig);
    }

    if (pr.adWaitSeconds > maxAdWait.inSeconds) {
      throw YtAudioException(
          '${profile.id}: pre-roll ad of ${pr.adWaitSeconds}s exceeds limit');
    }
    if (pr.adWaitSeconds > 0) {
      final availableAt =
          requestedAt.add(Duration(seconds: pr.adWaitSeconds + 1));
      final wait = availableAt.difference(DateTime.now());
      _log.fine(
          '${profile.id}: waiting ${wait.inMilliseconds} ms for pre-roll ad');
      if (!wait.isNegative) await Future<void>.delayed(wait);
    }

    for (final f in ranked) {
      final url = _buildUrl(f, solved, needsJs: player != null);
      if (url == null) continue;
      if (await _validate(url, profile.userAgent)) {
        return ResolvedAudio(
          videoId: videoId,
          url: url,
          headers: {'User-Agent': profile.userAgent},
          mimeType: f.mimeType,
          itag: f.itag,
          bitrate: f.bitrate,
          contentLength: f.contentLength,
          duration: f.approxDurationMs == null
              ? null
              : Duration(milliseconds: f.approxDurationMs!),
          expiresAt: _expiry(url, pr),
          client: profile.id,
        );
      }
    }
    throw YtAudioException('${profile.id}: googlevideo rejected all formats');
  }

  Uri? _buildUrl(AudioFormat f, Map<String, String> solved,
      {required bool needsJs}) {
    final base = Uri.parse(f.baseUrl!);
    if (!needsJs) return f.url == null ? null : base;
    final params = Map<String, String>.of(base.queryParameters);
    final cipher = f.signatureCipher;
    if (cipher != null) {
      final solution = solved[cipher['s']];
      if (solution == null) return null;
      params[cipher['sp'] ?? 'signature'] = solution;
    }
    final n = params['n'];
    if (n != null) {
      final solution = solved[n];
      if (solution == null) return null;
      params['n'] = solution;
    }
    return base.replace(queryParameters: params);
  }

  DateTime _expiry(Uri url, PlayerResponse pr) {
    final expire = int.tryParse(url.queryParameters['expire'] ?? '');
    if (expire != null) {
      return DateTime.fromMillisecondsSinceEpoch(expire * 1000);
    }
    return DateTime.now()
        .add(Duration(seconds: pr.expiresInSeconds ?? 5 * 3600));
  }

  /// A 2-byte range request: cheaper and more reliable than HEAD.
  Future<bool> _validate(Uri url, String userAgent) async {
    final abort = Completer<void>();
    void cancel() {
      if (!abort.isCompleted) abort.complete();
    }

    final deadline = Timer(validateTimeout, cancel);
    final sw = Stopwatch()..start();
    StreamIterator<List<int>>? body;
    var abandoned = false;
    try {
      final req = http.AbortableRequest('GET', url, abortTrigger: abort.future)
        ..headers['Range'] = 'bytes=0-1'
        ..headers['User-Agent'] = userAgent;
      final pending = _http.send(req);
      unawaited(pending.then<void>((res) async {
        if (abandoned) await res.stream.listen(null).cancel();
      }, onError: (Object _) {}));
      final res = await pending.timeout(validateTimeout, onTimeout: () {
        abandoned = true;
        throw TimeoutException('Validation response timed out');
      });
      body = StreamIterator(res.stream);
      if (res.statusCode != 200 && res.statusCode != 206) {
        _log.fine('Validation of itag ${url.queryParameters['itag']} '
            'returned ${res.statusCode}');
        return false;
      }
      var received = 0;
      while (await body.moveNext().timeout(validateTimeout - sw.elapsed)) {
        received += body.current.length;
        if (received >= 2) return true;
      }
      return false;
    } on TimeoutException {
      return false;
    } on http.ClientException {
      return false;
    } finally {
      deadline.cancel();
      cancel();
      await body?.cancel();
    }
  }
}

class _AllFailed implements Exception {}
