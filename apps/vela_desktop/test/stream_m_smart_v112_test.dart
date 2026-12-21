import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

CompiledStreamRule _rule([String name = '示例源', bool paged = false]) =>
    const StreamRuleImporter()
        .importPayload({
          'name': name,
          'version': '1',
          'enabled': true,
          'baseUrl': 'https://example.invalid',
          'searchMode': 'xpath',
          'searchURL': paged
              ? '/search?q=@keyword&page=@page'
              : '/search?q=@keyword',
          'searchList': '//li',
          'searchName': './a/text()',
          'searchResult': './a/@href',
          'chapterMode': 'xpath',
          'chapterRoads': '//div',
          'chapterResult': './a',
        })
        .entries
        .single
        .compiled!;

final class _Client implements StreamRuleHttpClient {
  _Client(this.results);
  final List<String> Function(String) results;
  final queries = <String>[];
  final pages = <String?>[];
  Completer<void>? gate;
  Completer<void>? firstGate;
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    final q = request.uri.queryParameters['q'];
    if (q != null) {
      queries.add(q);
      pages.add(request.uri.queryParameters['page']);
    }
    if (queries.length == 1) await firstGate?.future;
    await gate?.future;
    final names = q == null ? <String>[] : results(q);
    final rows = [
      for (final (i, name) in names.indexed)
        '<li><a href="/w/$i">$name</a></li>',
    ];
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: q == null
            ? '<root><div><a href="/episode">第1集</a></div></root>'
            : '<root>${rows.join()}</root>',
        finalUri: request.uri,
      ),
    );
  }
}

StreamSearchMatchResult _match(
  String target,
  List<String> names, {
  int? year,
  int? candidateYear,
}) => matchStreamSearchResults(
  work: StreamEpisodeQuery(aliases: [target], year: year),
  candidates: [
    for (final name in names)
      StreamSearchCandidate(title: name, year: candidateYear),
  ],
);

const _decorated = 'CLANNAD ～AFTER STORY～';
const _clean = 'CLANNAD AFTER STORY';
const _full = '赛博朋克：边缘行者 2';
const _short = '边缘行者 第二季';

final class _MemoryWorkspaceStore implements StreamWorkspaceStore {
  final Map<String, StreamFavorite> favorites = <String, StreamFavorite>{};
  String? ruleSnapshot;

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async =>
      favorites.values.take(limit).toList(growable: false);

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {}

  @override
  Future<void> removeFavorite(String workId) async {}

  @override
  Future<String?> readRuleSnapshot() async => ruleSnapshot;

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    ruleSnapshot = rawJson;
    return true;
  }
}

