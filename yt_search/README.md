# yt_search

Pure-Dart YouTube Music client (WEB_REMIX InnerTube) for search, browse and
search suggestions. Replaces `youtube_music_browse` (which was Flutter-bound and
carried an unused OAuth layer). Shares its transport with `yt_audio` via the
`yt_innertube` package.

```dart
final yt = YtSearchClient();
await yt.init();

final result = await yt.searchSections('daft punk', filter: 'songs');
for (final section in result.sections) {
  for (final content in section.contents ?? []) {
    print('${content.title} -> ${content.videoId}');
  }
}

// feed videoId into yt_audio for a playable URL
```

- `searchSections` / `browseSections` / `getAllSections` / `getNextSections`
  return typed `Section`/`Content` models.
- Raw `Map` APIs from the original package (`search`, `browse`,
  `browseContinuation`, `getNextSongList`, `getPlaylistSongs`,
  `getSongDetails`, `addYoutubeHistory`, `getSearchSuggestions`) remain on
  `YtSearchClient` via the ported mixins.

## Verification

- `dart analyze`, `dart test` (offline parsing/param tests).
- Errors throw `InnertubeException` (unlike `youtube_music_browse`, which
  returned `{}` on non-200s).
