/// A JavaScript engine able to evaluate scripts in a persistent global scope.
///
/// Implementations: [ProcessJsRuntime] (node/deno, desktop & tests) and
/// `WebViewJsRuntime` in `yt_audio_flutter` (V8 on Android, JSC on iOS).
abstract class JsRuntime {
  /// Starts the engine and evaluates [bootstrap] in the global scope.
  /// Implementations must re-run [bootstrap] if the engine restarts.
  Future<void> init(String bootstrap);

  /// Evaluates [code] in the global scope. The completion value must be a
  /// string, which is returned as-is.
  Future<String> eval(String code);

  Future<void> dispose();
}
