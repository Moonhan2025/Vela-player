import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_library_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources_view.dart';
import 'control_center_ui_test.dart' show createControlCenterTestController;

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData(useMaterial3: true),
  home: VelaAppearanceScope(
    tokens: _tokens,
    child: Scaffold(body: child),
  ),
);

http.Response _json(Object body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  200,
  headers: const <String, String>{'content-type': 'application/json'},
);

Map<String, Object?> _subjectJson(
  int id, {
  String name = 'Test Show',
  String nameCn = '测试作品',
}) => <String, Object?>{
  'id': id,
  'type': 2,
  'name': name,
  'name_cn': nameCn,
  'eps': 2,
  'images': <String, Object?>{'common': 'https://lain.bgm.tv/cover/$id.jpg'},
};

MockClient _mockClient(List<String> requests) => MockClient((request) async {
  requests.add('${request.method} ${request.url.path}?${request.url.query}');
  if (request.url.path == '/v0/search/subjects') {
    return _json(<String, Object?>{
      'data': <Object?>[_subjectJson(8)],
      'total': 1,
    });
  }
  if (request.url.path == '/v0/episodes') {
    return _json(<String, Object?>{
      'total': 2,
      'data': <Object?>[
        <String, Object?>{
          'id': 801,
          'type': 0,
          'sort': 1,
          'name': 'Ep1',
          'name_cn': '第一话',
        },
        <String, Object?>{
          'id': 802,
          'type': 0,
          'sort': 2,
          'name': 'Episode 2',
          'name_cn': '第二话',
        },
      ],
    });
  }
  if (request.url.path.contains('calendar')) {
    return _json(<Object?>[]);
  }
  return http.Response('not found', 404);
});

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
  }) async {
    final now = DateTime.now().toUtc();
    final existing = favorites[workId];
    favorites[workId] = StreamFavorite(
      favoriteId: existing?.favoriteId ?? 'fav_${workId.replaceAll(':', '_')}',
      workId: workId,
      label: label,
      payload: payload,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
  }

  @override
  Future<void> removeFavorite(String workId) async {
    favorites.remove(workId);
  }

  @override
  Future<String?> readRuleSnapshot() async => ruleSnapshot;

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    ruleSnapshot = rawJson;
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
      'url': '$base/chapters{detailPath}',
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

void main() {
  late Directory root;
  late VelaDataDir data;
  late SqliteLibraryRepository repo;
  late _MemoryWorkspaceStore memoryStore;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-stream-ws-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    memoryStore = _MemoryWorkspaceStore();
  });

  tearDown(() async {
    await repo.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<StreamRuleBindingSnapshot> latestRuleSnapshot() async =>
      StreamRuleBindingSnapshot.parseSnapshot(memoryStore.ruleSnapshot);

  Future<List<String>> snapshotIds() async {
    final snapshot = await latestRuleSnapshot();
    return <String>[
      for (final rule in snapshot.rules) rule.document.id,
    ];
  }

  Future<String?> snapshotDescription(String ruleId) async {
    final snapshot = await latestRuleSnapshot();
    for (final rule in snapshot.rules) {
      if (rule.document.id == ruleId) {
        return rule.document.payload['description'] as String?;
      }
    }
    return null;
  }

  Future<bool> snapshotEnabled(String ruleId) async {
    final snapshot = await latestRuleSnapshot();
    for (final rule in snapshot.rules) {
      if (rule.document.id == ruleId) return rule.enabled;
    }
    return false;
  }

  test(
    'SqliteStreamWorkspaceStore persists favorites and rule snapshots across reopen',
    () async {
      final store = SqliteStreamWorkspaceStore(() async => repo);
      await store.addFavorite(
        workId: 'bangumi:8',
        label: '测试作品',
        payload: <String, Object?>{
          'bangumiId': 8,
          'name': 'Test Show',
          'nameCn': '测试作品',
        },
      );
      final favorites = await store.listFavorites();
      expect(favorites.single.workId, 'bangumi:8');
      expect(favorites.single.label, '测试作品');
      expect(await store.readRuleSnapshot(), isNull);

      final controller = StreamRuleBindingController(
        readSnapshot: store.readRuleSnapshot,
        writeSnapshot: store.writeRuleSnapshot,
      );
      await controller.initialize();
      final payload = _rulePayload('rule_a')..['useWebview'] = false;
      controller.previewImport(<String>[jsonEncode(payload)]);
      expect(await controller.confirmImport(), isTrue);
      expect(controller.snapshot.rules.single.document.id, 'rule_a');
      controller.dispose();

      final raw = await store.readRuleSnapshot();
      expect(raw, isNotNull);
      final saved = await repo.latestStreamRuleSnapshot(
        kStreamWorkspaceRuleScopeKey,
      );
      expect(saved, isNotNull);
      expect(saved!.rules['schema'], streamRuleBindingSnapshotSchema);

      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      final reopened = SqliteStreamWorkspaceStore(() async => repo);
      expect((await reopened.listFavorites()).single.label, '测试作品');
      final reopenedController = StreamRuleBindingController(
        readSnapshot: reopened.readRuleSnapshot,
        writeSnapshot: reopened.writeRuleSnapshot,
      );
      await reopenedController.initialize();
      expect(reopenedController.snapshot.rules.single.document.id, 'rule_a');
      reopenedController.dispose();
      await reopened.removeFavorite('bangumi:8');
      expect(await reopened.listFavorites(), isEmpty);
    },
  );

  testWidgets('embedded repository keeps a single controlled tab strip', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_host(StreamWorkspace(
      initialDestination: StreamWorkspaceDestination.rules,
      workspaceStore: memoryStore,
    )));
    await _pumpAsync(tester);
    for (final tab in ['discover', 'installed', 'manage', 'installed']) {
      final chip = find.byKey(ValueKey('stream-sources-tab-$tab'));
      await _tapVisible(tester, chip);
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(find.byKey(ValueKey('repository-tab-$tab')), findsNothing);
      if (tab == 'installed') {
        expect(find.text('一键本地测活'), findsOneWidget);
        expect(find.byKey(const ValueKey('repository-installed-empty')), findsOneWidget);
      }
    }
  });

  for (final id in [0, 876]) {
    testWidgets('detail retains metadata and source search without catalog ($id)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = StreamWorkspaceController()
        ..openSubject(BangumiSubjectCandidate(id: id, name: 'Offline', nameCn: '离线作品',
            coverUrl: 'https://example.test/poster.jpg'));
      await tester.pumpWidget(_host(StreamWorkspace(
        controller: controller,
        workspaceStore: memoryStore,
        storeFactory: () => BangumiDiscoveryStore(client: HttpBangumiSearchClient(
          client: MockClient((_) async => http.Response('offline', 503)),
        )),
      )));
      await _pumpAsync(tester);
      final model = tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model;
      expect(model.isLoading, isFalse);
      expect(model.title, '离线作品');
      expect(model.posterUrl, 'https://example.test/poster.jpg');
      expect(model.workId, isNot('bangumi:0'));
      expect(find.byKey(const ValueKey('work-detail-open-source-probe')), findsOneWidget);
      if (id > 0) expect(model.failureMessage, isNotNull);
    });
  }

  testWidgets('HomeLandingSlot renders cleanly without floating StreamHomeEntry pill', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final appearance = ValueNotifier(AppearancePreferences.defaults);
    addTearDown(appearance.dispose);
    final thumbnails = ValueNotifier<Map<String, File>>(const {});
    addTearDown(thumbnails.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: _tokens,
          child: Scaffold(
            body: HomeLandingSlot(
              controller: controller,
              appearance: appearance,
              thumbnails: thumbnails,
              brandMarkKey: GlobalKey(),
              hideBrandMark: false,
              onOpenControlCenter: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('home-stream-discovery-entry')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('home-stream-sources-entry')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('home-stream-hint')),
      findsNothing,
    );
  });

  testWidgets(
    'WorkspaceSourcesView exposes the online rules repository fallback entry',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var opened = 0;
      await tester.pumpWidget(
        _host(
          WorkspaceSourcesView(
            endpoints: const <WorkspaceSourceEndpointModel>[],
            selectedEndpointId: null,
            onSelectEndpoint: (_) {},
            onOpenOnlineSources: () => opened++,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(
          const ValueKey<String>('workspace-sources-online-rules-entry'),
        ),
        findsOneWidget,
      );
      expect(find.text('在线播放来源 / 规则仓库'), findsOneWidget);
      expect(find.textContaining('HTTPS'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('workspace-sources-online-rules-open'),
        ),
      );
      expect(opened, 1);
    },
  );

  testWidgets(
    'home entry routes discovery and rules; rules-only does not create discovery store',
    (tester) async {      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var discoveryTaps = 0;
      var sourceTaps = 0;
      var closed = 0;
      var storeCreated = 0;

      await tester.pumpWidget(
        _host(
          StreamHomeEntry(
            onOpenDiscovery: () => discoveryTaps++,
            onOpenSources: () => sourceTaps++,
          ),
        ),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('home-stream-discovery-entry')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('home-stream-sources-entry')),
      );
      expect(discoveryTaps, 1);
      expect(sourceTaps, 1);

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () => closed++,
            workspaceStore: memoryStore,
            storeFactory: () {
              storeCreated++;
              return BangumiDiscoveryStore(
                client: HttpBangumiSearchClient(
                  client: _mockClient(<String>[]),
                ),
              );
            },
          ),
        ),
      );
      await _pumpAsync(tester);
      expect(storeCreated, 0);
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-rules')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('stream-rule-empty-guide')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('stream-workspace-back-rules')),
      );
      await tester.pump();
      expect(closed, 1);
    },
  );

  testWidgets(
    'discovery opens work detail without sources, returns to same context and persists favorites',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final requests = <String>[];
      var closed = 0;

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () => closed++,
            workspaceStore: memoryStore,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(requests)),
            ),
          ),
        ),
      );
      await _pumpAsync(tester);
      expect(
        requests.where((r) => r.contains('/v0/search/subjects')).length,
        1,
      );
      expect(requests.where((r) => r.contains('/v0/episodes')), isEmpty);
      expect(
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('stream-discovery-no-sources-banner')),
        findsOneWidget,
      );

      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-favorite-currentSeason-8'),
        ),
      );
      final favorite = memoryStore.favorites['bangumi:8'];
      expect(favorite, isNotNull);
      expect(favorite!.label, '测试作品');
      expect(favorite.payload['bangumiId'], 8);

      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      expect(requests.where((r) => r.contains('/v0/episodes')).length, 1);
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-back-work')),
        findsOneWidget,
      );
      expect(
        tester.widget<WorkDetailView>(find.byType(WorkDetailView)).model.posterUrl,
        'https://lain.bgm.tv/cover/8.jpg',
      );
      expect(find.text('测试作品'), findsWidgets);
      expect(
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('暂无播放来源'), findsWidgets);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-favorite')),
      );
      expect(memoryStore.favorites['bangumi:8'], isNull);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-workspace-back-work')),
      );
      expect(
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
        findsOneWidget,
      );
      expect(
        requests.where((r) => r.contains('/v0/search/subjects')).length,
        1,
      );

      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-favorite-currentSeason-8'),
        ),
      );
      expect(memoryStore.favorites['bangumi:8'], isNotNull);

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            key: const ValueKey<String>('reopened-discovery'),
            onClose: () => closed++,
            workspaceStore: memoryStore,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(
                client: _mockClient(<String>[]),
              ),
            ),
          ),
        ),
      );
      await _pumpAsync(tester);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-discovery-tab-favorites')),
      );
      expect(
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-favorites-8'),
        ),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-discovery-back')),
      );
      expect(closed, 1);
    },
  );

  testWidgets(
    'rules manager previews, persists, toggles, reorders, rolls back and reloads locally',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var storeCreated = 0;
      var payloads = <String>[
        jsonEncode(<Object?>[
          _rulePayload('rule_a'),
          _rulePayload('rule_b', name: '规则乙', host: 'beta'),
        ]),
      ];

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            workspaceStore: memoryStore,
            pickRuleJsonFiles: () async => payloads,
            storeFactory: () {
              storeCreated++;
              return BangumiDiscoveryStore(
                client: HttpBangumiSearchClient(
                  client: _mockClient(<String>[]),
                ),
              );
            },
          ),
        ),
      );
      await _pumpAsync(tester);
      expect(storeCreated, 0);

      final pickButton = find.byKey(
        const ValueKey<String>('stream-rule-pick-json'),
      );
      await _tapVisible(tester, pickButton);
      expect(find.text('新增 2'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
      );
      expect(await snapshotIds(), <String>['rule_a', 'rule_b']);
      expect(
        find.byKey(const ValueKey<String>('stream-rule-row-rule_a')),
        findsOneWidget,
      );

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-toggle-rule_a')),
      );
      expect(await snapshotEnabled('rule_a'), isTrue);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-move-up-rule_b')),
      );
      expect(await snapshotIds(), <String>['rule_b', 'rule_a']);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-auto-source')),
      );
      expect((await latestRuleSnapshot()).autoSelectSource, isFalse);

      payloads = <String>[
        jsonEncode(_rulePayload('rule_a', description: '更新描述')),
      ];
      await _tapVisible(tester, pickButton);
      expect(find.text('冲突 1'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
      );
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-rule-confirm-conflict-update'),
        ),
      );
      expect(await snapshotDescription('rule_a'), '更新描述');
      final rollbackButton = find.byKey(
        const ValueKey<String>('stream-rule-rollback-rule_a'),
      );
      expect(rollbackButton, findsOneWidget);
      await _tapVisible(tester, rollbackButton);
      expect(await snapshotDescription('rule_a'), '描述一');

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            key: const ValueKey<String>('reopened-rules'),
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            workspaceStore: memoryStore,
          ),
        ),
      );
      await _pumpAsync(tester);
      expect(
        find.byKey(const ValueKey<String>('stream-rule-row-rule_a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('stream-rule-row-rule_b')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Switch>(
              find.byKey(const ValueKey<String>('stream-rule-toggle-rule_a')),
            )
            .value,
        isTrue,
      );
      expect(
        tester
            .widget<Switch>(
              find.byKey(const ValueKey<String>('stream-rule-auto-source')),
            )
            .value,
        isFalse,
      );
    },
  );

  testWidgets(
    'work aliases prepend season-stripped base names before full titles with stable dedupe',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final ruleController = StreamRuleBindingController(
        readSnapshot: memoryStore.readRuleSnapshot,
        writeSnapshot: memoryStore.writeRuleSnapshot,
      );
      await ruleController.initialize();
      ruleController.previewImport(<String>[
        jsonEncode(_rulePayload('rule_alias')..['enabled'] = true),
      ]);
      expect(await ruleController.confirmImport(), isTrue);
      ruleController.dispose();
      final client = MockClient((request) async {
        if (request.url.path == '/v0/search/subjects') {
          return _json(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{
                'id': 8,
                'type': 2,
                'name': 'Star Ocean S2',
                'name_cn': '星海 第2季',
                'aliases': <Object?>[
                  '星海',
                  'Star Ocean Season 2',
                  '别名',
                  '银河 2nd Season',
                  'Ocean S3',
                ],
                'eps': 2,
                'images': <String, Object?>{
                  'common': 'https://lain.bgm.tv/cover/8.jpg',
                },
              },
            ],
            'total': 1,
          });
        }
        if (request.url.path == '/v0/episodes') {
          return _json(<String, Object?>{
            'total': 1,
            'data': <Object?>[
              <String, Object?>{
                'id': 801,
                'type': 0,
                'sort': 1,
                'name': 'Ep1',
                'name_cn': '第1集',
              },
            ],
          });
        }
        if (request.url.path.contains('calendar')) return _json(<Object?>[]);
        return http.Response('not found', 404);
      });
      StreamPlayIntent? captured;
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            workspaceStore: memoryStore,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: client),
            ),
            onPlayIntent: (intent) async {
              captured = intent;
            },
          ),
        ),
      );
      await _pumpAsync(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _pumpAsync(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
      );
      expect(captured, isNotNull);
      final query = captured!.chapters.single.query;
      expect(query.seasonNumber, 2);
      expect(query.aliases, <String>[
        '星海',
        'Star Ocean',
        '银河',
        'Ocean',
        '星海 第2季',
        'Star Ocean S2',
        'Star Ocean Season 2',
        '别名',
        '银河 2nd Season',
        'Ocean S3',
      ]);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  WorkPlaySourceViewData testSource() => WorkPlaySourceViewData(
    sourceId: 'stream-rule:rule_a:1',
    displayName: '规则甲',
    detailLabel: '在线播放',
    routes: const <WorkPlayRouteViewData>[
      WorkPlayRouteViewData(routeId: 'stream-auto', label: '自动线路'),
    ],
  );

  WorkDetailViewModel testDetail({
    required WorkResumeViewData resume,
  }) => WorkDetailViewModel(
    workId: 'bangumi:8',
    title: '测试作品',
    selectedSeasonKey: 'bangumi:8:season',
    selectedChapterKey: 'bangumi:8:ep:801',
    resume: resume,
    seasons: <WorkSeasonViewData>[
      WorkSeasonViewData(
        seasonKey: 'bangumi:8:season',
        label: '完整条目',
        chapters: <WorkChapterViewData>[
          WorkChapterViewData(
            chapterKey: 'bangumi:8:ep:801',
            title: '第1集',
            episodeNumber: 1,
            sources: <WorkPlaySourceViewData>[testSource()],
          ),
          WorkChapterViewData(
            chapterKey: 'bangumi:8:ep:802',
            title: '第2集',
            episodeNumber: 2,
            progress: 0.5,
            sources: <WorkPlaySourceViewData>[testSource()],
          ),
        ],
      ),
    ],
  );

  testWidgets(
    'WorkDetailView maps continue, start-over and nearby reasons with chapter and positions',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final requests = <WorkPlayRequest>[];
      await tester.pumpWidget(
        _host(
          WorkDetailView(
            model: testDetail(
              resume: const WorkResumeViewData(
                chapterKey: 'bangumi:8:ep:802',
                positionMs: 42000,
                durationMs: 85000,
                knownCut: true,
              ),
            ),
            onPlayChapter: requests.add,
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('继续播放'), findsOneWidget);
      expect(
        find.byKey(
          const ValueKey<String>(
            'work-detail-chapter-progress-bangumi:8:ep:802',
          ),
        ),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-continue')),
      );
      expect(requests, hasLength(1));
      expect(requests.last.reason, WorkPlayReason.continueWatching);
      expect(requests.last.chapterKey, 'bangumi:8:ep:802');
      expect(requests.last.startPositionMs, 42000);
      await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-start-over')),
      );
      expect(requests, hasLength(2));
      expect(requests.last.reason, WorkPlayReason.startFromBeginning);
      expect(requests.last.chapterKey, 'bangumi:8:ep:802');
      expect(requests.last.startPositionMs, 0);

      final nearbyRequests = <WorkPlayRequest>[];
      await tester.pumpWidget(
        _host(
          WorkDetailView(
            model: testDetail(
              resume: const WorkResumeViewData(
                chapterKey: 'bangumi:8:ep:802',
                positionMs: 42000,
                durationMs: 85000,
                knownCut: false,
                nearbyPositionMs: 20000,
              ),
            ),
            onPlayChapter: nearbyRequests.add,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('完整条目'), findsNothing);
      expect(find.text('从 00:20 附近继续'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('work-detail-hero-actions')),
          matching: find.byKey(const ValueKey('work-detail-nearby')),
        ),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-nearby')),
      );
      expect(nearbyRequests, hasLength(1));
      expect(nearbyRequests.single.reason, WorkPlayReason.explicitNearby);
      expect(nearbyRequests.single.chapterKey, 'bangumi:8:ep:802');
      expect(nearbyRequests.single.startPositionMs, 20000);
    },
  );

  testWidgets(
    'WorkspaceLibraryView exposes package review entry for selected series',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final now = DateTime.utc(2026, 12, 17, 12);
      final action = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: 'local-8',
        episodes: <LibraryEpisodeRecord>[
          LibraryEpisodeRecord(
            seriesCanonicalId: 'local-8',
            episodeKey: 'ep-1',
            episodeNumber: 1,
            title: '第一话',
            updatedAt: now,
          ),
        ],
        sources: <SourceItemRef>[
          SourceItemRef(
            endpointId: 'ep-local',
            providerItemId: 'local-ep1',
            kind: MediaSourceKind.localFile,
            seriesCanonicalId: 'local-8',
            episodeKey: 'ep-1',
          ),
        ],
        selection: SourceSelectionPolicy(
          identity: IdentityResolutionEngine(const <IdentityOverride>[]),
        ),
      );
      final items = <WorkspaceSeriesCardModel>[
        WorkspaceSeriesCardModel(
          canonicalId: 'local-8',
          title: 'Target Work',
          episodeCount: 2,
          action: action,
          protocols: const <MediaSourceProtocol>{
            MediaSourceProtocol.localDirectory,
          },
        ),
      ];
      final reviewed = <WorkspaceSeriesCardModel>[];
      await tester.pumpWidget(
        _host(
          WorkspaceLibraryView(
            items: items,
            hasNetworkSources: false,
            activeFilter: WorkspaceSourceFilter.all,
            onFilterChanged: (_) {},
            sort: WorkspaceLibrarySort.title,
            onSortChanged: (_) {},
            viewMode: WorkspaceLibraryViewMode.grid,
            onViewModeChanged: (_) {},
            onPlaySeries: (_) {},
            onOpenDrawer: (_) {},
            onPackageReview: reviewed.add,
          ),
        ),
      );
      await tester.pump();
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('workspace-library-package-review'),
        ),
      );
      expect(reviewed, hasLength(1));
      expect(reviewed.single.canonicalId, 'local-8');
    },
  );

  test('season inference prefers chapter season and parses alternate forms', () {
    expect(parseStreamSeasonText('星海 2期 无修版 2026'), 2);
    expect(parseStreamSeasonText('Star Ocean II'), 2);
    expect(parseStreamSeasonText('Star Ocean Ⅱ'), 2);
    expect(parseStreamSeasonText('Star Ocean Part 2'), 2);
    expect(parseStreamSeasonText('星海 第2季'), 2);
    const subject = BangumiSubjectCandidate(
      id: 8,
      name: 'Star Ocean II',
      nameCn: '星海 II',
    );
    final chapterS1 = WorkChapterViewData(
      chapterKey: 'bangumi:8:ep:1',
      title: '第1话',
      episodeNumber: 1,
    );
    final chapterS2 = WorkChapterViewData(
      chapterKey: 'bangumi:8:ep:2',
      title: '第1话',
      episodeNumber: 1,
    );
    final model = WorkDetailViewModel(
      workId: 'bangumi:8',
      title: '星海 II',
      selectedSeasonKey: 'bangumi:8:season:1',
      seasons: <WorkSeasonViewData>[
        WorkSeasonViewData(
          seasonKey: 'bangumi:8:season:1',
          label: '第1季',
          chapters: <WorkChapterViewData>[chapterS1],
        ),
        WorkSeasonViewData(
          seasonKey: 'bangumi:8:season:2',
          label: '第2季',
          chapters: <WorkChapterViewData>[chapterS2],
        ),
      ],
    );
    expect(inferStreamSeason(subject, model, chapter: chapterS1), 1);
    expect(inferStreamSeason(subject, model, chapter: chapterS2), 2);
    expect(inferStreamSeason(subject, model), 2);
  });

  test('complete-entry season infers sequel from absolute episode numbering', () {
    final subject = BangumiSubjectCandidate(
      id: 400602,
      type: 2,
      name: 'Sousou no Frieren',
      nameCn: '',
    );
    final chapter = WorkChapterViewData(
      chapterKey: 'bangumi:400602:ep:2901',
      title: '第29集',
      episodeNumber: 29,
      seasonEpisodeNumber: 1,
    );
    final model = WorkDetailViewModel(
      workId: 'bangumi:400602',
      title: subject.nameCn.trim().isNotEmpty ? subject.nameCn : subject.name,
      seasons: <WorkSeasonViewData>[
        WorkSeasonViewData(
          seasonKey: 'bangumi:400602:season',
          label: '完整条目',
          chapters: <WorkChapterViewData>[chapter],
        ),
      ],
    );
    expect(inferStreamSeason(subject, model, chapter: chapter), 2);
  });

  testWidgets(
    'sequel chapter queries carry season-relative episode numbers from the catalog',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final ruleController = StreamRuleBindingController(
        readSnapshot: memoryStore.readRuleSnapshot,
        writeSnapshot: memoryStore.writeRuleSnapshot,
      );
      await ruleController.initialize();
      ruleController.previewImport(<String>[
        jsonEncode(_rulePayload('rule_alias')..['enabled'] = true),
      ]);
      expect(await ruleController.confirmImport(), isTrue);
      ruleController.dispose();
      final client = MockClient((request) async {
        if (request.url.path == '/v0/search/subjects') {
          return _json(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{
                'id': 8,
                'type': 2,
                'name': 'Frieren S2',
                'name_cn': '芙莉莲 第二季',
                'eps': 10,
                'images': <String, Object?>{
                  'common': 'https://lain.bgm.tv/cover/8.jpg',
                },
              },
            ],
            'total': 1,
          });
        }
        if (request.url.path == '/v0/episodes') {
          return _json(<String, Object?>{
            'total': 10,
            'data': <Object?>[
              for (var index = 0; index < 10; index++)
                <String, Object?>{
                  'id': 2901 + index,
                  'type': 0,
                  'sort': 29 + index,
                  'name': 'Ep${29 + index}',
                  'name_cn': '第${29 + index}集',
                },
            ],
          });
        }
        if (request.url.path.contains('calendar')) return _json(<Object?>[]);
        return http.Response('not found', 404);
      });
      StreamPlayIntent? captured;
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            workspaceStore: memoryStore,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: client),
            ),
            onPlayIntent: (intent) async {
              captured = intent;
            },
          ),
        ),
      );
      await _pumpAsync(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _pumpAsync(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:2901'),
        ),
      );
      expect(captured, isNotNull);
      final first = captured!.chapters.firstWhere(
        (chapter) => chapter.episode.episodeKey == 'bangumi:8:ep:2901',
      );
      expect(first.query.seasonNumber, 2);
      expect(first.query.episodeNumber, 29);
      expect(first.query.seasonEpisodeNumber, 1);
      final second = captured!.chapters.firstWhere(
        (chapter) => chapter.episode.episodeKey == 'bangumi:8:ep:2902',
      );
      expect(second.query.episodeNumber, 30);
      expect(second.query.seasonEpisodeNumber, 2);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  WorkDetailViewModel detailFixture({
    WorkResumeViewData resume = const WorkResumeViewData(),
    bool isLoading = false,
    String? loadingStageLabel,
    String? failureMessage,
    BangumiSubjectRating? rating,
  }) => WorkDetailViewModel(
    workId: 'bangumi:8',
    title: 'Test Show',
    resume: resume,
    isLoading: isLoading,
    loadingStageLabel: loadingStageLabel,
    failureMessage: failureMessage,
    subjectDetail: rating == null
        ? null
        : BangumiSubjectDetail(subjectId: 8, rating: rating),
    seasons: <WorkSeasonViewData>[
      WorkSeasonViewData(
        seasonKey: 'bangumi:8:s1',
        label: '第 1 季',
        chapters: <WorkChapterViewData>[
          WorkChapterViewData(
            chapterKey: 'bangumi:8:ep:801',
            episodeNumber: 1,
            title: '第一话',
            sources: const <WorkPlaySourceViewData>[
              WorkPlaySourceViewData(
                sourceId: 'local',
                displayName: 'Local',
                isLocal: true,
              ),
            ],
          ),
        ],
      ),
    ],
  );

  testWidgets(
    'hero actions place nearby resume last in inline and narrow layouts without shifting peers',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final baseKeys = <String>[
        'work-detail-continue',
        'work-detail-favorite',
        'work-detail-open-source-probe',
        'work-detail-hero-overflow',
      ];
      Widget wrap(WorkResumeViewData resume) => _host(
        WorkDetailView(
          model: detailFixture(resume: resume),
          onPlayChapter: (_) {},
          onFavoriteChanged: (_) {},
          onOpenSourceProbeSheet: () {},
        ),
      );

      // Wide inline layout without nearby button.
      await tester.pumpWidget(wrap(const WorkResumeViewData()));
      await tester.pump();
      expect(find.byKey(const ValueKey('work-detail-nearby')), findsNothing);
      final baseLefts = <String, double>{
        for (final k in baseKeys)
          k: tester.getTopLeft(find.byKey(ValueKey(k))).dx,
      };
      for (var i = 1; i < baseKeys.length; i++) {
        expect(
          baseLefts[baseKeys[i]]!,
          greaterThan(baseLefts[baseKeys[i - 1]]!),
        );
      }

      // Wide inline layout with nearby button: order is fixed, peers do not shift, nearby is far right.
      await tester.pumpWidget(
        wrap(
          const WorkResumeViewData(
            chapterKey: 'bangumi:8:ep:801',
            positionMs: 60000,
            durationMs: 1440000,
            knownCut: false,
            nearbyPositionMs: 30000,
          ),
        ),
      );
      await tester.pump();
      final actions = find.byKey(const ValueKey('work-detail-hero-actions'));
      final nearby = find.byKey(const ValueKey('work-detail-nearby'));
      expect(find.descendant(of: actions, matching: nearby), findsOneWidget);
      for (final k in baseKeys) {
        expect(
          tester.getTopLeft(find.byKey(ValueKey(k))).dx,
          baseLefts[k],
          reason: '$k must not shift when nearby button appears',
        );
      }
      expect(
        tester.getTopLeft(nearby).dx,
        greaterThan(
          tester
              .getTopLeft(find.byKey(const ValueKey('work-detail-hero-overflow')))
              .dx,
        ),
      );

      // Narrow fallback layout (< 720px): continue -> (favorite, probe, overflow) -> nearby.
      await tester.binding.setSurfaceSize(const Size(600, 900));
      await tester.pump();
      expect(actions, findsNothing);
      final continueBottom = tester
          .getBottomLeft(find.byKey(const ValueKey('work-detail-continue')))
          .dy;
      final rowTop = tester
          .getTopLeft(find.byKey(const ValueKey('work-detail-favorite')))
          .dy;
      final rowBottom = tester
          .getBottomLeft(find.byKey(const ValueKey('work-detail-hero-overflow')))
          .dy;
      final nearbyTop = tester.getTopLeft(nearby).dy;
      expect(rowTop, greaterThanOrEqualTo(continueBottom));
      expect(nearbyTop, greaterThanOrEqualTo(rowBottom));
    },
  );

  testWidgets(
    'nearby resume button applies exact raw-ms threshold across duration boundaries',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final cases = <(int? durationMs, int nearbyMs, bool expectedVisible)>[
        // 90 s -> threshold 1800 ms
        (90000, 1799, false),
        (90000, 1800, true),
        // 5 min -> threshold 6000 ms
        (300000, 5999, false),
        (300000, 6000, true),
        // 24 min -> threshold 28800 ms
        (1440000, 2000, false),
        (1440000, 28799, false),
        (1440000, 28800, true),
        // 25 min -> capped at 30000 ms
        (1500000, 29999, false),
        (1500000, 30000, true),
        // 45 min -> capped at 30000 ms
        (2700000, 29999, false),
        (2700000, 30000, true),
        // null / <= 0 -> 30000 ms
        (null, 29999, false),
        (null, 30000, true),
        (0, 29999, false),
        (0, 30000, true),
        (-1000, 29999, false),
        (-1000, 30000, true),
        // non-integer 2%: ceil(100001 * 0.02) = ceil(2000.02) = 2001 ms
        (100001, 2000, false),
        (100001, 2001, true),
      ];

      for (final (durationMs, nearbyMs, expectedVisible) in cases) {
        await tester.pumpWidget(
          _host(
            WorkDetailView(
              model: detailFixture(
                resume: WorkResumeViewData(
                  chapterKey: 'bangumi:8:ep:801',
                  positionMs: 60000,
                  durationMs: durationMs,
                  knownCut: false,
                  nearbyPositionMs: nearbyMs,
                ),
              ),
              onPlayChapter: (_) {},
            ),
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('work-detail-nearby')),
          expectedVisible ? findsOneWidget : findsNothing,
          reason:
              'durationMs=$durationMs nearbyMs=$nearbyMs should be ${expectedVisible ? "visible" : "hidden"}',
        );
      }
    },
  );

  testWidgets(
    'work detail removes three tooltip groups while keeping semantics and interactions',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final semantics = tester.ensureSemantics();
      try {
        var cancelCount = 0;
        var retryCount = 0;
        await tester.pumpWidget(
          _host(
            WorkDetailView(
              model: detailFixture(
                isLoading: true,
                loadingStageLabel: '正在整理章节与播放来源…',
                rating: const BangumiSubjectRating(
                  score: 8.5,
                  total: 100,
                  counts: <int, int>{8: 50, 9: 50},
                ),
              ),
              onCancelLoading: () => cancelCount++,
              onRetryLoading: () => retryCount++,
            ),
          ),
        );
        await tester.pump();

        // 05-02: grid/list view toggles have no tooltip, keep semanticLabel & selection.
        expect(find.byTooltip('网格视图'), findsNothing);
        expect(find.byTooltip('列表视图'), findsNothing);
        expect(find.bySemanticsLabel('网格视图'), findsOneWidget);
        expect(find.bySemanticsLabel('列表视图'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-detail-view-list')));
        await tester.pump();
        expect(
          tester
              .widget<IconButton>(
                find.byKey(const ValueKey('work-detail-view-list')),
              )
              .isSelected,
          isTrue,
        );

        // 05-06: non-compact loading cancel button has no tooltip, keeps semanticLabel & action.
        expect(find.byTooltip('取消加载'), findsNothing);
        expect(find.bySemanticsLabel('取消加载'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('work-detail-cancel-loading')),
        );
        expect(cancelCount, 1);

        // 05-11: rating toggle has no tooltip in either state, keeps semanticLabel & action.
        expect(find.byTooltip('展开评分分布'), findsNothing);
        expect(find.byTooltip('收起评分分布'), findsNothing);
        expect(find.bySemanticsLabel('展开评分分布'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-detail-rating-toggle')));
        await tester.pump();
        expect(find.byTooltip('收起评分分布'), findsNothing);
        expect(find.bySemanticsLabel('收起评分分布'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('work-detail-rating-histogram')),
          findsOneWidget,
        );

        // Retry (non-loading) keeps its tooltip & action.
        await tester.pumpWidget(
          _host(
            WorkDetailView(
              model: WorkDetailViewModel(
                workId: 'bangumi:8',
                title: 'Test Show',
                failureMessage: '临时目录失败',
                seasons: <WorkSeasonViewData>[
                  WorkSeasonViewData(
                    seasonKey: 'bangumi:8:s1',
                    label: '第 1 季',
                    chapters: <WorkChapterViewData>[
                      WorkChapterViewData(
                        chapterKey: 'provisional:ep:1',
                        episodeNumber: 1,
                        title: '临时',
                      ),
                    ],
                  ),
                ],
              ),
              onRetryLoading: () => retryCount++,
            ),
          ),
        );
        await tester.pump();
        expect(find.byTooltip('重试'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-detail-retry')));
        expect(retryCount, 1);
      } finally {
        semantics.dispose();
      }
    },
  );
}
