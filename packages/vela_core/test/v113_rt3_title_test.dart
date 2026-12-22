import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final suffix in [
    '第三季 第1回v2', '第三季 第1回VER.3', '第三季 第1話ver4',
    '第三季 第1集', '第三季 第1话V12', 'S03E01v2', '第三季 EP01Ver.2',
    '第三季 Episode 1v2', '第三季 E01V2',
  ]) {
    test('P1-11 wrapped revision $suffix', () {
      final claims = MediaTitleSanitizer.parseFilename('【字幕组】【我推的孩子】 $suffix.mkv');
      expect((claims.seasonNumber, claims.episodeNumber), (3, 1));
      expect(claims.cleanSeriesTitle, '我推的孩子');
    });
  }
  test('R4-P1-01 revised cour cannot supply an episode', () {
    final claims = MediaTitleSanitizer.parseFilename('【字幕组】【我推的孩子】 第三季 第1期VER.3.mkv');
    expect(claims.seasonNumber, 3);
    expect(claims.episodeNumber, isNull);
    expect(claims.cleanSeriesTitle, '我推的孩子');
  });
  test('P1-11 ordinary releases', () {
    for (final suffix in ['- 01v2', 'S01E01v2']) {
      final claims = MediaTitleSanitizer.parseFilename('[SubGroup] Title $suffix.mkv');
      expect(claims.cleanSeriesTitle, 'Title');
      expect(claims.episodeNumber, 1);
    }
  });
}