void main() {
  testWidgets(
    'P2 single retry owns its row after a queued bulk worker returns',
    (tester) async {
      final first = _rule('源甲'), second = _rule('源乙');
      var calls = 0;
      final client = _Client((_) => [++calls == 1 ? '星海' : '其他作品'])
        ..firstGate = Completer<void>();
      Map<String, StreamSourceProbeUpdate>? cache;
      await tester.pumpWidget(
        MaterialApp(
          home: WorkSourceProbeSheet(
            workTitle: '星海',
            keywords: const ['星海'],
            rules: [first, second],
            probePool: StreamSourceProbePool(
              httpClient: client,
              maxConcurrency: 1,
            ),
            onResultsUpdated: (value) => cache = value,
            onPlayItem: (_) {},
          ),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey('work-source-probe-menu-${second.document.id}')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('重新检索该源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(cache![second.document.id]?.items.single.name, '星海');
      client.firstGate!.complete();
      await tester.pumpAndSettle();
      expect(cache![second.document.id]?.items.single.name, '星海');
      expect(cache![first.document.id]?.items.single.name, '其他作品');
    },
  );

  test('A04 panel and directory skip wrong season and find page two', () async {
    final rule = _rule('分页', true);
    for (final panel in [false, true]) {
      var i = 0;
      final client = _Client((_) => [++i == 1 ? '星海 第一季' : '星海 第二季']);
      const work = StreamEpisodeQuery(aliases: ['星海 第二季'], episodeNumber: 1);
      if (panel) {
        final result = await StreamSourceProbePool(httpClient: client)
            .probeSingle(rule, keywords: work.aliases);
        expect(result.items.single.name, '星海 第二季');
      } else {
        final input = StreamEpisodeProbeInput(
          rules: [rule],
          work: work,
          episode: LogicalEpisodeKey('星海', 'ep:1'),
          httpClient: client,
        );
        final source = StreamProbeSource(input, rule);
        addTearDown(source.session.closeOwnedOnce);
        final result = await StreamEpisodeProbe(
          input,
          null,
        ).runProbe(source, StreamRequestCancellation());
        expect(result.match?.selectedItem.name, '星海 第二季');
      }
      expect(client.pages, ['1', '2']);
    }
  });
  test(
    'A02 matching evidence beyond network cap stops the first request',
    () async {
      final client = _Client((_) => ['命中目标']);
      await StreamSourceProbePool(httpClient: client).probeSingle(
        _rule(),
        keywords: [for (var i = 0; i < 20; i++) '别名$i', '命中目标'],
      );
      expect(client.queries, ['别名0']);
    },
  );
  testWidgets('P2 stale cached rule version forces fresh results', (
    tester,
  ) async {
    final rule = _rule();
    final client = _Client((_) => ['星海']);
    await tester.pumpWidget(
      MaterialApp(
        home: WorkSourceProbeSheet(
          workTitle: '星海',
          keywords: const ['星海'],
          rules: [rule],
          probePool: StreamSourceProbePool(httpClient: client),
          initialCachedResults: {
            rule.document.id: StreamSourceProbeUpdate(
              ruleId: rule.document.id,
              ruleName: '旧版',
              ruleVersion: 'old',
              priorityIndex: 0,
              status: StreamSourceProbeStatus.empty,
            ),
          },
          onPlayItem: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.queries, ['星海']);
    expect(find.text('1 个来源 · 1 个结果'), findsOneWidget);
  });

  testWidgets(
    'A03 direct panel consumes selection and retries locked ordinal',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final rule = _rule();
      final store = _MemoryWorkspaceStore()
        ..ruleSnapshot = StreamRuleBindingSnapshot(
          rules: [
            StreamRuleStoredRule(
              document: rule.document,
              enabled: true,
              compiled: rule,
            ),
          ],
        ).toJsonString();
      final intents = <StreamPlayIntent>[];
      final client = HttpBangumiSearchClient(
        baseUrl: 'https://example.invalid',
        client: MockClient((r) async {
          const subject = {
            'id': 8,
            'type': 2,
            'name': 'Star S2',
            'name_cn': '星海 第二季',
            'eps': 1,
            'aliases': ['独立别名 第二季'],
          };
          final Object payload = switch (r.url.path) {
            '/v0/search/subjects' => {
              'data': [subject],
              'total': 1,
            },
            '/v0/episodes' => {
              'data': [
                {'id': 801, 'type': 0, 'sort': 29, 'name': '开端'},
              ],
              'total': 1,
            },
            '/v0/subjects/8' => subject,
            _ => [],
          };
          return http.Response.bytes(utf8.encode(jsonEncode(payload)), 200);
        }),
      );
      Future<StreamSessionResult?> play(StreamPlayIntent intent) async {
        intents.add(intent);
        return StreamSessionResult(
          outcome: intents.length == 1
              ? StreamSessionOutcome.selectionRequired
              : StreamSessionOutcome.opened,
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(
              body: StreamWorkspace(
                onClose: () {},
                workspaceStore: store,
                storeFactory: () => BangumiDiscoveryStore(client: client),
                sourceProbePool: StreamSourceProbePool(
                  httpClient: _Client((_) => ['独立别名 第二季']),
                ),
                onPlayIntent: play,
              ),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 250));
        }
      }

      await settle();
      for (final key in [
        'stream-discovery-subject-currentSeason-8',
        'work-detail-open-source-probe',
      ]) {
        final item = find.byKey(ValueKey(key));
        await tester.ensureVisible(item);
        await tester.tap(item);
        await settle();
      }
      expect(find.text('1 个来源 · 1 个结果'), findsOneWidget);
      await tester.tap(find.text('独立别名 第二季'));
      await settle();
      expect(intents.single.manualWorkItem?.name, '独立别名 第二季');
      await tester.tap(find.textContaining('本季编号'));
      await settle();
      expect(intents.last.chapters.single.query.episodeNumber, 1);
      expect(intents.last.manualWorkItem, same(intents.first.manualWorkItem));
    },
  );
  test(
    'A02 manual source supplies local season without changing query',
    () async {
      final rule = _rule();
      const work = StreamEpisodeQuery(
        aliases: ['CLANNAD 〜AFTER STORY〜'],
        episodeNumber: 1,
      );
      final input = StreamEpisodeProbeInput(
        rules: [rule],
        work: work,
        episode: LogicalEpisodeKey('work', 'ep:1'),
        httpClient: _Client((_) => []),
        manualRuleId: rule.document.id,
        manualWorkKeyword: '团子大家族',
        manualWorkIndex: 0,
        manualWorkItem: StreamRuleSearchItem(
          name: '团子大家族第二季',
          url: Uri.https('example.invalid', '/w/1'),
        ),
      );
      final source = StreamProbeSource(input, rule);
      addTearDown(source.session.closeOwnedOnce);
      final result = await StreamEpisodeProbe(
        input,
        null,
      ).runProbe(source, StreamRequestCancellation());
      expect(result.match, isNotNull);
      expect(work.inferredSeason, isNull);
    },
  );
  testWidgets('P2 clear restores search and all aliases', (tester) async {
    final client = _Client((q) => [q]);
    await tester.pumpWidget(
      MaterialApp(
        home: WorkSourceProbeSheet(
          workTitle: '确认作品 · 星海',
          keywords: const ['星海', '天空'],
          rules: [_rule()],
          probePool: StreamSourceProbePool(httpClient: client),
          onPlayItem: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '手动');
    await tester.tap(
      find.byKey(const ValueKey('work-source-probe-search-submit')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('work-source-probe-search-clear')),
    );
    await tester.pumpAndSettle();
    expect(client.queries, ['星海', '手动', '手動', '星海']);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '星海',
    );
  });
  test(
    'planner preserves tier information and deduplicates after sanitization',
    () {
      final plan = StreamSearchQueryPlanner.plan(
        title: '星海物語 2',
        originalTitle: '「原名」',
        aliases: ['原名', '別名☆', ' 星海物語   2 '],
      );
      expect(plan, ['星海物語 2', '星海物語', '星海物语', '原名', '別名']);
      expect(plan.steps.map((e) => e.tier), [0, 1, 2, 3, 3]);
      expect(StreamSearchQueryPlanner.plan(title: _full).take(2), [
        '赛博朋克 边缘行者 2',
        '赛博朋克 边缘行者',
      ]);
      expect(
        StreamSearchQueryPlanner.plan(title: ' ～~☆★♪♥・：:—–「」『』 星 ☆ ~ 海 '),
        ['星 海'],
      );
      for (final title in ['86', '86 -不存在的战区-', '小 2', '2026']) {
        expect(
          StreamSearchQueryPlanner.plan(title: title).steps
              .where((e) => e.tier == 1),
          isEmpty,
        );
      }
    },
  );
  test('subtitle alone can demote a dubbed edition', () {
    expect(
      matchStreamSearchResults(
        work: const StreamEpisodeQuery(aliases: ['星海物语']),
        candidates: const [
          StreamSearchCandidate(title: '星海物语', subtitle: '粤配'),
          StreamSearchCandidate(title: '星海物语'),
        ],
      ).rankedAllowedIndexes,
      [1, 0],
    );
  });

  for (final (title, n) in [
    (_full, 2),
    ('美好世界 3', 3),
    ('美好世界Ⅱ', 2),
    ('美好世界Ⅲ', 3),
    ('美好世界Ⅳ', 4),
    ('美好世界Ⅴ', 5),
    ('美好世界 II', 2),
    ('美好世界 III', 3),
    ('美好世界 IV', 4),
    ('弹珠汽水瓶里的千岁同学 第2部分', 2),
    ('星海 第2クール', 2),
    ('星海 Part 2', 2),
    ('星海 Cour 2', 2),
  ]) {
    test('season $title', () {
      expect(
        extractExplicitStreamSeasonNumbers(title),
        RegExp('部分|クール|Part|Cour').hasMatch(title) ? <int>{} : {n},
      );
      expect(_match(title, [title]).uniqueAllowedIndex, 0);
      expect(
        _match(title, [
          '${stripStreamSeasonBaseAlias(title)!} 第一季',
        ]).allowedIndexes,
        isEmpty,
      );
    });
  }
  test('number and year guards', () {
    for (final title in [
      '2026',
      '美好世界 1999',
      '86',
      '86 -不存在的战区-',
      '91Days',
      '100女友',
      '3月的狮子',
      'CIVIL',
    ]) {
      expect(extractExplicitStreamSeasonNumbers(title), isEmpty, reason: title);
      expect(stripStreamSeasonBaseAlias(title), isNull, reason: title);
      expect(_match(title, [title]).uniqueAllowedIndex, 0, reason: title);
    }
  });
  test('safe bidirectional core, no sibling or tiny fragments', () {
    expect(_match(_full, [_short]).uniqueAllowedIndex, 0);
    expect(_match(_short, [_full]).uniqueAllowedIndex, 0);
    expect(
      _match(_full, ['边缘行者 第一季', '行者 2', '边缘行者', '别的行者 第二季']).allowedIndexes,
      isEmpty,
    );
    expect(_match('86', ['86 -不存在的战区-']).allowedIndexes, isEmpty);
  });
  test('final arcs and remake markers stay discriminative', () {
    const arc = '进击的巨人 最终季 完结篇 后篇';
    expect(stripStreamSeasonBaseAlias(arc), '进击的巨人');
    expect(
      _match(arc, [
        '進擊的巨人 最終季 完結篇 後篇',
        '进击的巨人 最终季 完结篇 前篇',
        '进击的巨人 最终季',
        '进击的巨人',
      ]).allowedIndexes,
      [0],
    );
    expect(_match('战斗之魂[Re]', ['战斗之魂', '战斗之魂[Re]']).allowedIndexes, [1]);
    expect(_match('战斗之魂', ['战斗之魂[Re]']).allowedIndexes, isEmpty);
  });
  test('a collection cannot outrank or substitute the main series', () {
    final r = _match('星海物语', ['星海物语 合集', '星海物语']);
    expect(r.ambiguousIndexes, [0]);
    expect(r.allowedIndexes, [1]);
    expect(r.uniqueAllowedIndex, 1);
  });
  test('numeric parts remain distinct within the same season', () {
    final r = _match('星海物语 第三季 第2部分', [
      '星海物语 S3 Cour 2',
      '星海物语 S3 Part 1',
      '星海物语 S3',
      '星海物语 S2',
    ]);
    expect(r.allowedIndexes, [0]);
  });
  test('same rule ambiguity cannot block an exact episode', () {
    final r = _match('星海物语', ['星海物语 OVA SP', '星海物语 总集篇', '星海物语', '星海物语 S1 S2']);
    expect(r.ambiguousIndexes, isNotEmpty);
    expect(r.uniqueAllowedIndex, 2);
  });
  test('adjacent years and script normalization', () {
    for (final delta in [-2, -1, 0, 1, 2]) {
      expect(
        _match(
          '賽博朋克',
          ['赛博朋克'],
          year: 2025,
          candidateYear: 2025 + delta,
        ).uniqueAllowedIndex,
        delta.abs() <= 1 ? 0 : null,
      );
    }
    expect(_match('進擊的巨人', ['进击的巨人']).uniqueAllowedIndex, 0);
  });
  test('dub and extras rank below original unless requested', () {
    for (final label in ['国配', '粤配', '中配', '台配', '国语', '粤语']) {
      final names = ['星海物语 $label', '星海物语'];
      expect(_match('星海物语', names).rankedAllowedIndexes, [1, 0], reason: label);
      expect(
        _match(names.first, names.reversed.toList()).uniqueAllowedIndex,
        1,
        reason: label,
      );
    }
  });
  test(
    'pool sends sanitized query once, fallback after unrelated hits',
    () async {
      final client = _Client((_) => ['逆转裁判', '蜡笔小新']);
      final pool = StreamSourceProbePool(httpClient: client);
      final rule = _rule();
      await Future.wait([
        for (final q in [_decorated, _clean])
          pool.probeSingle(rule, keywords: [q, '别名']),
      ]);
      expect(client.queries, [_clean, '别名']);
    },
  );
  test(
    'cancelling one subscriber keeps the other alive; retry is fresh',
    () async {
      final client = _Client((_) => ['命中'])..gate = Completer<void>();
      final pool = StreamSourceProbePool(httpClient: client);
      final rule = _rule();
      final token = StreamRequestCancellation();
      final a = pool.probeSingle(
        rule,
        keywords: [_decorated],
        cancellation: token,
      );
      final b = pool.probeSingle(rule, keywords: [_clean]);
      token.cancel();
      expect((await a).status, StreamSourceProbeStatus.failed);
      client.gate!.complete();
      expect((await b).status, StreamSourceProbeStatus.hit);
      expect(client.queries, [_clean]);
      await pool.probeSingle(rule, keywords: [_clean]);
      expect(client.queries, [_clean, _clean]);
    },
  );
  test('pool falls through zero hits only and stops at alias', () async {
    final client = _Client((q) => q == '原名' ? ['原名 第二季'] : []);
    final result = await StreamSourceProbePool(httpClient: client)
        .probeSingle(_rule(), keywords: ['星海物語 2', '原名', '其他']);
    expect(client.queries, ['星海物語 2', '星海物語', '星海物语', '原名']);
    expect(result.matchedKeyword, '原名');
  });
  test('directory search continues on nonempty wrong work and shares concurrent sends', () async {
    final client = _Client((q) => ['无关作品']);
    final rule = _rule();
    final input = StreamEpisodeProbeInput(
      rules: [rule],
      work: const StreamEpisodeQuery(
        aliases: [_decorated, '别名'],
        episodeNumber: 1,
      ),
      episode: LogicalEpisodeKey('work', 'ep:1'),
      httpClient: client,
    );
    final source = StreamProbeSource(input, rule);
    addTearDown(source.session.closeOwnedOnce);
    final probe = StreamEpisodeProbe(input, null);
    await Future.wait([
      for (var i = 0; i < 2; i++)
        probe.runProbe(source, StreamRequestCancellation()),
    ]);
    expect(client.queries, [_clean, '别名']);
  });
  test('directory reaches chapter one via the first non-empty tier', () async {
    final client = _Client(
      (q) => q == '赛博朋克 边缘行者' ? ['边缘行者 第二季 国配', _short] : [],
    );
    final rule = _rule();
    final input = StreamEpisodeProbeInput(
      rules: [rule],
      work: const StreamEpisodeQuery(aliases: [_full, '备用名'], episodeNumber: 1),
      episode: LogicalEpisodeKey('work', 'ep:1'),
      httpClient: client,
    );
    final source = StreamProbeSource(input, rule);
    addTearDown(source.session.closeOwnedOnce);
    final result = await StreamEpisodeProbe(
      input,
      null,
    ).runProbe(source, StreamRequestCancellation());
    expect(client.queries, ['赛博朋克 边缘行者 2', '赛博朋克 边缘行者']);
    expect(result.match?.selectedItem.name, _short);
  });
  testWidgets('cached results explain year and ambiguity and rank sources', (
    tester,
  ) async {
    final rule = _rule();
    final other = _rule('备选源');
    StreamSourceProbeUpdate update(
      CompiledStreamRule source,
      int priority,
      List<StreamRuleSearchItem> items,
    ) => StreamSourceProbeUpdate(
      ruleId: source.document.id,
      ruleName: source.document.name,
      ruleVersion: source.document.version,
      priorityIndex: priority,
      status: StreamSourceProbeStatus.hit,
      items: items,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WorkSourceProbeSheet(
          workTitle: '星海物语',
          workYear: 2026,
          rules: [other, rule],
          keywords: const ['星海物语'],
          probePool: const StreamSourceProbePool(),
          onPlayItem: (_) {},
          initialCachedResults: {
            other.document.id: update(other, 0, const [
              StreamRuleSearchItem(name: '无关作品'),
            ]),
            rule.document.id: update(rule, 1, const [
              StreamRuleSearchItem(name: '星海物语', extra: {'year': '2022'}),
              StreamRuleSearchItem(name: '星海物语 S1 S2'),
              StreamRuleSearchItem(name: '星海物语', extra: {'year': '2025'}),
            ]),
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('年份差异'), findsNothing);
    expect(find.textContaining('存在歧义'), findsOneWidget);
    expect(find.text('2 个来源 · 2 个结果'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('示例源')).dy,
      lessThan(tester.getTopLeft(find.text('备选源')).dy),
    );
    expect(find.text('无关作品'), findsNothing);
  });
  testWidgets(
    'sheet ranks exact, explains mismatch, folds noise and retains original selection',
    (tester) async {
      final rule = _rule();
      final client = _Client((_) => ['逆转裁判', '$_clean 第二季', _clean, '蜡笔小新']);
      WorkSourceProbePlaySelection? played;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => WorkSourceProbeSheet(
                    workTitle: _decorated,
                    rules: [rule],
                    keywords: const [_decorated],
                    probePool: StreamSourceProbePool(httpClient: client),
                    onPlayItem: (s) => played = s,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('1 个来源 · 1 个结果'), findsOneWidget);
      expect(find.text('逆转裁判'), findsNothing);
      expect(find.text('蜡笔小新'), findsNothing);
      await tester.tap(find.textContaining('无关结果'));
      await tester.pumpAndSettle();
      expect(find.textContaining('季号不一致'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text(_clean).last).dy,
        lessThan(tester.getTopLeft(find.text('$_clean 第二季')).dy),
      );
      expect(find.text('逆转裁判'), findsOneWidget);
      await tester.tap(find.text('$_clean 第二季'));
      await tester.pumpAndSettle();
      expect(played?.workIndex, 1);
      expect(played?.keyword, _clean);
      expect(played?.item.name, '$_clean 第二季');
    },
  );
}
