# yt_audio

Resolves a YouTube video to a playable audio stream as fast as possible.
Built from the same approach that keeps yt-dlp, youtubei.js and NewPipe working.

| Layer | What it does |
| --- | --- |
| Fast path | Single InnerTube `/player` POST with JS-less clients (currently `visionos`, from yt-dlp's defaults). No watch page, no manifest fetches, one 2-byte validation request. About 300–500 ms. |
| JS path (hedged) | `tv_samsung` plus the yt-dlp/ejs n/sig solver running in a `JsRuntime` (WebView V8/JSC on mobile, node/deno on desktop). Starts after 700 ms, or immediately if the fast path fails. The preprocessed player is cached on disk. |
| Fallback clients | `ios_producer` etc. ("made for kids", bot checks). |
| Local proxy | Serves `http://127.0.0.1:<port>/a/<id>/<pref>.m4a`. Injects the client headers, streams in 10 MB ranges, and re-resolves transparently on 403 or expiry (URLs are IP-bound). |
| Server fallback | Self-hosted `server/yt_audio_server` (yt-dlp, auto-updated, PO-token provider). Streams the bytes itself. |
| Remote config | Client definitions and ejs hashes come from `config/yt_audio_config.json`, regenerated from yt-dlp by `tool/sync_clients.dart` (CI every 6 h). Publishing new JSON fixes installed apps without a release. |

Resolved URLs are cached until shortly before `expire`. `prefetch()` resolves upcoming tracks ahead of time.

## Usage (Flutter)

Use `yt_audio_flutter`, which provides the WebView JS runtime and the file cache:

```dart
final yt = createYtAudio(
  serverFallback: Uri.parse('https://your-host'),          // optional
  serverApiKey: '...',                                      // optional
  remoteConfigUrl: Uri.parse('https://your-host/v1/config'), // optional
);
unawaited(yt.warmUp());                  // at app start
final uri = await yt.resolveUri(urlOrId); // hand to just_audio
yt.prefetch(nextIds);
```

Android needs `android:usesCleartextTraffic="true"` (or a network security config
allowing 127.0.0.1). iOS needs `NSAppTransportSecurity/NSAllowsLocalNetworking`.
Both are required for the loopback proxy.

`AudioPreference`: `balanced` (itag 140 first), `fastStart` (lowest bitrate),
`bestQuality`. On iOS only AAC (`audio/mp4`) is selected.

## Maintenance

- `dart run tool/sync_clients.dart` regenerates `config/yt_audio_config.json`,
  the server's copy, and `lib/src/config/defaults.g.dart` from yt-dlp master.
  The ejs solver is pinned to yt-dlp's vendored version and verified against
  yt-dlp's SHA3-512 hashes and the GitHub release digests.
- `.github/workflows/sync-clients.yml` runs the sync every 6 hours and opens a PR.
  `live-health.yml` runs live tests every 4 hours.
- If this package lives inside another repository, move `.github/workflows` to
  that repository's root and set `working-directory`.

## Server

```sh
cd server/yt_audio_server
YTA_API_KEY=change-me docker compose up -d --build
```

The compose file also starts the bgutil PO-token provider. Environment variables:
- `YTDLP_CHANNEL`: `stable` (default, daily upgrade), `nightly`, or `pinned`.
- `YTA_PLAYER_CLIENTS`: default `visionos,default`.
- `YTA_COOKIES_FILE`: optional cookies file.
