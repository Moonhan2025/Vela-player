import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final token in [
    'EP07', 'EP-07', 'EP07[1080p]', '[EP07]', 'EP07·', 'EP07【1080p】',
    '(EP07)', '【EP07】', '（EP07）', 'EP07(1080p)', 'EP07v2', 'EP07.',
    'Episode_07', 'Episode:07', 'Episode：07', 'Episode #07', '·EP07',
  ]) {
    test('P1-R6-03 explicit $token wins over subtitle number', () {
      final result = MediaTitleSanitizer.parseFilename('星海旅人 第 02 期 $token 24 小时的约定.mkv');
      expect((result.seasonNumber, result.episodeNumber), (2, 7));
    });
  }
  for (final tail in [
    '- 07 生日', '- 07 【生日】', '- 07 24 小时的约定', '第1期 EP07 【生日】',
    '第1期 EP07 - 【生日】', '第1期 EP07 生日', '第1期 - EP07 生日',
  ]) {
    for (final group in ['', '【字幕组】']) {
      test('P1-11 P2-R5-01 $group $tail', () {
        final result = MediaTitleSanitizer.parseFilename('$group【我推的孩子】 第三季 $tail.mkv');
        expect((result.seasonNumber, result.episodeNumber, result.cleanSeriesTitle),
            (3, 7, '我推的孩子'));
      });
    }
  }
  test('Adjacent EP does not consume the title closing bracket', () {
    final result = MediaTitleSanitizer.parseFilename('【我推的孩子】EP07 【生日】.mkv');
    expect((result.cleanSeriesTitle, result.episodeNumber), ('我推的孩子', 7));
  });
  test('Ordinary prose and unrelated prefix tags stay distinct', () {
    final result = MediaTitleSanitizer.parseFilename('【幻樱字幕组】星海旅人 24 小时的约定.mkv');
    expect((result.cleanSeriesTitle, result.episodeNumber), ('星海旅人', 24));
    expect(MediaTitleSanitizer.parseFilename('星海旅人 DEEP07 24 小时的约定.mkv').episodeNumber, 24);
  });
}
