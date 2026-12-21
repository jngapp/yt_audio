import 'package:test/test.dart';
import 'package:yt_audio/yt_audio.dart';

import 'helpers.dart';

void main() {
  group('parseVideoId', () {
    const id = 'dQw4w9WgXcQ';
    for (final input in [
      id,
      ' $id ',
      'https://www.youtube.com/watch?v=$id',
      'https://www.youtube.com/watch?feature=share&v=$id&t=10',
      'https://m.youtube.com/watch?v=$id',
      'https://music.youtube.com/watch?v=$id&list=RD',
      'https://youtu.be/$id?si=abc',
      'https://www.youtube.com/shorts/$id',
      'https://www.youtube.com/embed/$id',
      'https://www.youtube.com/live/$id',
      'https://www.youtube-nocookie.com/embed/$id',
    ]) {
      test(input, () => expect(parseVideoId(input), id));
    }

    test('rejects invalid input', () {
      expect(tryParseVideoId('https://example.com'), isNull);
      expect(tryParseVideoId('tooShort'), isNull);
      expect(() => parseVideoId('nope'), throwsArgumentError);
    });
  });

  group('PlayerResponse', () {
    test('parses JS-less (visionos) response', () {
      final pr = PlayerResponse.fromJson(fixture('visionos_player.json'));
      expect(pr.isPlayable, isTrue);
      expect(pr.audioFormats.map((f) => f.itag), [139, 140, 249, 250, 251]);
      final f140 = pr.audioFormats.firstWhere((f) => f.itag == 140);
      expect(f140.url, startsWith('https://'));
      expect(f140.signatureCipher, isNull);
      expect(f140.contentLength, greaterThan(0));
      expect(f140.isMp4a, isTrue);
      expect(f140.extension, 'm4a');
      expect(pr.expiresInSeconds, greaterThan(0));
    });

    test('parses ciphered (tv) response', () {
      final pr = PlayerResponse.fromJson(fixture('tv_player.json'));
      final f = pr.audioFormats.firstWhere((f) => f.itag == 251);
      expect(f.url, isNull);
      expect(f.signatureCipher!['s'], isNotEmpty);
      expect(f.signatureCipher!['sp'], 'sig');
      expect(Uri.parse(f.baseUrl!).queryParameters['n'], isNotNull);
      expect(f.extension, 'webm');
    });

    test('computes pre-roll ad wait (skip offset wins over length)', () {
      final pr = PlayerResponse.fromJson({
        ...playerJson([audioFormat(140)]),
        'adPlacements': [
          {
            'adPlacementRenderer': {
              'config': {
                'adPlacementConfig': {'kind': 'AD_PLACEMENT_KIND_START'}
              },
              'renderer': {
                'instreamVideoAdRenderer': {
                  'playerVars': 'length_seconds=15&foo=1',
                  'skipOffsetMilliseconds': 5000,
                }
              }
            }
          },
          {
            'adPlacementRenderer': {
              'config': {
                'adPlacementConfig': {'kind': 'AD_PLACEMENT_KIND_MILLISECONDS'}
              },
              'renderer': {
                'instreamVideoAdRenderer': {'playerVars': 'length_seconds=30'}
              }
            }
          },
        ],
        'adSlots': [
          {
            'adSlotRenderer': {
              'adSlotMetadata': {
                'triggerEvent': 'SLOT_TRIGGER_EVENT_BEFORE_CONTENT'
              },
              'fulfillmentContent': {
                'fulfilledLayout': {
                  'playerBytesAdLayoutRenderer': {
                    'renderingContent': {
                      'playerBytesSequentialLayoutRenderer': {
                        'sequentialLayouts': [
                          {
                            'playerBytesAdLayoutRenderer': {
                              'renderingContent': {
                                'instreamVideoAdRenderer': {
                                  'playerVars': 'length_seconds=6.5'
                                }
                              }
                            }
                          }
                        ]
                      }
                    }
                  }
                }
              }
            }
          }
        ],
      });
      expect(pr.adWaitSeconds, 12);
      expect(
          PlayerResponse.fromJson(fixture('visionos_player.json'))
              .adWaitSeconds,
          0);
    });

    test('unplayable response exposes reason', () {
      final pr = PlayerResponse.fromJson(playerJson([],
          status: 'LOGIN_REQUIRED', reason: 'Sign in to confirm'));
      expect(pr.isPlayable, isFalse);
      expect(pr.reason, 'Sign in to confirm');
    });
  });

  group('FormatSelector', () {
    final formats =
        PlayerResponse.fromJson(fixture('visionos_player.json')).audioFormats;

    test('iOS only gets AAC', () {
      const s = FormatSelector(AudioPlatform.ios);
      expect(s.rank(formats, AudioPreference.balanced).map((f) => f.itag),
          [140, 139]);
      expect(s.rank(formats, AudioPreference.bestQuality).first.itag, 140);
      expect(s.rank(formats, AudioPreference.fastStart).first.itag, 139);
    });

    test('Android prefers 140, best quality picks highest bitrate', () {
      const s = FormatSelector(AudioPlatform.android);
      expect(s.rank(formats, AudioPreference.balanced).first.itag, 140);
      expect(s.rank(formats, AudioPreference.bestQuality).first.itag, 251);
      expect(s.rank(formats, AudioPreference.fastStart).first.itag, 249);
    });

    test('prefers default, non-DRC audio track', () {
      final list = [
        AudioFormat.fromJson({
          ...audioFormat(140),
          'audioTrack': {'id': 'es.2', 'audioIsDefault': false},
        }),
        AudioFormat.fromJson(
            {...audioFormat(140), 'xtags': 'CgcKA2RyYxIBMQ==drc'}),
        AudioFormat.fromJson(audioFormat(139)),
      ];
      const s = FormatSelector(AudioPlatform.ios);
      final ranked = s.rank(list, AudioPreference.balanced);
      expect(ranked.first.itag, 139);
      expect(ranked[1].isDrc, isTrue);
      expect(ranked.last.isDefaultAudioTrack, isFalse);
    });
  });

  group('YtAudioConfig', () {
    test('bundled defaults are valid and follow yt-dlp', () {
      final c = YtAudioConfig.bundled;
      expect(c.jslessClients, isNotEmpty);
      expect(c.defaultClients, containsAll(c.jslessClients));
      for (final id in c.jslessClients) {
        expect(c.clients[id]!.requiresJsPlayer, isFalse);
      }
      expect(c.ejs.lib.sha256, hasLength(64));
    });

    test('round-trips through JSON', () {
      final c = YtAudioConfig.bundled;
      final again = YtAudioConfig.fromJson(c.toJson());
      expect(again.toJson(), c.toJson());
    });

    test('rejects unknown schema and unknown client ids', () {
      final json = YtAudioConfig.bundled.toJson();
      expect(() => YtAudioConfig.fromJson({...json, 'schemaVersion': 99}),
          throwsFormatException);
      expect(
          () => YtAudioConfig.fromJson({
                ...json,
                'defaultClients': ['nope']
              }),
          throwsFormatException);
    });
  });
}
