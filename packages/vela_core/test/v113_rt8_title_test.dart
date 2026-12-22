import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final token in [
    'EP-07', 'EP07[1080p]', '[EP07]', 'EP07·', 'EP07—', 'EP07・',
    'EP07［1080p］', '「EP07」', '—EP07v2・', '［EP07］',
  ]) {
    test('P1-R6-03 explicit ordinal wins before subtitle digits $token', () {
      final claims = MediaTitleSanitizer.parseFilename('星海旅人 第 02 期 $token 24 小时的约定.mkv');
      expect((claims.seasonNumber, claims.episodeNumber, claims.cleanSeriesTitle),
          (2, 7, '星海旅人'));
    });
  }
  for (final token in ['DEEP07', '3EP07', 'EP07A', 'EP07v2x', 'EP07123']) {
    test('No partial alphanumeric ordinal $token', () {
      final claims = MediaTitleSanitizer.parseFilename('星海旅人 $token 24 小时的约定.mkv');
      expect(claims.episodeNumber, 24);
    });
  }
  for (final (tail, season, episode) in [
    ('第三季 [EP07] 生日', 3, 7),
    ('第三季 [EP08] 重逢', 3, 8),
    ('第三季 第1期 - [EP07] 【生日】', 3, 7),
    ('第三季 第1期 - 【EP07】 【生日】', 3, 7),
    ('第三季 - 07 生日', 3, 7),
    ('第三季 第1回 【生日】', 3, 1),
    ('- [EP07] 生日', null, 7),
    ('—【EP07】 【生日】', null, 7),
    ('- 07 【生日】', null, 7),
    ('EP07 【生日】', null, 7),
  ]) {
    test('P1-11 P2-R5-01 isolate wrapped work before $tail', () {
      for (final group in ['', '【字幕组】']) {
        final claims = MediaTitleSanitizer.parseFilename('$group【我推的孩子】 $tail.mkv');
        expect((claims.cleanSeriesTitle, claims.seasonNumber, claims.episodeNumber),
            ('我推的孩子', season, episode), reason: group);
      }
    });
  }
}
