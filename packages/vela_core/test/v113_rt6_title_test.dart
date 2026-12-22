import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (suffix, season, episode) in [
    ('第 02 期 EP07 24 小时的约定', 2, 7),
    ('Episode 07 24 小时的约定', null, 7),
    ('S02E07 24 小时的约定', 2, 7),
    ('第7话 24 小时的约定', null, 7),
    ('第03期EP07', 3, 7),
    ('第03期-05', 3, 5),
    ('第03期_05', 3, 5),
    ('第03期', 3, null),
    ('24 小时的约定', null, 24),
  ]) {
    test('P1-R6-03 R6-P2-01 $suffix', () {
      final result = MediaTitleSanitizer.parseFilename('星海旅人 $suffix.mkv');
      expect((result.seasonNumber, result.episodeNumber), (season, episode));
    });
  }
  for (final (suffix, episode) in [
    ('第三季 - 第1话', 1),
    ('第三季_第1话', 1),
    ('第三季 第1期 - EP07', 7),
    ('第三季 第1期_EP07', 7),
    ('第三季 第1期 EP07 季节更替', 7),
    ('第三季 第1期 EP07 - 季节更替', 7),
    ('第三季 第1期 EP07 生日', 7),
    ('第三季 第1期 EP07 24 小时的约定', 7),
    ('第三季 第1期EP07', 7),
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
