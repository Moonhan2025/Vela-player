import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final (query, alias) in [
    ('赛博朋克：边缘行者 2', '边缘行者 第二季'),
    ('赛博朋克：边缘行者 第二季', '边缘行者 第二季'),
    ('Cyberpunk: Edgerunners 2', '边缘行者 第二季'),
    ('边缘行者 S02', '赛博朋克：边缘行者 第二季'),
    ('邊緣行者 Ⅱ', '边缘行者 第二季'),
    ('转生史莱姆 Season 2', '关于我转生变成史莱姆这档事 第二季'),
    ('進擊的巨人 II', '进击的巨人 第二季'),
    ('某科学的超电磁炮 T', '某科学的超电磁炮 第三季'),
  ]) {
    test('preserves numbered installment for $query', () {
      final aliases = AnimeAliasCatalog.aliasesFor(query);
      expect(aliases, contains(alias));
      expect(aliases, isNot(contains('边缘行者')));
      expect(aliases, isNot(contains(query)));
    });
  }
  test('a numeric work, segment or special never authorizes season two', () {
    for (final query in [
      '86',
      '86 Part 2',
      '边缘行者 Part 2',
      '边缘行者 SP2',
      '边缘行者 OVA 2',
      '边缘行者 2 前篇',
      '边缘行者 第二季 第2部分',
    ]) {
      expect(AnimeAliasCatalog.aliasesFor(query), isNot(contains('边缘行者 第二季')));
    }
    expect(AnimeAliasCatalog.alternateFullTitle('边缘行者', 2022), isNull);
  });
}
