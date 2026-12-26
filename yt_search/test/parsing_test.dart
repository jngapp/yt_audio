import 'package:test/test.dart';
import 'package:yt_innertube/yt_innertube.dart';
import 'package:yt_search/yt_search.dart';

class _SearchClient extends YtSearchClient {
  _SearchClient(this.card);

  final Map<String, dynamic> card;

  @override
  Future<Map<String, dynamic>> sendRequest(
    String endpoint,
    Map<String, dynamic> body, {
    Map<String, String>? headers,
    String additionalParams = '',
  }) async => {
    'contents': {
      'tabbedSearchResultsRenderer': {
        'tabs': [
          {
            'tabRenderer': {
              'content': {
                'sectionListRenderer': {
                  'contents': [
                    {'musicCardShelfRenderer': card},
                  ],
                },
              },
            },
          },
        ],
      },
    },
  };
}

void main() {
  group('search card headers', () {
    final headers = <String, Map<String, dynamic>?>{
      'missing': null,
      'unsupported': {'otherHeaderRenderer': <String, dynamic>{}},
      'basic': {
        'musicCardShelfHeaderBasicRenderer': {
          'title': {
            'runs': [{'text': 'Top result'}],
          },
        },
      },
    };

    for (final entry in headers.entries) {
      test('preserves the top result with a ${entry.key} header', () async {
        final client = _SearchClient({
          if (entry.value != null) 'header': entry.value,
          'title': {
            'runs': [
              {
                'text': 'Song Title',
                'navigationEndpoint': {
                  'watchEndpoint': {
                    'videoId': 'abc123',
                    'watchEndpointMusicSupportedConfigs': {
                      'watchEndpointMusicConfig': {
                        'musicVideoType': 'MUSIC_VIDEO_TYPE_ATV',
                      },
                    },
                  },
                },
              },
            ],
          },
          'thumbnail': {
            'musicThumbnailRenderer': {
              'thumbnail': {
                'thumbnails': [
                  {'url': 'https://i.ytimg.com/x.jpg', 'width': 60, 'height': 60},
                ],
              },
            },
          },
        });

        final result = await client.searchSections('Song Title');
        final section = result.sections.single;
        expect(section.title, entry.key == 'basic' ? 'Top result' : isNull);
        final content = section.contents!.single;
        expect(content.title, 'Song Title');
        expect(content.videoId, 'abc123');
        expect(content.type, ContentType.song);
      });
    }
  });

  group('nav', () {
    test('walks nested maps and lists', () {
      final root = {
        'a': {
          'b': [
            {'c': 42}
          ]
        }
      };
      expect(nav(root, ['a', 'b', 0, 'c']), 42);
      expect(nav(root, ['a', 'x', 'c']), isNull);
    });
  });

  group('getSearchParams', () {
    test('no filter/scope with default spelling returns null', () {
      expect(getSearchParams(null, null, ignoreSpelling: false), isNull);
    });

    test('songs filter produces a non-empty param string', () {
      final p = getSearchParams('songs', null);
      expect(p, isNotNull);
      expect(p, startsWith('EgWKAQII'));
    });

    test('invalid combinations handled like source package', () {
      expect(getSearchParams(null, 'uploads'), 'agIYAw%3D%3D');
      expect(getSearchParams(null, 'library'), 'agIYBA%3D%3D');
    });
  });

  group('Section model', () {
    test('parses a shelf section with a song content item', () {
      final section = Section.fromJson({
        'title': 'Songs',
        'contents': [
          {
            'title': 'Song Title',
            'subtitle': 'Artist - Album',
            'videoId': 'abc123',
            'type': 'SONG',
            'thumbnails': [
              {'url': 'https://i.ytimg.com/x.jpg', 'width': 60, 'height': 60}
            ],
            'artists': [
              {
                'name': 'Artist',
                'endpoint': {'browseId': 'UCxyz'}
              }
            ],
            'album': {
              'name': 'Album',
              'endpoint': {'browseId': 'MPRExyz'}
            }
          }
        ]
      });
      expect(section.title, 'Songs');
      final content = section.contents!.single;
      expect(content.videoId, 'abc123');
      expect(content.type, ContentType.song);
      expect(content.thumbnails.single.width, 60);
      expect(content.artists!.single.name, 'Artist');
      expect(content.album!.name, 'Album');
    });
  });
}
