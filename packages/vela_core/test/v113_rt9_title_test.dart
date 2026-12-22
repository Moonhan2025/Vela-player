import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (stem, episode) in [
    ('【我推的孩子 第三季】 EP07 【生日】', 7),
    ('【我推的孩子 第三季】 EP08 【重逢】', 8),
    ('【我推的孩子 第三季】 [07] 【生日】', 7),
    ('【我推的孩子】 [第三季] [EP07] 生日', 7),
    ('【我推的孩子】 [S03] [EP07] 生日', 7),
    ('【我推的孩子】 第三季 [07] 生日', 7),
    ('【我推的孩子】 第三季 [08] 重逢', 8),
    ('【我推的孩子】 第三季 【07】 24 小时的约定', 7),
    ('【我推的孩子】 [S03] [107] 【生日】', 107),
  ]) {
    test('P1-R9-01 R9-P1-01 P1-11 $stem', () {
      for (final group in ['', '【字幕组】']) {
        final result = MediaTitleSanitizer.parseFilename('$group$stem.mkv');
        expect((result.cleanSeriesTitle, result.seasonNumber, result.episodeNumber),
            ('我推的孩子', 3, episode), reason: group);
      }
    });
  }
  for (final tag in ['[2024]', '【2024】', '[720p]', '[4k]', '【10bit】', '[00]']) {
    test('P1-11 ignore non-episode $tag', () {
      expect(MediaTitleSanitizer.parseFilename('星海旅人 $tag.mkv').episodeNumber, isNull);
    });
  }
}
