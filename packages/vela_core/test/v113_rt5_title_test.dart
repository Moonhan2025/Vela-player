import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (suffix, season, episode) in [
    ('第 02 期 EP07', 2, 7),
    ('第 03 期 EP01', 3, 1),
    ('第 03 期 - 05', 3, 5),
    ('第三期', 3, null),
    ('第 02 期', 2, null),
    ('EP07 季节更替', null, 7),
    ('第2期 EP07 季节更替', 2, 7),
    ('Episode 07 期待', null, 7),
    ('E07 部屋', null, 7),
    ('第 02 季 第 03 期 第7话', 2, 7),
    ('02 夏日', null, 2),
  ]) {
    test('P1-NEW-01 R4-P1-01 P1-R5-01 $suffix', () {
      final result = MediaTitleSanitizer.parseFilename('星海旅人 $suffix.mkv');
      expect((result.seasonNumber, result.episodeNumber), (season, episode));
    });
  }

  for (final (suffix, episode) in [
    ('第三季 第1回v2 - END', 1),
    ('第三季 第1回VER.3 · FIN', 1),
    ('第三季 第1期 EP07', 7),
    ('第三季 第2期 EP05', 5),
    ('第三季 第 02 期 第5话v2 - FINAL', 5),
  ]) {
    for (final group in ['', '【字幕组】']) {
      test('P1-11 P2-R5-01 $group $suffix', () {
        final result = MediaTitleSanitizer.parseFilename('$group【我推的孩子】 $suffix.mkv');
        expect((result.seasonNumber, result.episodeNumber, result.cleanSeriesTitle),
            (3, episode, '我推的孩子'));
      });
    }
  }
}
