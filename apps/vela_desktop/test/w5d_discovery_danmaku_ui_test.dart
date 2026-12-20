import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/models.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/source_picker.dart';

Widget host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      const AppearancePreferences(reduceMotion: true),
    ),
    child: Scaffold(body: child),
  ),
);

final class _MemoryWorkspaceStore extends Fake implements StreamWorkspaceStore {
  String? rules;
  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async => [];
  @override
  Future<String?> readRuleSnapshot() async => rules;
  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    rules = rawJson;
    return true;
  }
}

Future<void> _pumpAsync(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    });
    await tester.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await _pumpAsync(tester);
}

Map<String, Object?> _rulePayload(
  String id, {
  String name = '规则甲',
  String description = '描述一',
  String host = 'alpha',
}) {
  final base = 'https://$host.example.test';
  return <String, Object?>{
    'id': id,
    'name': name,
    'version': '1',
    'enabled': false,
    'baseUrl': base,
    'description': description,
    'search': <String, Object?>{
      'url': '$base/search?q={keyword}',
      'list': "//li[@class='hit']",
      'name': ".//span[@class='name']/text()",
      'result': ".//a/@href",
      'cover': ".//img/@data-src",
      'description': ".//p[@class='desc']/text()",
    },
    'detail': <String, Object?>{
      'url': '$base/detail{detailPath}',
      'name': "//h1/text()",
      'cover': "//img[@id='poster']/@src",
      'description': "//div[@id='summary']/text()",
    },
    'chapter': <String, Object?>{
      'url': '$base/chapters',
      'list': "//ul[@id='chapters']/li",
      'name': ".//a/text()",
      'result': ".//a/@href",
    },
    'play': <String, Object?>{
      'url': '$base/play{chapterPath}',
      'list': '//source',
      'name': './@label',
      'result': './@src',
    },
  };
}

final class _SourceClient implements StreamRuleHttpClient {
  final calls = <Uri>[];
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    calls.add(request.uri);
    final body = request.uri.path.startsWith('/search')
        ? '<li class="hit"><span class="name">Demo</span><a href="/demo">Demo</a></li>'
        : '<ul id="chapters"><li><a href="/one">1</a></li><li><a href="/two">2</a></li></ul>';
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: request.uri,
      ),
    );
  }
}

