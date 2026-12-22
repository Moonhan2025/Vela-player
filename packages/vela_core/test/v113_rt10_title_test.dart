import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (stem, title, season) in [
    ('我推的孩子 第二季 EP07 [1080p][DTS5.1]', '我推的孩子', 2),
    ('我推的孩子 第三季 EP07 [1080p][DTS5.1]', '我推的孩子', 3),
    ('我推的孩子 第三季 EP07 [1080p][FLAC]', '我推的孩子', 3),
    ('进击的巨人 第二季 第7话 [DTS5.1]', '进击的巨人', 2),
    for (final tag in ['DTS5.1', 'DTS2.0', 'OPUS5.1', 'DTS-HD5.1', 'AVS2'])
      ('进击的巨人 第三季 第7话 [$tag]', '进击的巨人', 3),
    ('【我推的孩子 第三季】 EP07 【生日】', '我推的孩子', 3),
    ('【我推的孩子】 [第三季] [EP07] 生日', '我推的孩子', 3),
    ('【我推的孩子】 [S03] [EP07] 生日', '我推的孩子', 3),
    ('星海旅人 第 02 期 EP07 24 小时的约定', '星海旅人', 2),
    ('Title S02E07 [DTS5.1]', 'Title', 2),
    ('我推的孩子 第二季 EP07 S05 的秘密', '我推的孩子', 2),
    ('【我推的孩子】 [第三季] [EP07] Season 5', '我推的孩子', 3),
    ('Title 2nd Season EP07 S05', 'Title', 2),
    ('Title Season 2 EP07 R1', 'Title', 2),
    ('我推的孩子 第二季 EP07 回顾 S05E09', '我推的孩子', 2),
    ('【我推的孩子 第三季】 [07] 回顾 S05E09', '我推的孩子', 3),
    ('我推的孩子 第三季 - 07 回顾 S05E09', '我推的孩子', 3),
    ('Title EP07 第五季的约定', 'Title', null),
  ]) {
    test('P1-R10-01 $stem', () {
      final result = MediaTitleSanitizer.parseFilename('$stem.mkv');
      expect((result.cleanSeriesTitle, result.seasonNumber, result.episodeNumber),
          (title, season, 7));
    });
  }

  for (final tag in [
    'DTS5.1', 'DTS2.0', 'OPUS2.0', 'OPUS5.1', 'DDP5.1', 'AC3_5.1',
    'H265', 'AVS2', '2S03', 'S5.1', 'Season 2.0', 'OffSeason2',
    'S02X', 'Season 3D', 'DTS5E07',
  ]) {
    test('ignore technical or embedded token [$tag]', () {
      expect(MediaTitleSanitizer.extractSeasonHint('[$tag]'), isNull);
      final result = MediaTitleSanitizer.parseFilename('Title [$tag] EP07.mkv');
      expect((result.seasonNumber, result.episodeNumber), (null, 7));
    });
  }

  for (final (text, season) in [
    ('Title_S02E07', 2),
    ('[s03e07v2]', 3),
    ('[Season 02]', 2),
    ('1st Season', 1),
    ('12th Season', 12),
  ]) {
    test('extract season from $text', () {
      expect(MediaTitleSanitizer.extractSeasonHint(text), season);
    });
  }
}
