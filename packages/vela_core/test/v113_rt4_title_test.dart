import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (suffix, season, episode) in [
    ('第2期 EP07', 2, 7), ('第3期 EP01', 3, 1),
    ('第3期 - 05', 3, 5), ('第三期', 3, null),
    ('第2期 第7回', 2, 7), ('第2期 第七話', 2, 7),
  ]) {
    test('R4-P1-01 season before episode $suffix', () {
      final claims = MediaTitleSanitizer.parseFilename('星海旅人 $suffix.mkv');
      expect((claims.seasonNumber, claims.episodeNumber), (season, episode));
    });
  }
  for (final end in ['', ' END', ' FIN', ' 完', ' Final', ' 全']) {
    test('P1-11 wrapped revision and terminator [$end]', () {
      for (final revision in ['v2', 'VER.3']) {
        final claims = MediaTitleSanitizer.parseFilename(
            '【字幕组】【我推的孩子】 第三季 第1回$revision$end.mkv');
        expect((claims.seasonNumber, claims.episodeNumber, claims.cleanSeriesTitle),
            (3, 1, '我推的孩子'));
      }
    });
  }
}
