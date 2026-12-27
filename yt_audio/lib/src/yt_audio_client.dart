import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import 'config/remote_config.dart';
import 'config/yt_audio_config.dart';
import 'errors.dart';
import 'fallback/server_resolver.dart';
import 'js/ejs_solver.dart';
import 'js/js_runtime.dart';
import 'proxy/local_audio_proxy.dart';
import 'resolver/audio_resolver.dart';
import 'resolver/format_selector.dart';
import 'resolver/resolved_audio.dart';
import 'resolver/url_cache.dart';
import 'store.dart';
import 'video_id.dart';

/// Resolves YouTube audio for playback as fast as possible.
///
/// ```dart
/// final yt = YtAudio(jsRuntime: ..., store: ..., serverFallback: ...);
/// await yt.warmUp();
/// final uri = await yt.resolveUri('https://youtu.be/dQw4w9WgXcQ');
/// ```
class YtAudio {
  static final _log = Logger('yt_audio');

  final KeyValueStore store;
  final AudioPlatform platform;
  final bool useProxy;
  final http.Client _http;
  final bool _ownsHttp;
  final RemoteConfigLoader _configLoader;
  final EjsSolver? _solver;
  final ServerResolver? _server;
  final UrlCache _cache;
  late final AudioResolver _resolver;
  late final LocalAudioProxy _proxy;
  YtAudioConfig _config = YtAudioConfig.bundled;
  Future<void>? _warm;
  final _inflight = <String, Future<ResolvedAudio>>{};

  /// - [jsRuntime]: enables clients that need the player JS (n/sig). Without
  ///   it only JS-less clients are used.
  /// - [store]: persistent cache (config, solver scripts, preprocessed
  ///   player, URLs). Defaults to memory only.
  /// - [remoteConfigUrl]: JSON produced by `tool/sync_clients.dart`, e.g. the
  ///   fallback server's `/v1/config`.
  /// - [serverFallback]: base URL of `yt_audio_server`, used only when every
  ///   on-device path fails.
  /// - [useProxy]: return a 127.0.0.1 proxy URL (header injection, chunking,
  ///   transparent re-resolve). Recommended on mobile.
  factory YtAudio({
    JsRuntime? jsRuntime,
    KeyValueStore? store,
    Uri? remoteConfigUrl,
    Uri? serverFallback,
    String? serverApiKey,
    bool useProxy = true,
    AudioPlatform? platform,
    http.Client? httpClient,
    Duration hedgeDelay = const Duration(milliseconds: 700),
    bool persistUrls = true,
    int proxyChunkSize = 10 * 1024 * 1024,
    Duration proxyRequestTimeout = const Duration(seconds: 30),
  }) {
    if (proxyChunkSize <= 0) {
      throw ArgumentError.value(proxyChunkSize, 'proxyChunkSize');
    }
    if (proxyRequestTimeout <= Duration.zero) {
      throw ArgumentError.value(proxyRequestTimeout, 'proxyRequestTimeout');
    }
    final kv = store ?? MemoryStore();
    final client = httpClient ?? http.Client();
    return YtAudio._(
      store: kv,
      platform: platform ?? AudioPlatform.current,
      useProxy: useProxy,
      httpClient: client,
      ownsHttp: httpClient == null,
      configLoader: RemoteConfigLoader(
          url: remoteConfigUrl, store: kv, httpClient: client),
      solver: jsRuntime == null
          ? null
          : EjsSolver(
              runtime: jsRuntime,
              httpClient: client,
              store: kv,
              modules: YtAudioConfig.bundled.ejs),
      server: serverFallback == null
          ? null
          : ServerResolver(serverFallback,
              apiKey: serverApiKey, httpClient: client),
      cache: UrlCache(store: persistUrls ? kv : null),
      hedgeDelay: hedgeDelay,
      proxyChunkSize: proxyChunkSize,
      proxyRequestTimeout: proxyRequestTimeout,
    );
  }

  YtAudio._({
    required this.store,
    required this.platform,
    required this.useProxy,
    required http.Client httpClient,
    required bool ownsHttp,
    required RemoteConfigLoader configLoader,
    required EjsSolver? solver,
    required ServerResolver? server,
    required UrlCache cache,
    required Duration hedgeDelay,
    required int proxyChunkSize,
    required Duration proxyRequestTimeout,
  })  : _http = httpClient,
        _ownsHttp = ownsHttp,
        _configLoader = configLoader,
        _solver = solver,
        _server = server,
        _cache = cache {
    _resolver = AudioResolver(
      httpClient: _http,
      config: () => _config,
      selector: FormatSelector(platform),
      solver: _solver,
      hedgeDelay: hedgeDelay,
    );
    _proxy = LocalAudioProxy(_lookup,
        httpClient: _http,
        chunkSize: proxyChunkSize,
        requestTimeout: proxyRequestTimeout,
        // AVPlayer cannot progressively index DASH fragmented MP4; it gets
        // an HLS playlist built from the stream's sidx box instead.
        preferHls: platform == AudioPlatform.ios);
  }

