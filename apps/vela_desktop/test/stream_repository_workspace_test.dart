import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/index.dart'
    show StreamSourceNetworkRoute, VelaNetworkSettingsStore;
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_repository_index.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/models.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository/view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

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

Map<String, Object?> _subjectJson(int id) => <String, Object?>{
  'id': id,
  'type': 2,
  'name': 'Test Show',
  'name_cn': '测试作品',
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

Map<String, Object?> _declarativeRule({
  required String id,
  required String name,
  String baseUrl = 'https://alpha.example.test',
  bool enabled = true,
}) =>
    <String, Object?>{
      'id': id,
      'name': name,
      'baseUrl': baseUrl,
      'description': 'local fixture',
      'enabled': enabled,
      'search': <String, Object?>{
        'url': '$baseUrl/search?q={keyword}',
        'list': "//li[@class='hit']",
        'name': ".//span[@class='name']/text()",
        'result': ".//a/@href",
      },
      'detail': <String, Object?>{
        'url': '$baseUrl/detail{detailPath}',
        'name': '//h1/text()',
      },
      'chapter': <String, Object?>{
        'url': '$baseUrl/chapters{detailPath}',
        'list': "//ul[@id='chapters']/li",
        'name': './/a/text()',
        'result': './/a/@href',
      },
      'play': <String, Object?>{
        'url': '$baseUrl/play{chapterPath}',
        'list': '//source',
        'name': './@label',
        'result': './@src',
      },
    };

Map<String, Object?> _k1RuleJson(
  String name, {
  String version = '1',
}) =>
    <String, Object?>{
      'name': name,
      'version': version,
      'api': '10',
      'type': 'anime',
      'baseURL': 'https://$name.example.invalid/',
      'enabled': true,
      'muliSources': true,
      'useWebview': false,
      'useNativePlayer': true,
      'searchURL': 'https://$name.example.invalid/find?q=@keyword',
      'searchList': '//article',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//section',
      'chapterResult': '//a',
      'userAgent': '',
    };

const String _repoBase = 'https://repo-a.example.invalid/rules/';

final class _RepoFetcher implements StreamRepositoryFetcher {
  _RepoFetcher(this.routes);

  int? status = 404;

  final Map<String, String> routes;
  final List<Uri> requests = <Uri>[];

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    requests.add(uri);
    final body = routes[uri.toString()];
    if (body == null) {
      if (status == null) throw TimeoutException('fixture');
      return StreamRepositoryFetchResponse.failure(
        'httpError',
        'not found',
        statusCode: status,
      );
    }
    return StreamRepositoryFetchResponse.success(
      statusCode: 200,
      headers: const <String, String>{'content-type': 'application/json'},
      bodyBytes: utf8.encode(body),
      uri: uri,
    );
  }
}

StreamRuleBindingSnapshot _legacyRuleSnapshot({
  required String ruleId,
  String name = '规则甲',
}) {
  final entry = const StreamRuleImporter()
      .importPayload(
        _declarativeRule(id: ruleId, name: name),
      )
      .entries
      .single;
  expect(entry.disposition, StreamRuleImportDisposition.added);
  expect(entry.rule, isNotNull);
  expect(entry.compiled, isNotNull);
  return StreamRuleBindingSnapshot(
    rules: <StreamRuleStoredRule>[
      StreamRuleStoredRule(
        document: entry.rule!,
        enabled: true,
        compiled: entry.compiled!,
      ),
    ],
  );
}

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

Future<void> _seedLocalSource(
  SqliteLibraryRepository repo,
  Directory root, {
  int subjectId = 8,
}) async {
  final now = DateTime.utc(2020, 1, 1);
  const endpointId = 'ep-local';
  final seriesId = 'local-$subjectId';
  await repo.catalogTransaction((tx) async {
    await tx.putEndpoint(
      MediaSourceEndpoint(
        endpointId: endpointId,
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: '本地目录',
        baseUri: Uri.directory('${root.path}/media/local'),
        enabled: true,
      ),
    );
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: seriesId,
        displayTitle: '本地作品',
        externalIds: <String, String>{'bangumi': '$subjectId'},
        createdAt: now,
        updatedAt: now,
      ),
    );
  });
  final ref = SourceItemRef(
    endpointId: endpointId,
    providerItemId: 'local-ep1',
    kind: MediaSourceKind.localFile,
    locator: '${root.path}/media/local/ep1.mkv',
    seriesCanonicalId: seriesId,
    episodeKey: 's01e01',
  );
  await repo.catalogTransaction((tx) async {
    await tx.applyScanBatch(
      LibraryScanBatch(
        endpointId: endpointId,
        scanSessionId: 'scan-local-1',
        items: <LibraryScanItem>[
          (
            item: ref,
            facts: SourceItemFacts(
              sourceKey: ref.key,
              availability: SourceItemAvailability.available,
              container: 'mkv',
              directPlay: true,
              seasonNumber: 1,
              episodeNumber: 1,
            ),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: seriesId,
              episodeKey: 's01e01',
              title: '本地第一话',
              seasonNumber: 1,
              episodeNumber: 1,
              durationMs: 1440000,
            ),
          ),
        ],
      ),
    );
  });
}

