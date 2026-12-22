import '../models/section_model.dart';
import 'mixins/browsing.dart';
import 'mixins/search.dart';
import 'yt_music_service.dart';

/// Typed result of a [YtSearchClient.searchSections] call.
class SearchResult {
  final List<Section> sections;
  final String? continuation;

  SearchResult({required this.sections, this.continuation});
}

/// YouTube Music search/browse client (WEB_REMIX InnerTube).
///
/// Low-level methods ([search], [browse], [browseContinuation],
/// [getNextSongList], [getPlaylistSongs], [getSongDetails],
/// [addYoutubeHistory]) return the parsed `Map` shapes. The typed helpers
/// ([searchSections], [browseSections], [getAllSections], [getNextSections])
/// decode them into `Section`/`Content` models and track pagination.
///
/// Feed a `Content.videoId` into `yt_audio` to get a playable stream URL.
class YtSearchClient extends YtMusicService
    with BrowsingMixin, SearchMixin {
  YtSearchClient({super.client});

  String? _continuation;
  bool _isFirst = true;

  /// Clears the home-feed pagination cursor.
  void reset() {
    _continuation = null;
    _isFirst = true;
  }

  /// Fetches the full home feed, following continuations to the end.
  Future<List<Section>> getAllSections() async {
    final List<Section> sectionList = [];
    String? continuation;
    var isFirst = true;
    while (isFirst || (continuation != null && continuation.isNotEmpty)) {
      final browseResults = isFirst
          ? await browse()
          : await browse(additionalParams: continuation!);
      isFirst = false;
      for (final sectionJson
          in browseResults['sections'] as List? ?? const []) {
        sectionList
            .add(Section.fromJson(sectionJson.cast<String, dynamic>()));
      }
      continuation = browseResults['continuation'] as String?;
    }
    return sectionList;
  }

  /// Fetches the next page of home-feed sections ([] when exhausted).
  Future<List<Section>> getNextSections() async {
    if (!_isFirst && _continuation == null) return [];
    final browseResults = _isFirst
        ? await browse()
        : await browseContinuation(additionalParams: _continuation!);
    _isFirst = false;
    _continuation = browseResults['continuation'] as String?;
    return [
      for (final sectionJson
          in browseResults['sections'] as List? ?? const [])
        Section.fromJson(sectionJson.cast<String, dynamic>()),
    ];
  }

  /// Typed browse: returns decoded [Section]s (drops `header`/`chips`,
  /// which remain available via the raw [browse]).
  Future<List<Section>> browseSections(
      {Map<String, dynamic>? body,
      int limit = 3,
      String additionalParams = ''}) async {
    final results = await browse(
        body: body, limit: limit, additionalParams: additionalParams);
    return [
      for (final sectionJson in results['sections'] as List? ?? const [])
        Section.fromJson(sectionJson.cast<String, dynamic>()),
    ];
  }

  /// Typed search: decoded [Section]s plus the raw continuation token.
  Future<SearchResult> searchSections(String query,
      {String? filter,
      String? scope,
      int limit = 30,
      bool ignoreSpelling = false,
      String additionalParams = '',
      Map<String, dynamic>? endpoint}) async {
    final results = await search(query,
        filter: filter,
        scope: scope,
        limit: limit,
        ignoreSpelling: ignoreSpelling,
        additionalParams: additionalParams,
        endpoint: endpoint);
    return SearchResult(
      sections: [
        for (final sectionJson in results['sections'] as List? ?? const [])
          Section.fromJson(sectionJson.cast<String, dynamic>()),
      ],
      continuation: results['continuation'] as String?,
    );
  }
}
