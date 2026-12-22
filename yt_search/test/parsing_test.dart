import 'package:test/test.dart';
import 'package:yt_innertube/yt_innertube.dart';
import 'package:yt_search/yt_search.dart';

void main() {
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
