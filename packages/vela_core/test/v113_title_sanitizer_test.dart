import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final prefix in ['', '【字幕组】']) {
    test('B11 wrapped Chinese season and episode $prefix', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '$prefix【我推的孩子】 第三季 第1集.mkv',
      );
      expect(claims.cleanSeriesTitle, '我推的孩子');
      expect(claims.seasonNumber, 3);
      expect(claims.episodeNumber, 1);
    });
  }
  final strip = MediaTitleSanitizer.stripSearchDecorations;
  final parse = MediaTitleSanitizer.parseFilename;
  for (final (raw, title, episode) in const [
    ('【我推的孩子】', '我推的孩子', null),
    ('【我推的孩子】 第三季', '我推的孩子 第三季', null),
    ('【我推的孩子】 [01].mkv', '我推的孩子', 1),
    ('【字幕组】【我推的孩子】[01][1080p]', '我推的孩子', 1),
    ('【幻樱字幕组】进击的巨人 [01]', '进击的巨人', 1),
    ('进击的巨人【幻樱字幕组】', '进击的巨人', null),
    ('【未闭合', '【未闭合', null),
    ('正文】', '正文】', null),
  ]) {
    test('filename $raw', () {
      final claims = parse(raw);
      expect(claims.rawFileName, raw);
      expect(claims.cleanSeriesTitle, title);
      expect(claims.episodeNumber, episode);
      if (raw.endsWith('第三季')) expect(claims.seasonNumber, 3);
    });
    test('search $raw', () {
      expect(strip(raw), title);
      expect(MediaTitleSanitizer.buildSearchCandidates(raw), contains(title));
    });
  }

  for (final tag in ['1080p', 'HEVC', '01', '幻樱字幕组']) {
    test('reject tag $tag', () {
      expect(parse('【$tag】').cleanSeriesTitle, isEmpty);
      expect(strip('【$tag】'), isEmpty);
    });
  }
  for (final tag in ['SP', 'OVA', 'PV']) {
    test('keep special $tag', () {
      expect(parse('【$tag】').isSpecialOrExtra, isTrue);
      expect(parse('【$tag】作品').isSpecialOrExtra, isTrue);
      expect(strip('【$tag】作品'), contains(tag));
    });
  }
  test('movie, arc and part survive', () {
    const movie = '【剧场版】链锯人 蕾塞篇';
    expect(parse(movie).isMovieHint, isTrue);
    expect(parse(movie).cleanSeriesTitle, contains('链锯人 蕾塞篇'));
    expect(strip(movie), contains('剧场版'));
    const part = '进击的巨人【最终季】Part.2';
    for (final value in [parse(part).cleanSeriesTitle, strip(part)]) {
      expect(value, contains('最终季'));
      expect(value, contains('Part.2'));
    }
  });
  test('a tag with external prose cannot supply a second title', () {
    expect(parse('【未知发布者】正文 [01]').cleanSeriesTitle, '正文');
    expect(strip('【未知发布者】正文'), '【未知发布者】正文');
    expect(parse('【SP】正文 [01]').isSpecialOrExtra, isTrue);
    expect(parse('【作品】 S02E01.mkv').cleanSeriesTitle, '作品');
    expect(parse('【作品】 Part.2').cleanSeriesTitle, '作品 Part.2');
  });
  test('wrapped mixed scripts respect budget', () {
    expect(MediaTitleSanitizer.buildSearchCandidates(
      '【Frieren葬送的芙莉莲】', maxCandidates: 2,
    ), ['葬送的芙莉莲', 'Frieren 葬送的芙莉莲']);
  });
}