Future<void> _pumpUi(WidgetTester tester) async {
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
  await _pumpUi(tester);
}

Future<void> _flushRepo(
  WidgetTester tester,
  SqliteLibraryRepository repo,
) async {
  await tester.runAsync(() async {
    await repo.flush();
  });
}

void main() {
  test('repository default transport uses strict address policy', () {
    final transport = StreamRepositoryBindingView.defaultTransportForHost(
      'rules.example.invalid',
    );
    addTearDown(transport.close);
    expect(transport.allowedHosts, <String>{'rules.example.invalid'});
    expect(transport.addressPolicy.allowTunFakeIp, isFalse);
    expect(transport.addressPolicy.useSystemProxy, isFalse);
    expect(transport.addressPolicy.isLoopbackTest, isFalse);
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late VelaDataDir data;
  late SqliteLibraryRepository repo;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-src-ws-');
    data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
  });

  tearDown(() async {
    await repo.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<StreamSourceSnapshotBinding> seedSnapshot({
    bool withSource = true,
    bool repositoryEnabled = true,
  }) async {
    final binding = StreamSourceSnapshotBinding(
      repositoryResolver: () async => repo,
      clock: () => DateTime.utc(2020, 1, 1, 12),
    );
    var collection = StreamSourceCollectionSnapshot.empty();
    collection = addSourceRepository(
      collection,
      repositoryId: 'repo-a',
      upstreamId: _repoBase,
      name: 'Repo A',
    );
    collection = addSourceCollection(
      collection,
      repositoryId: 'repo-a',
      collectionId: 'col-a',
      upstreamId: 'default',
      name: '默认集合',
    );
    if (withSource) {
      final entries = <Map<String, Object?>>[
        <String, Object?>{
          'name': 'DirectOne',
          'version': '1',
          'useNativePlayer': true,
          'antiCrawlerEnabled': false,
          'author': 'fixture',
          'lastUpdate': '2026-01-01',
        },
      ];
      final fetcher = _RepoFetcher(<String, String>{
        '${_repoBase}index.json': jsonEncode(entries),
        '${_repoBase}DirectOne.json': jsonEncode(_k1RuleJson('DirectOne')),
      });
      final client = StreamRepositoryClient(fetcher: fetcher);
      final index = await client.loadIndex(_repoBase);
      final bodies = <String, String>{
        'DirectOne.json': jsonEncode(_k1RuleJson('DirectOne')),
      };
      final preview = previewSourceUpdates(
        collection,
        repositoryId: 'repo-a',
        collectionId: 'col-a',
        index: index,
        ruleJsonByFile: bodies,
      );
      final applied = applySourceUpdate(
        collection,
        createSourceUpdateTicket(
          preview,
          selectedKeys: preview.applicableKeys,
          now: DateTime.utc(2020, 1, 1, 12),
          ttl: const Duration(minutes: 10),
        ),
        index: index,
        ruleJsonByFile: bodies,
        now: DateTime.utc(2020, 1, 1, 12, 0, 30),
      );
      expect(applied.applied, isTrue, reason: applied.message);
      collection = applied.snapshot;
    }
    if (!repositoryEnabled) {
      collection = setRepositoryEnabled(collection, 'repo-a', false);
    }
    final preview = binding.previewFrom(
      null,
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: collection,
      ),
    );
    final saved = await binding.confirm(preview);
    expect(saved.outcome, StreamRuleSnapshotSaveOutcome.added);
    return binding;
  }

  test(
    'SqliteStreamWorkspaceStore keeps source collections across legacy U2 rule writes',
    () async {
      await seedSnapshot();
      final store = SqliteStreamWorkspaceStore(() async => repo);
      final raw = await store.readRuleSnapshot();
      expect(raw, isNotNull);
      final before = StreamSourceSnapshotCodec.decode(raw);
      expect(before.collection.repositories, hasLength(1));
      expect(
        before.collection.repositories.single.collections.single.items,
        hasLength(1),
      );

      final legacy = _legacyRuleSnapshot(ruleId: 'rule_legacy');
      expect(await store.writeRuleSnapshot(legacy.toJsonString()), isTrue);

      final latest = await repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      expect(latest, isNotNull);
      final after = StreamSourceSnapshotCodec.decodeMap(latest!.rules);
      expect(after.collection.repositories, hasLength(1));
      expect(
        after.collection.repositories.single.collections.single.items,
        hasLength(1),
      );
      expect(
        after.ruleBinding.rules.map((rule) => rule.document.id),
        contains('rule_legacy'),
      );
    },
  );

  test(
    'snapshot verified playback updates only the exact projected version and keeps the collection',
    () async {
      final binding = await seedSnapshot();
      final document = (await binding.read())!;
      final top = StreamRuleBindingSnapshot.parseSnapshot(
        StreamSourceSnapshotCodec.encode(document.aggregate),
      );
      final projected = top.rules.firstWhere(
        (StreamRuleStoredRule rule) => rule.document.name == 'DirectOne',
      );
      final ruleId = projected.document.id;
      final ruleVersion = projected.document.version;
      expect(ruleId, startsWith('srcp_'));

      expect(
        await binding.recordVerifiedPlayback(
          ruleId: ruleId,
          ruleVersion: 'wrong-version',
          playedAt: DateTime.utc(2020, 1, 1, 13),
        ),
        isFalse,
      );
      final afterWrong = StreamSourceSnapshotCodec.decodeMap(
        (await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey))!
            .rules,
      );
      expect(afterWrong.ruleBinding.recentPlayback[ruleId], isNull);
      expect(afterWrong.projectedRecentPlayback[ruleId], isNull);

      expect(
        await binding.recordVerifiedPlayback(
          ruleId: ruleId,
          ruleVersion: ruleVersion,
          playedAt: DateTime.utc(2020, 1, 1, 13),
        ),
        isTrue,
      );
      final afterRight = StreamSourceSnapshotCodec.decodeMap(
        (await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey))!
            .rules,
      );
      expect(
        afterRight.projectedRecentPlayback[ruleId]?[ruleVersion],
        isNotNull,
      );
      expect(afterRight.collection.repositories, hasLength(1));
      expect(
        afterRight.collection.repositories.single.collections.single.items,
        hasLength(1),
      );
    },
  );

  testWidgets(
    'workspace records verified playback for the exact projected version and keeps the collection',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      late StreamSourceSnapshotBinding binding;
      late StreamSourceSnapshotDocument document;
      await tester.runAsync(() async {
        binding = await seedSnapshot();
        document = (await binding.read())!;
      });
      final top = StreamRuleBindingSnapshot.parseSnapshot(
        StreamSourceSnapshotCodec.encode(document.aggregate),
      );
      final projected = top.rules.firstWhere(
        (StreamRuleStoredRule rule) => rule.document.name == 'DirectOne',
      );
      final ruleId = projected.document.id;
      final ruleVersion = projected.document.version;
      expect(ruleId, startsWith('srcp_'));

      final intents = <StreamPlayIntent>[];
      final requests = <String>[];
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            repositoryResolver: () async => repo,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(requests)),
            ),
            onPlayIntent: (intent) async => intents.add(intent),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
      );
      expect(intents, hasLength(1));
      final intent = intents.single;
      expect(
        intent.rules.map((rule) => rule.document.id),
        contains(ruleId),
      );
      final callback = intent.onVerifiedPlayback;
      expect(callback, isNotNull);
      final onVerified = callback!;

      await tester.runAsync(() async {
        await repo.flush();
        await onVerified(
          ruleId,
          'wrong-version',
          Uri.parse('https://video.example.invalid/out.mp4'),
        );
      });
      await tester.pump();
      final afterWrong = await tester.runAsync(() async {
        final latest = await repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        );
        return StreamSourceSnapshotCodec.decodeMap(latest!.rules);
      });
      expect(afterWrong!.ruleBinding.recentPlayback[ruleId], isNull);
      expect(afterWrong.projectedRecentPlayback[ruleId], isNull);

      await tester.runAsync(() async {
        await repo.flush();
        await onVerified(
          ruleId,
          ruleVersion,
          Uri.parse('https://video.example.invalid/out.mp4'),
        );
      });
      await tester.pump();
      final afterRight = await tester.runAsync(() async {
        final latest = await repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        );
        return StreamSourceSnapshotCodec.decodeMap(latest!.rules);
      });
      expect(
        afterRight!.projectedRecentPlayback[ruleId]?[ruleVersion],
        isNotNull,
      );
      expect(afterRight.collection.repositories, hasLength(1));
      expect(
        afterRight.collection.repositories.single.collections.single.items,
        hasLength(1),
      );
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'returning from local rule import during add-source flow never auto-plays',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _MemoryWorkspaceStore()
        ..ruleSnapshot = _legacyRuleSnapshot(
          ruleId: 'rule_existing',
          name: '已有规则',
        ).toJsonString();
      final requests = <String>[];
      final playIntents = <StreamPlayIntent>[];
      final payloads = <String>[
        jsonEncode(<Object?>[
          <String, Object?>{
            ..._declarativeRule(id: 'rule_added', name: '新增规则'),
          },
        ]),
      ];

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            workspaceStore: store,
            pickRuleJsonFiles: () async => payloads,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(requests)),
            ),
            onPlayIntent: (intent) async => playIntents.add(intent),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-add-source')),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-repository')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-local')),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-rules')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-pick-json')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-rule-confirm-import')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-workspace-back-rules')),
      );
      expect(playIntents, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-back-work')),
        findsOneWidget,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('home hint dismissal persists in shared snapshot and survives restart', () async {
    final binding = await seedSnapshot();
    expect(await readStreamHomeHintDismissed(binding), isFalse);
    expect(await persistStreamHomeHintDismissed(binding), isTrue);
    expect(await readStreamHomeHintDismissed(binding), isTrue);
    final document = await binding.read();
    expect(document, isNotNull);
    expect(
      document!.aggregate.collection.repositories.single.collections.single.items,
      hasLength(1),
    );

    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
    final restarted = StreamSourceSnapshotBinding(
      repositoryResolver: () async => repo,
    );
    expect(await readStreamHomeHintDismissed(restarted), isTrue);
    expect(
      (await restarted.read())!.aggregate.collection.repositories,
      hasLength(1),
    );
  });

  testWidgets('home hint is dismissible while manual entries stay available', (
    tester,
  ) async {
    var dismissed = false;
    var discoveryTaps = 0;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (context, setState) => StreamHomeEntry(
            onOpenDiscovery: () => discoveryTaps++,
            onOpenSources: () {},
            showHint: !dismissed,
            onDismissHint: () => setState(() => dismissed = true),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('home-stream-hint')), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('home-stream-hint-dismiss')),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('home-stream-hint')), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('home-stream-discovery-entry')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('home-stream-discovery-entry')),
    );
    expect(discoveryTaps, 1);
  });

  testWidgets(
    'settings and online entries expose source tabs with no default repositories or startup requests',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final fetcher = _RepoFetcher(<String, String>{});
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: fetcher,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(<String>[])),
            ),
          ),
        ),
      );
      await _pumpUi(tester);
      for (final tab in <String>['local', 'discover', 'installed', 'manage']) {
        expect(
          find.byKey(ValueKey<String>('stream-sources-tab-$tab')),
          findsOneWidget,
        );
      }
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-discover')),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-repository')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noConfiguration')),
        findsOneWidget,
      );
      expect(find.textContaining('尚未配置来源仓库'), findsWidgets);
      expect(fetcher.requests, isEmpty);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-installed')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-installed-empty')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-manage')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-add-card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-card-repo-a')),
        findsNothing,
      );
      expect(fetcher.requests, isEmpty);

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            key: const ValueKey<String>('online-entry'),
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: fetcher,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(<String>[])),
            ),
          ),
        ),
      );
      await _pumpUi(tester);
      expect(
        find.byKey(const ValueKey<String>('stream-discovery-manage-sources')),
        findsNothing,
      );
      await _tapVisible(
        tester,
        find.text('导入来源'),
      );
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-repository')),
        findsOneWidget,
      );
      final discoverChip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey<String>('stream-sources-tab-discover')),
      );
      expect(discoverChip.selected, isTrue);
      expect(fetcher.requests, isEmpty);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'disabled repositories show distinct all-disabled source copy',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final fetcher = _RepoFetcher(<String, String>{});
      await tester.runAsync(
        () => seedSnapshot(withSource: false, repositoryEnabled: false),
      );
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: fetcher,
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-discover')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-allDisabled')),
        findsOneWidget,
      );
      expect(find.textContaining('所有来源仓库已停用'), findsOneWidget);
      expect(fetcher.requests, isEmpty);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'workspace distinguishes HTTP 404 and 403 from transport timeouts',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final fetcher = _RepoFetcher(<String, String>{});
      await tester.runAsync(() => seedSnapshot(withSource: false));
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            key: const ValueKey<String>('network-failure'),
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: fetcher,
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-manage')),
      );
      for (final status in [404, 403, null]) {
        fetcher.status = status;
        await _tapVisible(
          tester,
          find.byKey(const ValueKey('repository-refresh-repo-a')),
        );
        expect(find.text('确认网络访问范围'), findsOneWidget);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey('repository-network-confirm')),
        );
        expect(
          find.byKey(const ValueKey('repository-source-state-networkFailure')),
          status == null ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining(status == null ? '请求超时' : 'HTTP $status'),
          findsWidgets,
        );
        expect(
          find.textContaining('网络失败'),
          status == null ? findsWidgets : findsNothing,
        );
      }
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'missing-source cancel and explicit add-and-continue keep detail generation and play once',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() => seedSnapshot(withSource: false));
      final playIntents = <StreamPlayIntent>[];
      final fetcher = _RepoFetcher(<String, String>{});
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: fetcher,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(<String>[])),
            ),
            pasteDirectRuleText: () async =>
                jsonEncode(_k1RuleJson('AddedSource')),
            onPlayIntent: (intent) async => playIntents.add(intent),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      final generation = tester
          .widget<WorkDetailView>(find.byType(WorkDetailView))
          .model
          .generation;

      await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-add-source')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noEpisodeSource')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-add-and-continue')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('repository-cancel-missing')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-cancel-missing')),
      );
      expect(playIntents, isEmpty);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-workspace-back-rules')),
      );
      expect(playIntents, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('work-detail-import-notice')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<WorkDetailView>(find.byType(WorkDetailView))
            .model
            .generation,
        generation,
      );

      await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-add-source')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-add-and-continue')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-feedback')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-paste')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-direct-preview')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('repository-direct-confirm')),
      );
      await _pumpUi(tester);
      await _pumpUi(tester);
      await _pumpUi(tester);
      expect(playIntents, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('repository-result-stage')),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('repository-result-add-and-continue'),
        ),
      );
      await _pumpUi(tester);
      await _pumpUi(tester);
      expect(playIntents, hasLength(1));
      expect(
        playIntents.single.rules.any(
          (rule) => rule.document.name == 'AddedSource',
        ),
        isTrue,
      );
      expect(
        tester
            .widget<WorkDetailView>(find.byType(WorkDetailView))
            .model
            .generation,
        generation,
      );
      final latest = await tester.runAsync(() async {
        await repo.flush();
        final snapshot = await repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        );
        return StreamSourceSnapshotCodec.decodeMap(snapshot!.rules);
      });
      expect(latest!.collection.repositories, hasLength(1));
      expect(fetcher.requests, isEmpty);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'leaving the workspace while adding a source never starts playback',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() => seedSnapshot(withSource: false));
      final playIntents = <StreamPlayIntent>[];
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: _RepoFetcher(<String, String>{}),
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(<String>[])),
            ),
            onPlayIntent: (intent) async => playIntents.add(intent),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('work-detail-add-source')),
      );
      expect(
        find.byKey(const ValueKey<String>('repository-source-state-noEpisodeSource')),
        findsOneWidget,
      );
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pump();
      expect(playIntents, isEmpty);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'local sources remain playable without any online source configuration',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() => _seedLocalSource(repo, root));
      final localTargets = <StreamLocalPlaybackTarget>[];
      final onlineIntents = <StreamPlayIntent>[];
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            repositoryResolver: () async => repo,
            localBinding: StreamLocalBinding.repository(repo),
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _mockClient(<String>[])),
            ),
            onPlayLocalTarget: (target) async => localTargets.add(target),
            onPlayIntent: (intent) async => onlineIntents.add(intent),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
        ),
      );
      await _pumpUi(tester);
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
      );
      await _pumpUi(tester);
      await _pumpUi(tester);
      expect(localTargets, hasLength(1));
      expect(localTargets.single.source.kind, MediaSourceKind.localFile);
      expect(localTargets.single.logicalEpisodeKey.episodeKey, 's01e01');
      expect(onlineIntents, isEmpty);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'repository collection pause persists across workspace restart',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(seedSnapshot);
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: _RepoFetcher(<String, String>{}),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-installed')),
      );
      expect(find.text('DirectOne'), findsOneWidget);
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('repository-collection-toggle-repo-a::col-a'),
        ),
      );
      await _pumpUi(tester);
      final saved = await tester.runAsync(() async {
        await repo.flush();
        final snapshot = await repo.latestStreamRuleSnapshot(
          kStreamSourceSnapshotScopeKey,
        );
        return StreamSourceSnapshotCodec.decodeMap(snapshot!.rules);
      });
      expect(
        saved!.collection.collectionOrNull('repo-a', 'col-a')!.paused,
        isTrue,
      );

      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            key: const ValueKey<String>('restarted-workspace'),
            initialDestination: StreamWorkspaceDestination.rules,
            onClose: () {},
            repositoryResolver: () async => repo,
            repositoryFetcher: _RepoFetcher(<String, String>{}),
          ),
        ),
      );
      await _pumpUi(tester);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('stream-sources-tab-installed')),
      );
      expect(find.text('DirectOne'), findsOneWidget);
      expect(find.text('已暂停'), findsWidgets);
      await _flushRepo(tester, repo);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets('B7 light repository chips and route dropdown override dark root theme', (
    tester,
  ) async {
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk: false,
    );
    addTearDown(() => VelaNetworkSettingsStore.instance = previous);

    final light = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticLight),
    );
    final compiled = const StreamRuleImporter()
        .importPayload(_declarativeRule(id: 'b7_alpha', name: 'Alpha'))
        .entries
        .single
        .compiled!;
    final entry = const StreamRepositoryIndexParser()
        .parseJson(
          '[{"name":"Alpha","version":"1","useNativePlayer":true,"antiCrawlerEnabled":false,"author":"fixture","lastUpdate":"2026-01-01"}]',
        )
        .entries
        .single;

    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: velaDesktopTheme(),
        home: VelaAppearanceScope(
          tokens: light,
          child: Scaffold(
            body: StreamRepositoryView(
              model: StreamRepositoryViewModel(
                initialTab: StreamRepositoryTab.installed,
                installed: [
                  StreamRepositorySourceViewData(
                    repositoryId: 'repo-b7',
                    repositoryName: 'Repo B7',
                    entry: entry,
                    rule: compiled,
                    installedVersion: '1',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final tab in StreamRepositoryTab.values) {
      final chipFinder = find.byKey(ValueKey<String>('repository-tab-${tab.name}'));
      final chip = tester.widget<ChoiceChip>(chipFinder);
      expect(Theme.of(tester.element(chipFinder)).canvasColor, Colors.transparent);
      expect(chip.color, isNotNull);
      expect(
        chip.color!.resolve(const <WidgetState>{WidgetState.selected}),
        light.controlActiveFillColor,
      );
      expect(
        chip.color!.resolve(const <WidgetState>{}),
        light.controlFillColor,
      );
      expect(chip.surfaceTintColor, Colors.transparent);
      expect(chip.elevation, 0);
      expect(chip.pressElevation, 0);
      if (chip.selected) {
        expect(chip.labelStyle?.color, light.accentTextColor);
      }
    }

    final dropdown = tester.widget<DropdownButton<StreamSourceNetworkRoute>>(
      find.byType(DropdownButton<StreamSourceNetworkRoute>),
    );
    expect(dropdown.dropdownColor, light.elevatedSurfaceColor);
    expect(dropdown.style?.color, light.textPrimaryColor);
    expect(dropdown.style?.fontSize, VelaTypographyTokens.body);
    expect(dropdown.iconEnabledColor, light.textSecondaryColor);
  });
}
