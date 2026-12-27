/// Flutter integration for `yt_audio`.
library;

import 'dart:io';

import 'package:yt_audio/yt_audio.dart';

import 'src/file_cache_store.dart';
import 'src/webview_js_runtime.dart';

export 'package:yt_audio/yt_audio.dart';

export 'src/file_cache_store.dart';
export 'src/webview_js_runtime.dart';

/// Creates a [YtAudio] configured for Flutter apps:
/// persistent file cache, loopback proxy, and (on Android/iOS/macOS) the
/// headless WebView JS solver for the hedged backup clients.
YtAudio createYtAudio({
  Uri? remoteConfigUrl,
  Uri? serverFallback,
  String? serverApiKey,
  bool enableJsSolver = true,
  bool useProxy = true,
  int proxyChunkSize = 10 * 1024 * 1024,
  Duration proxyRequestTimeout = const Duration(seconds: 30),
}) {
  final webViewSupported =
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
  return YtAudio(
    jsRuntime: enableJsSolver && webViewSupported ? WebViewJsRuntime() : null,
    store: FileCacheStore(),
    remoteConfigUrl: remoteConfigUrl,
    serverFallback: serverFallback,
    serverApiKey: serverApiKey,
    useProxy: useProxy,
    proxyChunkSize: proxyChunkSize,
    proxyRequestTimeout: proxyRequestTimeout,
  );
}