  /// The config currently in use.
  YtAudioConfig get config => _config;

  /// Whether the JS challenge solver is booted.
  bool get solverReady => _solver?.isReady ?? false;

  /// Loads the config and starts the proxy. The JS solver and the remote
  /// config refresh continue in the background. Safe to call repeatedly;
  /// [resolve] calls it implicitly.
  Future<void> warmUp() async {
    try {
      await (_warm ??= _warmUp());
    } catch (_) {
      _warm = null;
      rethrow;
    }
  }

  /// Verifies the local proxy is still accepting connections and restarts it
  /// if the OS reclaimed the socket while the app was suspended. Cheap;
  /// intended for app-resume hooks. [resolve] calls it implicitly.
  Future<void> ensureReady() async {
    await warmUp();
    if (useProxy) await _proxy.ensureRunning();
  }

  Future<void> _warmUp() async {
    _config = await _configLoader.loadCached();
    _solver?.modules = _config.ejs;
    if (useProxy) await _proxy.start();
    unawaited(_configLoader.refresh().then((fresh) {
      if (fresh != null) _config = fresh;
    }));
    final solver = _solver;
    if (solver != null) {
      unawaited(solver
          .warmUp()
          .catchError((Object e) => _log.warning('JS solver unavailable: $e')));
    }
  }

  /// Resolves [urlOrId] to a playable stream.
  Future<ResolvedAudio> resolve(String urlOrId,
      {AudioPreference preference = AudioPreference.balanced,
      bool forceRefresh = false}) async {
    await ensureReady();
    final audio = await _lookup(parseVideoId(urlOrId), preference,
        forceRefresh: forceRefresh);
    final proxied = useProxy && audio.mimeType != 'application/x-mpegURL';
    return proxied
        ? audio.withPlaybackUri(_proxy.uriFor(audio, preference))
        : audio;
  }

  /// Shortcut for `(await resolve(...)).playbackUri`.
  Future<Uri> resolveUri(String urlOrId,
          {AudioPreference preference = AudioPreference.balanced}) async =>
      (await resolve(urlOrId, preference: preference)).playbackUri;

  /// Resolves the given videos in the background so they start instantly.
  void prefetch(Iterable<String> urlsOrIds,
      {AudioPreference preference = AudioPreference.balanced}) {
    for (final input in urlsOrIds) {
      unawaited(resolve(input, preference: preference).then<void>((_) {},
          onError: (Object e) => _log.fine('Prefetch of $input failed: $e')));
    }
  }

  /// Drops cached URLs for [urlOrId].
  Future<void> invalidate(String urlOrId) =>
      _cache.invalidate(parseVideoId(urlOrId));

  Future<ResolvedAudio> _lookup(String videoId, AudioPreference pref,
      {bool forceRefresh = false}) {
    final key = '$videoId:${pref.name}:$forceRefresh';
    return _inflight[key] ??=
        _resolveUpstream(videoId, pref, forceRefresh: forceRefresh)
            .whenComplete(() {
      _inflight.remove(key);
    });
  }

  Future<ResolvedAudio> _resolveUpstream(String videoId, AudioPreference pref,
      {required bool forceRefresh}) async {
    if (forceRefresh) {
      await _cache.invalidate(videoId, pref);
    } else {
      final cached = await _cache.get(videoId, pref);
      if (cached != null) return cached;
    }

    final sw = Stopwatch()..start();
    ResolvedAudio audio;
    try {
      audio = await _resolver.resolve(videoId, pref);
    } on VideoUnplayableException {
      rethrow;
    } on Object catch (e) {
      final server = _server;
      if (server == null) rethrow;
      _log.info('On-device resolution failed for $videoId, using server: $e');
      audio = await server.resolve(videoId, pref, platform);
    }
    _log.fine('Resolved $audio in ${sw.elapsedMilliseconds} ms');
    await _cache.put(audio, pref);
    return audio;
  }

  Future<void> dispose() async {
    await _proxy.stop();
    _warm = null;
    await _solver?.runtime.dispose();
    if (_ownsHttp) _http.close();
  }
}
