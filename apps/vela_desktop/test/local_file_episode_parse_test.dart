import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

/// Mirrors `MediaTitleSanitizer` samples from
/// `packages/vela_core/test/media_display_info_matcher_test.dart`: both parsers
/// must agree on the same bare `Title 02` filenames.
void main() {
  group('LocalFileMediaSourceProvider.parseTitleAndEpisode', () {
    test('extracts bare space separated trailing episode numbers', () {
      const samples = <String, ({int episode, String title})>{
        'Nisemonogatari 02': (episode: 2, title: 'Nisemonogatari'),
        'Nisemonogatari 02 [1080p]': (episode: 2, title: 'Nisemonogatari'),
        'Frieren 01': (episode: 1, title: 'Frieren'),
        '冰之城墙 08': (episode: 8, title: '冰之城墙'),
        'Some Anime 23': (episode: 23, title: 'Some Anime'),
        'Show 07 v2': (episode: 7, title: 'Show'),
      };
      samples.forEach((stem, expected) {
        final parsed =
            LocalFileMediaSourceProvider.parseTitleAndEpisode(stem);
        expect(parsed.episodeNumber, expected.episode, reason: stem);
        expect(parsed.title, expected.title, reason: stem);
        expect(
          parsed.title.contains(RegExp(r'[0-9]')),
          isFalse,
          reason: '$stem keyword must not leak the episode number',
        );
      });
    });

    test('keeps ambiguous title numbers instead of reading an episode', () {
      const samples = <String, String>{
        'Steins;Gate 0': 'Steins;Gate 0',
        'Persona 5': 'Persona 5',
        'Mob Psycho 100': 'Mob Psycho 100',
        '86': '86',
        'LOST 2024': 'LOST 2024',
        'Gundam 00': 'Gundam 00',
      };
      samples.forEach((stem, expectedTitle) {
        final parsed =
            LocalFileMediaSourceProvider.parseTitleAndEpisode(stem);
        expect(parsed.episodeNumber, isNull, reason: stem);
        expect(parsed.title, expectedTitle, reason: stem);
      });
    });

    test('keeps SxxExx, [01] and "- 23" ahead of bare numbers', () {
      final sxe =
          LocalFileMediaSourceProvider.parseTitleAndEpisode('Show 05 S01E07');
      expect(sxe.episodeNumber, 7);
      expect(sxe.title, 'Show 05');

      final bracketed = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        'Frieren 04 [05][1080p]',
      );
      expect(bracketed.episodeNumber, 5);
      expect(bracketed.title, 'Frieren 04');

      final dashed =
          LocalFileMediaSourceProvider.parseTitleAndEpisode('Show 12 - 03');
      expect(dashed.episodeNumber, 3);
      expect(dashed.title, 'Show 12');
    });
  });
}