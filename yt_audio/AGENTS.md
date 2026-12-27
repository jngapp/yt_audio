# Verification

- `dart analyze` and `dart test` (offline unit tests: parsing, selection, resolver race/hedging, proxy, cache, config).
- `dart test -P live` runs live YouTube tests (fast path, JS solver via node/deno, proxy). Needs network plus `node` or `deno` on PATH. A "Sign in to confirm you're not a bot" result means IP reputation, not a code failure; those cases are skipped.
- Server: `cd server/yt_audio_server && pip install -r requirements.txt pytest && pytest -q`. Add `YTA_LIVE=1` for the live yt-dlp smoke test.
- Flutter integration (`../yt_audio_flutter/example`): `flutter test integration_test -d <android-device>` checks the WebView solver, real playback through the proxy, and the cache.
- Local `pubspec_overrides.yaml` files in the Flutter wrapper and example select the sibling `yt_audio` package; otherwise the wrapper resolves its core dependency from Git.
- Flutter static/compile checks: `flutter analyze --no-pub` in `../yt_audio_flutter`, then `flutter build bundle --debug --no-pub` in its `example` directory.
- Long-audio device regression: from the example, run `flutter test integration_test -d <device> --dart-define=YTA_LONG_VIDEO_ID=XM-RfCrjB-Q`. iOS requires macOS/Xcode. The optional `YTA_IOS_WAIT_TO_MINIMIZE_STALLING=false` define enables comparison against the default iOS waiting policy.
- On iOS/macOS (`preferHls`), `resolve` returns a `/p/....m3u8` proxy URL: AVPlayer cannot progressively index DASH fragmented MP4, so the proxy builds an HLS playlist from the stream's `sidx` box (`EXT-X-MAP` init + `EXT-X-BYTERANGE` segments pointing back at `/a/...`). Streams without `sidx` redirect to the plain `/a/` endpoint.

# Maintenance

- Never hand-edit `lib/src/config/defaults.g.dart` or `config/yt_audio_config.json`; run `dart run tool/sync_clients.dart`.
- Client facts come from yt-dlp `yt_dlp/extractor/youtube/_base.py` (INNERTUBE_CLIENTS) and `_video.py` (`_DEFAULT_*CLIENTS`, player JS variants). The ejs version comes from `jsc/_builtin/vendor/_info.py`.
- ejs solver bootstrap must define a global `require` that maps to `lib` and call `jsc.default(input)` (same as yt-dlp `ejs.py`).
- JS clients (tv*) may include pre-roll ads: googlevideo returns 403 until the ad duration (or skip offset) has elapsed. `PlayerResponse.adWaitSeconds` mirrors yt-dlp `_get_available_at_timestamp`.
- In the WebView, the solver runs in a Web Worker. Running YouTube's player JS on the page itself can wipe page globals.
- Never return a `Future` from a `whenComplete` callback that is the same future (deadlock).
