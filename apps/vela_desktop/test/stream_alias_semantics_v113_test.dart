import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_discovery/episode_tokens.dart' as tokens;
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';

void main() {
  for (final label in ['Part.2', 'Part-2', '第2部分', 'Cour 2', 'Vol.1', 'Vol.2', 'Vol 2']) {
    test('$label has independent numbering', () {
      final name = tokens.canonicalTitle('作品 $label');
      expect(tokens.workParts(name), label.startsWith('Vol') ? isEmpty : equals({2}));
      expect(tokens.workSeasons(name), isEmpty);
      expect(tokens.parseEpisodes(name).numbers, isEmpty);
      expect(tokens.workSeasons('$name s02e01'), {2});
      expect(tokens.parseEpisodes('$name s02e01').numbers, {1});
    });
  }
  test('preserve bracketed identity and prioritize bounded remembered words', () {
    const title = '【我推的孩子】 第三季';
    expect(expandStreamWorkAliases([title]), containsAll([title, '我推的孩子 第三季']));
    expect(StreamSearchQueryPlanner.plan(title: title).first, '我推的孩子 第三季');
    final plan = StreamSearchQueryPlanner.plan(
      title: title, originalTitle: '原名', aliases: ['译名'],
      rememberedQueries: [' ', '命中词', '命中词', '记忆二', '记忆三', '记忆四'],
    );
    expect(plan.take(3), ['命中词', '记忆二', '我推的孩子 第三季']);
    expect(plan, isNot(contains('记忆三')));
    expect(plan.indexOf('原名'), lessThan(plan.indexOf('译名')));
    expect(plan.toSet(), hasLength(plan.length));
    expect(expandStreamWorkAliases(['甲 S2', '乙 S3']), ['甲 S2', '乙 S3']);
  });
}
