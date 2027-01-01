import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('B207 ordinal needs a numbered unit', () {
    expect(AnimeAliasCatalog.aliasesFor('日常第一天'), isEmpty);
    expect(AnimeAliasCatalog.aliasesFor('日常第二季'), contains('Nichijou第二季'));
  });
  final aliases = AnimeAliasCatalog.aliasesFor;
  for (final (a, b) in const [
    ('【我推的孩子】', '我推的孩子'),
    ('药屋少女的呢喃', '药师少女的独语'),
    ('吹响！悠风号', '吹响吧！上低音号'),
    ('轻音', '轻音少女'),
    ('迷宫饭', '迷宮飯'),
    ('莉可丽丝', 'Lycoris Recoil'),
    ('赛博朋克：边缘行者', '赛博朋克：边缘跑者'),
    ('间谍过家家', 'SPY×FAMILY'),
    ('Fate/Zero', '命运之夜前传'),
    ('化物语', '化物語'),
    ('死神', 'BLEACH'),
    ('孤独摇滚', '孤獨搖滾'),
  ]) {
    test('both directions $a', () {
      expect(aliases(a), contains(b));
      expect(aliases(b), contains(a));
    });
  }
  for (final (name, base, season) in const [
    ('CLANNAD ～AFTER STORY～', '团子大家族', 2),
    ('我的青春恋爱物语果然有问题 续', '我的青春恋爱物语果然有问题', 2),
    ('我的青春恋爱物语果然有问题 完', '我的青春恋爱物语果然有问题', 3),
    ('某科学的超电磁炮 S', '某科学的超电磁炮', 2),
    ('某科学的超电磁炮 T', '某科学的超电磁炮', 3),
    ('反叛的鲁路修 R2', '反叛的鲁路修', 2),
    ('轻音少女!!', '轻音少女', 2),
    ('辉夜大小姐想让我告白？', '辉夜大小姐想让我告白', 2),
    ('辉夜大小姐想让我告白 Ultra Romantic', '辉夜大小姐想让我告白', 3),
  ]) {
    test('sequel $name', () {
      expect(AnimeAliasCatalog.seasonNumberFor(name), season);
      final numeric = AnimeAliasCatalog.seasonTitle(base, season);
      expect(aliases(name), contains(numeric));
      expect(aliases(numeric), contains(name));
      expect(aliases(name), isNot(contains(base)));
      expect(aliases(base), isNot(contains(name)));
    });
  }
  test('boundaries and UI labels', () {
    for (final name in ['日常生活', '日常の話', '死神少爷', 'BLEACHing', '轻音乐',
        'CLANNADafter story', 'Fate', '物语']) {
      expect(aliases(name), isEmpty, reason: name);
    }
    expect(aliases('化物语'), isNot(contains('物语系列')));
    expect(aliases('Fate/Zero'), isNot(contains('Fate/stay night')));
    expect(AnimeAliasCatalog.seasonNumberFor('别的作品 R2'), isNull);
    expect(aliases('药屋少女的呢喃 第二季 Part.2'), contains('药师少女的独语 第二季 Part.2'));
    expect(aliases('【剧场版】链锯人 蕾塞篇'), contains('【剧场版】电锯人 蕾塞篇'));
  });

  test('only the full 2022 Edgerunners pair provides an exact alternate', () {
    const primary = '赛博朋克：边缘行者';
    const alternate = '赛博朋克：边缘跑者';
    final other = AnimeAliasCatalog.alternateFullTitle;
    expect(other(primary, 2022), alternate);
    expect(other(alternate, 2022), primary);
    expect(other(primary, null), isNull);
    expect(other(primary, 2023), isNull);
    for (final title in ['赛博朋克', '边缘跑者', '赛博浪客', '$primary 第二季']) {
      expect(other(title, 2022), isNull, reason: title);
    }
  });

  test('compact sequels and subtitle guards', () {
    expect(aliases('某科学的超电磁炮T'), contains('某科学的超电磁炮 第三季'));
    expect(aliases('反叛的鲁路修R2'), contains('叛逆的鲁路修 第二季'));
    expect(aliases('轻音少女!! 特别篇'), contains('輕音少女!! 特别篇'));
    expect(aliases('轻音少女!! 特别篇'), isNot(contains('轻音少女 第二季')));
    expect(aliases('间谍过家家 S03'), contains('間諜家家酒 S03'));
    expect(aliases('某科学的超电磁炮 S03'), contains('某科学的超电磁炮 T'));
  });
}