void main() {
  testWidgets(
    'W5D offline search carries chosen item through fallback detail',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final memoryStore = _MemoryWorkspaceStore();
      final rules = StreamRuleBindingController(
        readSnapshot: memoryStore.readRuleSnapshot,
        writeSnapshot: memoryStore.writeRuleSnapshot,
      );
      await rules.initialize();
      rules.previewImport([
        jsonEncode(_rulePayload('rule_a')..['enabled'] = true),
        jsonEncode(_rulePayload('rule_b', name: 'Disabled', host: 'beta')),
      ]);
      expect(await rules.confirmImport(), isTrue);
      rules.dispose();
      final client = _SourceClient();
      StreamPlayIntent? played;
      var attempts = 0;
      Future<StreamSessionResult> play(StreamPlayIntent intent) async {
        played = intent;
        return StreamSessionResult(
          outcome: ++attempts == 1
              ? StreamSessionOutcome.selectionRequired
              : StreamSessionOutcome.opened,
        );
      }

      await tester.pumpWidget(
        host(
          StreamWorkspace(
            initialDiscoverySection: StreamDiscoverySection.search,
            workspaceStore: memoryStore,
            repositoryResolver: () async => null,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(
                client: MockClient((_) async => http.Response('', 503)),
              ),
            ),
            sourceProbePool: StreamSourceProbePool(httpClient: client),
            onPlayIntent: play,
          ),
        ),
      );
      await _pumpAsync(tester);
      await tester.enterText(
        find.byKey(const ValueKey('stream-discovery-search-field')),
        'Demo',
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('stream-discovery-search-submit')),
      );
      expect(client.calls, isEmpty);
      await _tapVisible(tester, find.text('在已启用的 1 个播放来源中查找'));
      await _tapVisible(tester, find.text('Demo').last);
      await _pumpAsync(tester);
      expect(find.byType(WorkDetailView), findsOneWidget);
      expect(played, isNull);
      final model = tester
          .widget<WorkDetailView>(find.byType(WorkDetailView))
          .model;
      expect(model.allChapters.map((c) => c.chapterKey), [
        'ep1',
        'ep2',
      ], reason: '${client.calls} ${model.failureMessage}');
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('work-detail-chapter-ep2')),
      );
      expect(played?.manualWorkItem?.name, 'Demo');
      expect(played?.manualWorkKeyword, 'Demo');
      expect(played?.manualWorkIndex, 0);
      expect(played?.selectedEpisode.episodeKey, 'ep2');
      expect(attempts, 1);
      await _tapVisible(tester, find.text('Demo').last);
      expect(attempts, 2);
      expect(played?.manualWorkItem?.name, 'Demo');
      final workspace = tester.state<StreamPlaybackState>(
        find.byType(StreamWorkspace),
      );
      final routes = await workspace.loadRoads(
        model.allChapters.first.sources.single.sourceId,
        'ep1',
      );
      expect(routes.single.displayLabel, '线路 1 · 2 集');
      expect(client.calls.map((uri) => uri.host).toSet(), {
        'alpha.example.test',
      });
    },
  );

  test('title matcher keeps hot keys, evicts the oldest and retries script variants once', () async {
    final terms = <String>[];
    final client = HttpBangumiSearchClient(
      client: MockClient((request) async {
        terms.add(jsonDecode(request.body)['keyword'] as String);
        return http.Response('{"data":[]}', 200);
      }),
    );
    for (var i = 0; i < 64; i++) {
      await client.searchAnime('Demo$i');
    }
    await client.searchAnime('Demo0');
    await client.searchAnime('Demo64');
    await client.searchAnime('Demo0');
    expect(terms, hasLength(65));
    await client.searchAnime('Demo1');
    expect(terms, hasLength(66));
    await client.searchAnime('動畫');
    expect(terms.skip(66), ['動畫', '动画']);
    await client.searchAnime('動畫');
    expect(terms, hasLength(68));
  });

  test('season retry once, cache hit, refresh bypass and expiry', () async {
    var time = DateTime(2026);
    final terms = <String>[];
    final client = HttpBangumiSearchClient(
      clock: () => time,
      client: MockClient((request) async {
        terms.add(jsonDecode(request.body)['keyword'] as String);
        return http.Response('{"data":[],"total":0}', 200);
      }),
    );
    await client.searchAnimePage('Show Season 2');
    expect(terms, ['Show Season 2', 'Show']);
    await client.searchAnimePage('Show Season 2');
    expect(terms, hasLength(2));
    await client.searchAnimePage('Show Season 2', bypassCache: true);
    expect(terms, hasLength(4));
    time = time.add(const Duration(minutes: 11));
    await client.searchAnimePage('Show Season 2');
    expect(terms, hasLength(6));
  });
  for (final status in [
    StreamDiscoveryPageStatus.complete,
    StreamDiscoveryPageStatus.failed,
  ]) {
    testWidgets('one click enabled source search $status', (tester) async {
      String? term;
      await tester.pumpWidget(
        host(
          StreamDiscoveryView(
            hasConfiguredSources: true,
            initialSection: StreamDiscoverySection.search,
            onOpenSubject: (_) {},
            onManageSources: () {},
            fallbackSourceCount: 2,
            onFallbackSearch: (q) => term = q,
            loadSearch: (_) async =>
                StreamDiscoveryPageResult(items: const [], status: status),
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('stream-discovery-search-field')),
        'Test',
      );
      await tester.tap(
        find.byKey(const ValueKey('stream-discovery-search-submit')),
      );
      await tester.pumpAndSettle();
      expect(term, isNull);
      await tester.tap(find.text('在已启用的 2 个播放来源中查找'));
      expect(term, 'Test');
    });
  }
  testWidgets('load only expanded source and show available episodes', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      host(
        SourcePickerDialog(
          chapter: WorkChapterViewData(chapterKey: 'ep1', title: '第一集'),
          sources: const [
            WorkPlaySourceViewData(sourceId: 'a', displayName: 'A'),
            WorkPlaySourceViewData(sourceId: 'b', displayName: 'B'),
          ],
          loadRoads: (id, key) async {
            calls.add('$id/$key');
            return const [
              WorkPlayRouteViewData(
                routeId: 'stream-index:1',
                label: '线路 2',
                detailLabel: '12 集 · 上次成功',
              ),
            ];
          },
        ),
      ),
    );
    expect(calls, isEmpty);
    await tester.tap(find.text('展开线路'));
    await tester.pumpAndSettle();
    expect(calls, ['a/ep1']);
    final road = find.text('线路 2 · 12 集 · 上次成功');
    await tester.tap(road);
    await tester.pump();
    expect(
      tester
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, '线路 2 · 12 集 · 上次成功'),
          )
          .selected,
      isTrue,
    );
  });
  for (final special in [false, true]) {
    testWidgets('offset scope special=$special', (tester) async {
      await tester.pumpWidget(
        host(
          DanmakuScopeDialog(
            title: special ? 'OVA' : '正篇',
            special: special,
            video: 26,
            provider: 1,
          ),
        ),
      );
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, special ? '仅这一集' : '本季后续集'),
            )
            .selected,
        isTrue,
      );
      expect(find.text('第26集 → 第1集'), findsOneWidget);
      expect(find.text('第27集 → 第2集'), special ? findsNothing : findsOneWidget);
      expect(find.text('第28集 → 第3集'), special ? findsNothing : findsOneWidget);
      await tester.tap(find.text('仅这一集'));
      await tester.pump();
      expect(find.text('第27集 → 第2集'), findsNothing);
    });
  }
  testWidgets('OSD reports effective count, latest and preserved archive', (
    tester,
  ) async {
    for (final (failed, fallback, added, message) in [
      (false, false, 9, '弹幕已更新，新增 9 条'),
      (false, false, 0, '已是最新弹幕'),
      (true, true, 0, '暂时无法更新，继续使用已保存的弹幕'),
    ]) {
      await tester.pumpWidget(
        host(
          DanmakuRefreshFeedback(
            failed: failed,
            fallback: fallback,
            added: added,
          ),
        ),
      );
      expect(find.text(message), findsOneWidget);
    }
    expect(danmakuSavedSummary(DateTime.now()), '离线已保存 · 刚刚更新');
    expect(
      danmakuSavedSummary(DateTime.now().subtract(const Duration(days: 3))),
      '离线已保存 · 3 天前更新',
    );
  });
  test('detail infobox aliases and movie platform', () {
    final detail = BangumiSubjectDetail.tryParse({
      'id': 9,
      'name': 'Demo',
      'platform': '剧场版',
      'infobox': [
        {
          'key': '别名',
          'value': [
            {'v': 'Demo movie'},
          ],
        },
      ],
    });
    expect(detail?.aliases, ['Demo movie']);
    expect(detail?.isMovie, isTrue);
  });
}
