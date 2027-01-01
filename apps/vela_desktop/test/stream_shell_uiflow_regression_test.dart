import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

const String _chapterKey = 'bangumi:8:ep:801';
Finder _topBarTabFinder(String label) => find.descendant(
  of: find.byType(WorkspaceSidebar),
  matching: find.text(label),
);
final ValueKey<String> _chapterFinderKey = ValueKey<String>(
  'work-detail-chapter-$_chapterKey',
);
final ValueKey<String> _chapterMoreKey = ValueKey<String>(
  'work-detail-chapter-more-$_chapterKey',
);
String? _selectedSource(WidgetTester tester) {
  final state = tester.state<WorkDetailViewState>(find.byType(WorkDetailView));
  final chapter = state.widget.model.chapterByKey(_chapterKey);
  return chapter == null ? null : state.resolveSelection(chapter)?.source.displayName;
}

const List<TrackInfo> _videoTrack = <TrackInfo>[
  TrackInfo(id: '1', type: TrackType.video, isSelected: true),
];

PlaybackState _videoState(String uri, Duration position) => PlaybackState(
  status: PlaybackStatus.playing,
  currentUri: uri,
  position: position,
  duration: const Duration(minutes: 24),
  tracks: _videoTrack,
);

Map<String, Object?> _rulePayload({
  required String name,
  required String host,
}) => <String, Object?>{
  'name': name,
  'version': '7',
  'enabled': true,
  'baseUrl': 'https://$host.example.test',
  'searchMode': 'xpath',
  'searchURL': '/r1/search?q=@keyword',
  'searchList': "//li[@class='hit']",
  'searchName': ".//span[@class='name']/text()",
  'searchResult': './/a/@href',
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
  'userAgent': 'VelaFixture/1.0',
};

CompiledStreamRule _compileRule({required String name, required String host}) {
  final entry = const StreamRuleImporter()
      .importPayload(_rulePayload(name: name, host: host))
      .entries
      .single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError(
      'Invalid fixture rule: '
      '${entry.diagnostics.map((item) => item.code).join(',')}',
    );
  }
  return entry.compiled!;
}

StreamRuleHttpResult _ok(String body, {String? finalUri}) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: finalUri == null ? null : Uri.parse(finalUri),
      ),
    );

String _searchBody(String title, String href) =>
    "<root><li class='hit'><span class='name'>$title</span>"
    '<a href="$href">x</a></li></root>';

String _chapterBody(String episodeName) =>
    '<root>'
    '<div class="road" data-road="线路一">'
    '<a href="/r1/play/1">$episodeName</a>'
    '</div>'
    '<div class="road" data-road="线路二">'
    '<a href="/r1/play/2">$episodeName</a>'
    '</div>'
    '</root>';

final class _RuleServer implements StreamRuleHttpClient {
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];
  String episodeName = '第二季 第1集';
  String videoFile = 'media';
  Completer<void>? gate;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request);
    final gate = this.gate;
    if (gate != null) {
      await gate.future;
    }
    if (cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    final uri = request.uri;
    final path = uri.path;
    if (path.endsWith('/search')) {
      return _ok(
        _searchBody('Target Work 第二季', '/r1/work/1'),
        finalUri: uri.toString(),
      );
    }
    if (path.endsWith('/work/1')) {
      return _ok(_chapterBody(episodeName), finalUri: uri.toString());
    }
    if (path.contains('/play/')) {
      final variant = uri.host.startsWith('beta') ? 'beta' : 'alpha';
      return _ok(
        '<video src="/$videoFile/$variant.m3u8"></video>',
        finalUri: uri.toString(),
      );
    }
    return const StreamRuleHttpResult.failure(
      StreamFetchStatus.httpError,
      statusCode: 404,
    );
  }
}

final class _RecordingLeases {
  int issued = 0;
  int releaseCalls = 0;
  final List<Uri> grantedUris = <Uri>[];

  Future<StreamPlayIssuedLease> open(
    StreamMediaLeaseGrant grant, {
    required StreamTransport transport,
    required StreamAddressPolicy addressPolicy,
    required StreamRequestCancellation cancellation,
  }) async {
    if (cancellation.isCancelled) {
      throw StateError('cancelled');
    }
    final index = ++issued;
    grantedUris.add(grant.mediaUri);
    return StreamPlayIssuedLease(
      uri: Uri.parse(
        'http://127.0.0.1:${4100 + index}/session-$index/media.m3u8',
      ),
      evidence: StreamPlayAssetEvidence(
        strongEtag: '"etag-$index"',
        etagOrigin: grant.mediaUri.origin,
        etagResourcePath: grant.mediaUri.path,
        confirmedBindingRevision: 'binding-$index',
      ),
      release: () async {
        releaseCalls += 1;
      },
    );
  }
}

final class _FakeClock {
  int nowMs = 0;
  int call() => nowMs;
}

final class _FakeThumbnailService implements ThumbnailPreviewService {
  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {}

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  }) async => null;

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {}
}

http.Response _json(Object body) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  200,
  headers: const <String, String>{'content-type': 'application/json'},
);

// Keep multiple episode rows for scroll restoration at 1280x720 even when
// the single-season selector is hidden.
const _episodeCount = 12;

Map<String, Object?> _subjectJson(int id) => <String, Object?>{
  'id': id,
  'type': 2,
  'name': 'Target Work',
  'name_cn': 'Target Work 第二季',
  'eps': _episodeCount,
  'images': <String, Object?>{'common': 'https://lain.bgm.tv/cover/$id.jpg'},
};

MockClient _discoveryClient() => MockClient((request) async {
  if (request.url.path == '/v0/search/subjects') {
    return _json(<String, Object?>{
      'data': <Object?>[_subjectJson(8)],
      'total': 1,
    });
  }
  if (request.url.path == '/v0/episodes') {
    return _json(<String, Object?>{
      'total': _episodeCount,
      'data': <Object?>[
        <String, Object?>{
          'id': 801,
          'type': 0,
          'sort': 1,
          'name': 'Ep1',
          'name_cn': '第1集',
        },
        <String, Object?>{
          'id': 802,
          'type': 0,
          'sort': 2,
          'name': 'Episode 2',
          'name_cn': '第2集',
        },
        for (var n = 3; n <= _episodeCount; n++)
          <String, Object?>{'id': 800 + n, 'type': 0, 'sort': n, 'name': 'Ep$n'},
      ],
    });
  }
  if (request.url.path.contains('calendar')) return _json(<Object?>[]);
  return http.Response('not found', 404);
});

String _sourceOptionKey(CompiledStreamRule rule) =>
    'work-detail-source-option-'
    '${encodeStreamRuleSourceId(rule.document.id, rule.document.version)}';

Future<void> _pumpCycle(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 15)),
  );
  await tester.pump(const Duration(milliseconds: 15));
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await _pumpCycle(tester);
  }
  await tester.pump();
}

Future<void> _pumpCycles(WidgetTester tester, {int cycles = 8}) async {
  for (var i = 0; i < cycles; i++) {
    await _pumpCycle(tester);
  }
  await tester.pump();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _awaitAction(
  WidgetTester tester,
  Future<void> future, {
  String reason = 'action',
  Duration timeout = const Duration(seconds: 8),
}) async {
  var done = false;
  Object? error;
  StackTrace? stack;
  future.then(
    (_) => done = true,
    onError: (Object e, StackTrace s) {
      done = true;
      error = e;
      stack = s;
    },
  );
  final watch = Stopwatch()..start();
  while (!done) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await _pumpCycle(tester);
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stack ?? StackTrace.current);
  }
  await tester.pump();
}

final class _ShellFlowHarness {
  _ShellFlowHarness._({
    required this.root,
    required this.dataDir,
    required this.library,
    required this.repo,
    required this.backend,
    required this.server,
    required this.leases,
    required this.clock,
    required this.controller,
    required this.appearance,
    required this.shortcuts,
    required this.alphaRule,
    required this.betaRule,
  });

  final Directory root;
  final VelaDataDir dataDir;
  final DesktopLibrary library;
  final SqliteLibraryRepository repo;
  final MultiSourceTestBackend backend;
  final _RuleServer server;
  final _RecordingLeases leases;
  final _FakeClock clock;
  final VelaPlayerController controller;
  final AppearanceStore appearance;
  final ShortcutCoordinator shortcuts;
  final CompiledStreamRule alphaRule;
  final CompiledStreamRule betaRule;

  static Future<_ShellFlowHarness> start() async {
    final root = await Directory.systemTemp.createTemp('vela-uiflow1-');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    await Directory(dataDir.rootPath).create(recursive: true);
    final timing = StartupTimingRecorder()..startMain();
    timing.markAppFirstFrame();
    final library = DesktopLibrary(
      dataDir,
      recorder: timing,
      endOfFrame: () async {},
    );
    await library.ready();
    final repo = library.repository;
    if (repo == null) {
      throw StateError('Temporary SQLite repository failed to open');
    }
    final backend = MultiSourceTestBackend();
    final server = _RuleServer();
    final leases = _RecordingLeases();
    final clock = _FakeClock();
    final appearance = AppearanceStore(directory: root);
    final shortcuts = ShortcutCoordinator(directory: root);
    final controller = VelaPlayerController(
      playerBackend: backend,
      runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo,
      library: library,
      credentialStore: MemoryCredentialStore(),
      dataDir: dataDir,
      enableLocalFontProbe: false,
      watchElapsedMs: clock.call,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
      streamHttpClient: server,
      streamLeaseFactory: leases.open,
      streamBudgetConfig: const StreamOpenBudgetConfig(
        queryTimeout: Duration(seconds: 3),
        resolveTimeout: Duration(seconds: 3),
        outputTimeout: Duration(seconds: 3),
        totalTimeout: Duration(seconds: 8),
        feedbackDelay: Duration(milliseconds: 50),
      ),
      streamClock: () => DateTime.utc(2026, 12, 17, 12),
    );
    await controller.initialize();
    final alpha = _compileRule(name: 'Alpha Rule', host: 'alpha');
    final beta = _compileRule(name: 'Beta Rule', host: 'beta');
    final snapshot = StreamRuleBindingSnapshot(
      rules: <StreamRuleStoredRule>[
        StreamRuleStoredRule(
          document: alpha.document,
          enabled: true,
          compiled: alpha,
        ),
        StreamRuleStoredRule(
          document: beta.document,
          enabled: true,
          compiled: beta,
        ),
      ],
      autoSelectSource: true,
    );
    final binding = StreamSourceSnapshotBinding(
      repositoryResolver: () async => repo,
      clock: () => DateTime.utc(2026, 12, 17, 12),
    );
    final seeded = await binding.writeRuleSnapshot(snapshot.toJsonString());
    if (!seeded) {
      throw StateError('Failed to seed stream rule snapshot in temp SQLite');
    }
    await repo.flush();
    return _ShellFlowHarness._(
      root: root,
      dataDir: dataDir,
      library: library,
      repo: repo,
      backend: backend,
      server: server,
      leases: leases,
      clock: clock,
      controller: controller,
      appearance: appearance,
      shortcuts: shortcuts,
      alphaRule: alpha,
      betaRule: beta,
    );
  }

  Future<void> close() async {
    controller.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20)).timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    await backend.dispose().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    appearance.dispose();
    shortcuts.dispose();
    await library.close().timeout(
      const Duration(seconds: 3),
      onTimeout: () {},
    );
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  }
}

Future<void> _mountShell(
  WidgetTester tester,
  _ShellFlowHarness h,
) async {
  await tester.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: velaDesktopTheme(),
      home: VelaShellPage(
        controller: h.controller,
        startupArgs: const <String>['skip'],
        imeGuard: const NoopImeGuard(),
        appearanceStore: h.appearance,
        shortcutCoordinator: h.shortcuts,
        thumbnailService: _FakeThumbnailService(),
        streamStoreFactory: () => BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(client: _discoveryClient()),
        ),
      ),
    ),
  );
  await tester.pump();
  await _pumpUntil(
    tester,
    () => _topBarTabFinder('发现').evaluate().isNotEmpty,
    reason: 'top bar discovery tab',
  );
}

Future<void> _openWorkDetail(
  WidgetTester tester,
  _ShellFlowHarness h,
) async {
  await _mountShell(tester, h);
  await _tapVisible(tester, _topBarTabFinder('发现'));
  await _pumpUntil(
    tester,
    () => find
        .byKey(const ValueKey<String>('stream-discovery-subject-currentSeason-8'))
        .evaluate()
        .isNotEmpty,
    reason: 'discovery subject',
  );
  await _tapVisible(
    tester,
    find.byKey(
      const ValueKey<String>('stream-discovery-subject-currentSeason-8'),
    ),
  );
  await _pumpUntil(
    tester,
    () => find.byKey(_chapterFinderKey).evaluate().isNotEmpty,
    reason: 'work detail chapter',
  );
  await _pumpUntil(
    tester,
    () => _selectedSource(tester) != null,
    reason: 'work detail sources',
  );
}

Future<void> _scrollWorkDetailToNonZero(WidgetTester tester) async {
  final scrollFinder = find.byKey(const ValueKey<String>('work-detail-scroll'));
  expect(scrollFinder, findsOneWidget);
  final state = tester.state<WorkDetailViewState>(find.byType(WorkDetailView));
  await tester.ensureVisible(find.byKey(_chapterFinderKey));
  await _pumpCycles(tester, cycles: 3);
  if (state.currentScrollOffset <= 0) {
    await tester.drag(scrollFinder, const Offset(0, -120));
    await _pumpCycles(tester, cycles: 4);
  }
  expect(
    state.currentScrollOffset,
    greaterThan(0),
    reason: 'work detail must be scrolled before playback/return checks',
  );
}

Future<void> _selectSource(
  WidgetTester tester,
  _ShellFlowHarness h,
  CompiledStreamRule rule,
) async {
  await _tapVisible(tester, find.byKey(_chapterMoreKey));
  await _pumpUntil(
    tester,
    () => find
        .byKey(const ValueKey<String>('work-detail-source-dialog'))
        .evaluate()
        .isNotEmpty,
    reason: 'source picker dialog',
  );
  await _tapVisible(tester, find.byKey(ValueKey<String>(_sourceOptionKey(rule))));
  await _tapVisible(
    tester,
    find.byKey(const ValueKey<String>('work-detail-source-confirm')),
  );
  await _pumpUntil(
    tester,
    () => find
        .byKey(const ValueKey<String>('work-detail-source-dialog'))
        .evaluate()
        .isEmpty,
    reason: 'source picker dialog closed',
  );
  expect(_selectedSource(tester), contains(rule.document.name));
}

Future<void> _waitForBackendOpen(
  WidgetTester tester,
  _ShellFlowHarness h, {
  required int expectedCount,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final watch = Stopwatch()..start();
  while (h.backend.openRequests.length < expectedCount) {
    if (watch.elapsed > timeout) {
      fail(
        'Timed out waiting for stream backend open #$expectedCount; '
        'mediaVisible=${h.controller.mediaVisible}, '
        'toast=${h.controller.activeToast?.title}/'
        '${h.controller.activeToast?.subtitle}',
      );
    }
    await _pumpCycle(tester);
  }
  await tester.pump();
}

Future<void> _confirmVideoOutput(
  WidgetTester tester,
  _ShellFlowHarness h, {
  required int requestIndex,
}) async {
  final request = h.backend.openRequests[requestIndex];
  h.backend.emitState(
    _videoState(
      request.uri,
      request.startPosition + const Duration(milliseconds: 600),
    ),
  );
  await tester.pump();
  await _pumpUntil(
    tester,
    () =>
        h.controller.mediaVisible &&
        h.controller.playbackState.status == PlaybackStatus.playing &&
        !h.controller.openingMediaNotifier.value.isOpening,
    reason: 'stream playback confirmed',
  );
}

Future<void> _disposeShell(WidgetTester tester, _ShellFlowHarness h) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  await tester.runAsync(h.close);
  await tester.binding.setSurfaceSize(null);
}

StreamPlayIntent _directIntent(
  _ShellFlowHarness h, {
  CompiledStreamRule? rule,
}) {
  final key = LogicalEpisodeKey('bangumi:8', _chapterKey);
  return StreamPlayIntent(
    workId: 'bangumi:8',
    chapters: <StreamPlayChapter>[
      StreamPlayChapter(
        episode: key,
        query: StreamEpisodeQuery(
          aliases: const <String>['Target Work 第二季', 'Target Work'],
          seasonNumber: 2,
          kind: StreamEpisodeKind.episode,
          episodeNumber: 1,
          episodeTitle: '第1集',
        ),
        displayTitle: '第1集',
        seriesTitle: 'Target Work 第二季',
        seasonNumber: 2,
        episodeNumber: 1,
        duration: const Duration(minutes: 24),
      ),
    ],
    selectedEpisode: key,
    rules: <CompiledStreamRule>[rule ?? h.alphaRule],
    onVerifiedPlayback: (ruleId, ruleVersion, outputUri) async {},
  );
}

Future<void> _seedLocalSource(_ShellFlowHarness h, {int season = 1}) async {
  final now = DateTime.utc(2026, 12, 17, 12);
  const endpointId = 'ep-local';
  const seriesId = 'local-8';
  final mediaFile = File('${h.root.path}/media/local/ep1.mkv');
  await mediaFile.parent.create(recursive: true);
  await mediaFile.writeAsBytes(const <int>[0, 1, 2, 3]);
  await h.repo.catalogTransaction((tx) async {
    await tx.putEndpoint(
      MediaSourceEndpoint(
        endpointId: endpointId,
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: '本地目录',
        baseUri: Uri.directory('${h.root.path}/media/local'),
        enabled: true,
      ),
    );
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: seriesId,
        displayTitle: 'Target Work 第二季',
        externalIds: const <String, String>{'bangumi': '8'},
        createdAt: now,
        updatedAt: now,
      ),
    );
  });
  final ref = SourceItemRef(
    endpointId: endpointId,
    providerItemId: 'local-ep1',
    kind: MediaSourceKind.localFile,
    locator: '${h.root.path}/media/local/ep1.mkv',
    seriesCanonicalId: seriesId,
    episodeKey: 's0${season}e01',
  );
  await h.repo.catalogTransaction((tx) async {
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
              seasonNumber: season,
              episodeNumber: 1,
            ),
            metadata: EpisodeMetadataPatch(
              seriesCanonicalId: seriesId,
              episodeKey: 's0${season}e01',
              title: '本地第1集',
              seasonNumber: season,
              episodeNumber: 1,
              durationMs: 1440000,
            ),
          ),
        ],
      ),
    );
  });
  await h.repo.flush();
}

Future<void> _seedStreamResume(
  _ShellFlowHarness h, {
  int positionMs = 42000,
}) async {
  final ruleId = h.alphaRule.document.id;
  final ok = await h.repo.writeStreamProgress(
    identity: StreamIdentity(
      episode: LogicalEpisodeKey('bangumi:8', 'bangumi:8:ep:802'),
      sourceKey: (
        endpointId: 'stream-rule:$ruleId',
        providerItemId: 'stream:aba4e410a3c8a4bf21620b9d',
      ),
      assetRevision: 'asset-s2e2',
      bindingRevision: 'binding-s2e2',
      part: 'main',
    ),
    positionMs: positionMs,
    durationMs: 85000,
    watchedMs: 30000,
    completed: false,
    revision: 1,
    expectedRevision: 0,
    updatedAt: DateTime.utc(2026, 12, 17, 12),
  );
  expect(ok, isTrue, reason: 'seed real temp SQLite stream_progress');
  await h.repo.flush();
}

Future<void> _seedStreamFavorite(_ShellFlowHarness h) async {
  await h.repo.addStreamFavorite(
    workId: 'bangumi:8',
    label: 'Target Work 第二季',
    payload: const <String, Object?>{
      'bangumiId': 8,
      'name': 'Target Work',
      'nameCn': 'Target Work 第二季',
    },
    now: DateTime.utc(2026, 12, 17, 12),
  );
  await h.repo.flush();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'delayed first frame from shell UI keeps pending stream alive and switches to player',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _waitForBackendOpen(tester, h, expectedCount: 1);

        // No advanced video sample yet: this is the delayed first frame window.
        await _pumpCycles(tester, cycles: 12);
        expect(
          h.backend.openRequests,
          hasLength(1),
          reason: 'pending stream must not be cancelled on shell transition',
        );
        expect(h.leases.issued, 1);
        expect(
          h.leases.releaseCalls,
          0,
          reason: 'delayed first frame must keep the stream lease alive',
        );
        expect(h.controller.mediaVisible, isTrue);
        expect(find.byKey(_chapterFinderKey), findsNothing);

        await _confirmVideoOutput(tester, h, requestIndex: 0);
        expect(h.leases.releaseCalls, 0);
        expect(find.byKey(_chapterFinderKey), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('playback-stage-mouse-region')),
          findsOneWidget,
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'source picker cancel and manual source choice work through shell and start the chosen rule',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        await _scrollWorkDetailToNonZero(tester);
        final state = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        final offsetBefore = state.currentScrollOffset;

        await _tapVisible(tester, find.byKey(_chapterMoreKey));
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey<String>('work-detail-source-dialog'))
              .evaluate()
              .isNotEmpty,
          reason: 'source picker dialog for cancel',
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-source-cancel')),
        );
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey<String>('work-detail-source-dialog'))
              .evaluate()
              .isEmpty,
          reason: 'source picker dialog cancelled',
        );
        await _pumpCycles(tester, cycles: 4);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);
        expect(find.byKey(_chapterFinderKey), findsOneWidget);
        expect(state.currentScrollOffset, closeTo(offsetBefore, 1.0));

        await _selectSource(tester, h, h.betaRule);
        expect(state.currentScrollOffset, closeTo(offsetBefore, 1.0));
        h.server.requests.clear();
        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        await _pumpCycles(tester, cycles: 10);

        expect(
          h.server.requests,
          isNotEmpty,
          reason: 'manual source must perform real rule requests',
        );
        expect(
          h.server.requests.every(
            (request) => request.uri.host.startsWith('beta'),
          ),
          isTrue,
          reason: 'manual source choice must use the beta rule only',
        );
        expect(h.leases.issued, 1);
        expect(h.leases.releaseCalls, 0);

        await _confirmVideoOutput(tester, h, requestIndex: 0);
        expect(find.byKey(_chapterFinderKey), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('playback-stage-mouse-region')),
          findsOneWidget,
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'new source failure returns to original work detail at the preserved scroll offset',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        await _scrollWorkDetailToNonZero(tester);
        await _selectSource(tester, h, h.betaRule);
        final state = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        final offsetBefore = state.currentScrollOffset;
        expect(offsetBefore, greaterThan(0));

        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        await _pumpCycles(tester, cycles: 6);
        final request = h.backend.openRequests.single;
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: request.uri,
            position: request.startPosition,
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
            errorMessage: 'new source failed before first frame',
          ),
        );
        await tester.pump();

        await _pumpUntil(
          tester,
          () => !h.controller.mediaVisible,
          reason: 'failed stream returns from player',
        );
        await _pumpCycles(tester, cycles: 6);

        expect(
          find.byKey(_chapterFinderKey),
          findsOneWidget,
          reason: 'failed new source must return to the original work detail',
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-scroll')),
          findsOneWidget,
        );
        final returnedState = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        expect(
          returnedState.currentScrollOffset,
          closeTo(offsetBefore, 1.0),
          reason: 'original work detail scroll offset must be preserved',
        );
        expect(
          _selectedSource(tester),
          contains(h.betaRule.document.name),
        );
        expect(h.leases.releaseCalls, greaterThanOrEqualTo(1));
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'normal playback exit restores work detail from the offstage workspace',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        await _pumpCycles(tester, cycles: 8);
        await _confirmVideoOutput(tester, h, requestIndex: 0);
        expect(find.byKey(_chapterFinderKey), findsNothing);
        final hostFinder = find.byKey(
          const ValueKey<String>('stream-workspace-host'),
        );
        expect(hostFinder, findsOneWidget);
        expect(
          tester
              .widget<Offstage>(
                find
                    .ancestor(
                      of: find.byType(StreamWorkspace, skipOffstage: false),
                      matching: find.byType(Offstage),
                    )
                    .first,
              )
              .offstage,
          isTrue,
          reason: 'workspace stays mounted offstage during playback',
        );

        await _awaitAction(
          tester,
          h.controller.closeCurrentMedia(),
          reason: 'normal closeCurrentMedia',
        );
        await _pumpCycles(tester, cycles: 12);

        expect(h.controller.mediaVisible, isFalse);
        expect(hostFinder, findsOneWidget);
        expect(
          tester
              .widget<Offstage>(
                find
                    .ancestor(
                      of: find.byType(StreamWorkspace, skipOffstage: false),
                      matching: find.byType(Offstage),
                    )
                    .first,
              )
              .offstage,
          isFalse,
          reason: 'workspace becomes visible again after playback exit',
        );
        expect(
          find.byKey(_chapterFinderKey),
          findsOneWidget,
          reason: 'playback exit restores the original work detail',
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'explicitly closing the workspace while a stream request is pending cancels it',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        final gate = Completer<void>();
        h.server.gate = gate;
        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _pumpUntil(
          tester,
          () =>
              h.controller.streamPlaybackSession.streamPlayPhase.value?.phase ==
                  StreamPlayPhase.matchingRoute &&
              h.server.requests.isNotEmpty,
          reason: 'pending stream play phase',
        );
        expect(h.controller.activeToast, isNull);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-workspace-back-work')),
        );
        await _pumpUntil(
          tester,
          () => find
              .byKey(
                const ValueKey<String>(
                  'stream-discovery-subject-currentSeason-8',
                ),
              )
              .evaluate()
              .isNotEmpty,
          reason: 'returned to discovery',
        );
        await _tapVisible(tester, _topBarTabFinder('首页'));
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey<String>('stream-workspace-discovery'))
              .evaluate()
              .isEmpty,
          reason: 'discovery tab moved offstage when switching to home',
        );

        final requestsAtClose = h.server.requests.length;
        gate.complete();
        h.server.gate = null;
        await _pumpCycles(tester, cycles: 12);
        expect(
          h.backend.openRequests,
          isEmpty,
          reason: 'user cancel must prevent backend open',
        );
        expect(
          h.server.requests,
          hasLength(requestsAtClose),
          reason: 'inactive discovery tab must not keep probing or steal playback',
        );
        expect(h.leases.issued, 0);
        expect(h.controller.mediaVisible, isFalse);
        expect(
          find.byKey(const ValueKey<String>('stream-workspace-discovery')),
          findsNothing,
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'confirmed failure and stale old generation do not close a newly opened detail',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        await _pumpCycles(tester, cycles: 4);
        await _confirmVideoOutput(tester, h, requestIndex: 0);
        final firstUri = h.backend.openRequests[0].uri;
        expect(h.backend.openRequests, hasLength(1));

        h.server.episodeName = '第二季 第2集';
        final nextFuture = h.controller.playNextLocalEpisode(silent: true);
        await _waitForBackendOpen(tester, h, expectedCount: 2);
        await _pumpCycles(tester, cycles: 4);
        await _confirmVideoOutput(tester, h, requestIndex: 1);
        await _awaitAction(tester, nextFuture, reason: 'next episode switch');
        expect(h.controller.mediaVisible, isTrue);
        expect(h.backend.openRequests.length, greaterThanOrEqualTo(2));
        final opensBeforeStale = h.backend.openRequests.length;
        final activeUriBeforeStale = h.controller.playbackState.currentUri;

        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: firstUri,
            position: const Duration(seconds: 1),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
            errorMessage: 'stale old generation failure',
          ),
        );
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.completed,
            currentUri: firstUri,
            position: const Duration(minutes: 24),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
          ),
        );
        await _pumpCycles(tester, cycles: 6);
        expect(
          h.controller.mediaVisible,
          isTrue,
          reason: 'stale old generation must not close the current player',
        );
        expect(h.controller.playbackState.currentUri, activeUriBeforeStale);
        expect(h.backend.openRequests, hasLength(opensBeforeStale));

        await _awaitAction(
          tester,
          h.controller.closeCurrentMedia(),
          reason: 'close switched playback',
        );
        await _pumpCycles(tester, cycles: 8);
        expect(h.controller.mediaVisible, isFalse);

        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('stream-workspace-back-work')),
        );
        await _pumpUntil(
          tester,
          () => find
              .byKey(
                const ValueKey<String>(
                  'stream-discovery-subject-currentSeason-8',
                ),
              )
              .evaluate()
              .isNotEmpty,
          reason: 'discovery subject for new detail',
        );
        await _tapVisible(
          tester,
          find.byKey(
            const ValueKey<String>(
              'stream-discovery-subject-currentSeason-8',
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byKey(_chapterFinderKey).evaluate().isNotEmpty,
          reason: 'new detail after confirmed playback',
        );
        await _scrollWorkDetailToNonZero(tester);
        final state = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        final offsetBefore = state.currentScrollOffset;
        expect(offsetBefore, greaterThan(0));

        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: firstUri,
            position: const Duration(seconds: 1),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
            errorMessage: 'post-confirm old failure',
          ),
        );
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: activeUriBeforeStale ?? firstUri,
            position: const Duration(seconds: 1),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
            errorMessage: 'old episode switch failure',
          ),
        );
        await _pumpCycles(tester, cycles: 8);
        expect(
          find.byKey(_chapterFinderKey),
          findsOneWidget,
          reason: 'stale old generation must not close the new detail',
        );
        expect(
          state.currentScrollOffset,
          closeTo(offsetBefore, 1.0),
          reason: 'new detail scroll must stay unchanged',
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'unmounting the old workspace does not cancel a new pending stream generation',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _openWorkDetail(tester, h);
        final gate = Completer<void>();
        h.server.gate = gate;
        final future = h.controller.openStreamPlay(_directIntent(h));
        await _pumpUntil(
          tester,
          () => h.server.requests.isNotEmpty,
          reason: 'new pending generation query',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        gate.complete();
        h.server.gate = null;

        StreamSessionResult? result;
        Object? error;
        StackTrace? stack;
        var settled = false;
        future.then(
          (value) {
            settled = true;
            result = value;
          },
          onError: (Object e, StackTrace s) {
            settled = true;
            error = e;
            stack = s;
          },
        );
        final watch = Stopwatch()..start();
        while (!settled && h.backend.openRequests.isEmpty) {
          if (watch.elapsed > const Duration(seconds: 5)) {
            fail(
              'Timed out waiting for new generation backend open; '
              'mediaVisible=${h.controller.mediaVisible}',
            );
          }
          await _pumpCycle(tester);
        }
        if (!settled && h.backend.openRequests.isNotEmpty) {
          final request = h.backend.openRequests.last;
          h.backend.emitState(
            _videoState(
              request.uri,
              request.startPosition + const Duration(milliseconds: 600),
            ),
          );
          await tester.pump();
          while (!settled) {
            if (watch.elapsed > const Duration(seconds: 8)) {
              fail('Timed out waiting for new generation completion');
            }
            await _pumpCycle(tester);
          }
        }
        if (error != null) {
          Error.throwWithStackTrace(error!, stack ?? StackTrace.current);
        }
        expect(
          result,
          isNotNull,
          reason: 'new stream attempt must settle',
        );
        expect(
          result!.opened,
          isTrue,
          reason: 'disposing old workspace must not cancel the new generation',
        );
        expect(h.backend.openRequests, hasLength(1));
        expect(h.leases.issued, 1);
        expect(h.leases.releaseCalls, 0);
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'Frieren S2 chapter 29 plays again across return refresh and shell rebuild',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      final returns = ValueNotifier(0);
      final targets = <StreamLocalPlaybackTarget>[];
      final controller = StreamWorkspaceController()
        ..openSubject(const BangumiSubjectCandidate(
          id: 8, name: '葬送のフリーレン 第2期', nameCn: '葬送的芙莉莲 第二季',
        ));
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(client: MockClient((request) async {
          if (request.url.path != '/v0/episodes') return http.Response('', 404);
          return _json({
            'total': 2,
            'data': [
              {'id': 801, 'type': 0, 'sort': 29, 'name': 'Ep29'},
              {'id': 802, 'type': 0, 'sort': 30, 'name': 'Ep30'},
            ],
          });
        })),
      );
      Widget shell() => MaterialApp(
        theme: velaDesktopTheme(),
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(
            const AppearancePreferences(reduceMotion: true),
          ),
          child: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              repositoryResolver: () async => h.repo,
              localBinding: StreamLocalBinding.repository(h.repo),
              storeFactory: () => store,
              returnRefreshListenable: returns,
              onPlayLocalTarget: (target) async => targets.add(target),
            ),
          ),
        ),
      );
      try {
        await tester.runAsync(() => _seedLocalSource(h, season: 2));
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pumpWidget(shell());
        await _pumpUntil(tester, () => find.byKey(_chapterFinderKey).evaluate().isNotEmpty,
            reason: 'chapter 29');
        final detail = tester.widget<WorkDetailView>(find.byType(WorkDetailView));
        expect(detail.model.allChapters.first.episodeNumber, 29);
        expect(detail.model.allChapters.first.sources.any((s) => s.isLocal), isTrue);
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-mode-localOnly')),
        );
        for (var count = 1; count <= 2; count++) {
          await _tapVisible(tester, find.byKey(_chapterFinderKey));
          await _pumpUntil(tester, () => targets.length == count,
              reason: 'local play $count');
          expect(targets.last.source.providerItemId, 'local-ep1');
          expect(find.textContaining('本地来源不可用'), findsNothing);
          if (count == 1) {
            returns.value++;
            await _pumpCycles(tester, cycles: 8);
            await tester.pumpWidget(shell());
          }
        }
      } finally {
        await _disposeShell(tester, h);
        returns.dispose();
      }
    },
  );

  testWidgets(
    'pure local source switch resolves local target without online rules and keeps scroll',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await tester.runAsync(() => _seedLocalSource(h));
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        final localTargets = <StreamLocalPlaybackTarget>[];
        final onlineIntents = <StreamPlayIntent>[];
        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(reduceMotion: true),
              ),
              child: Scaffold(
                body: StreamWorkspace(
                  onClose: () {},
                  repositoryResolver: () async => h.repo,
                  localBinding: StreamLocalBinding.repository(h.repo),
                  storeFactory: () => BangumiDiscoveryStore(
                    client: HttpBangumiSearchClient(
                      client: _discoveryClient(),
                    ),
                  ),
                  onPlayLocalTarget: (target) async {
                    localTargets.add(target);
                  },
                  onPlayIntent: (intent) async {
                    onlineIntents.add(intent);
                  },
                ),
              ),
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find
              .byKey(
                const ValueKey<String>(
                  'stream-discovery-subject-currentSeason-8',
                ),
              )
              .evaluate()
              .isNotEmpty,
          reason: 'workspace discovery subject',
        );
        await _tapVisible(
          tester,
          find.byKey(
            const ValueKey<String>(
              'stream-discovery-subject-currentSeason-8',
            ),
          ),
        );
        await _pumpUntil(
          tester,
          () => find.byKey(_chapterFinderKey).evaluate().isNotEmpty,
          reason: 'workspace work detail',
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-mode-localOnly')),
        );
        await _pumpCycles(tester, cycles: 4);
        expect(
          _selectedSource(tester),
          contains('本地目录'),
        );
        await _scrollWorkDetailToNonZero(tester);
        final state = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        final offsetBefore = state.currentScrollOffset;
        h.server.requests.clear();

        await _tapVisible(tester, find.byKey(_chapterFinderKey));
        await _pumpUntil(
          tester,
          () => localTargets.isNotEmpty,
          reason: 'local target resolution',
        );
        expect(
          localTargets.single.source.kind,
          MediaSourceKind.localFile,
          reason: 'pure local switch must resolve the local source target',
        );
        expect(
          onlineIntents,
          isEmpty,
          reason: 'pure local switch must not invoke online stream intent',
        );
        expect(
          h.server.requests,
          isEmpty,
          reason: 'pure local playback must not issue online rule requests',
        );
        expect(h.leases.issued, 0);
        expect(
          find.byKey(_chapterFinderKey),
          findsOneWidget,
          reason: 'local target resolution keeps the detail visible',
        );
        expect(
          state.currentScrollOffset,
          closeTo(offsetBefore, 1.0),
          reason: 'pure local switch must preserve detail scroll',
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'restart detail reads stream_progress and shows continue, progress and start-over',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await tester.runAsync(() => _seedStreamResume(h));
        await _openWorkDetail(tester, h);
        await _pumpUntil(
          tester,
          () => find.textContaining('继续播放').evaluate().isNotEmpty,
          reason: 'resume continue label',
        );
        expect(find.text('继续播放 · 00:42'), findsOneWidget);
        final state = tester.state<WorkDetailViewState>(
          find.byType(WorkDetailView),
        );
        expect(state.selectedChapterKey, 'bangumi:8:ep:802');
        final progressFinder = find.byKey(
          const ValueKey<String>(
            'work-detail-chapter-progress-bangumi:8:ep:802',
          ),
        );
        await tester.ensureVisible(progressFinder);
        await tester.pump();
        final progress = tester.widget<LinearProgressIndicator>(
          progressFinder,
        );
        expect(progress.value, closeTo(42000 / 85000, 0.001));
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _pumpUntil(
          tester,
          () => find.byKey(const ValueKey('work-detail-start-over')).hitTestable().evaluate().isNotEmpty,
          reason: 'wait for detail menu entry',
        );
        expect(find.byKey(const ValueKey<String>('work-detail-start-over')), findsOneWidget);
        await tester.tapAt(const Offset(1, 1));
        await tester.pumpAndSettle();

        h.server.episodeName = '第二季 第2集';
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-continue')),
        );
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        final continueIntent =
            h.controller.streamPlaybackSession.streamSessionBinding.lastIntent;
        expect(continueIntent, isNotNull);
        expect(continueIntent!.startPositionMs, 42000);
        expect(
          continueIntent.selectedEpisode.episodeKey,
          'bangumi:8:ep:802',
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'start-over sends StreamPlayIntent.startPositionMs zero from detail',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await tester.runAsync(() => _seedStreamResume(h, positionMs: 23300));
        await _openWorkDetail(tester, h);
        await _pumpUntil(
          tester,
          () => find.text('继续播放 · 00:23').evaluate().isNotEmpty,
          reason: 'resume continue label before start-over',
        );
        final startOver = find.byKey(
          const ValueKey<String>('work-detail-start-over'),
        );
        await _scrollWorkDetailToNonZero(tester);
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _pumpUntil(
          tester,
          () => find.byKey(const ValueKey('work-detail-start-over')).hitTestable().evaluate().isNotEmpty,
          reason: 'wait for detail menu entry',
        );
        expect(startOver, findsOneWidget);
        h.server.episodeName = '第二季 第2集';
        await _tapVisible(tester, startOver);
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        final startOverIntent =
            h.controller.streamPlaybackSession.streamSessionBinding.lastIntent;
        expect(startOverIntent, isNotNull);
        expect(startOverIntent!.startPositionMs, 0);
        expect(
          startOverIntent.selectedEpisode.episodeKey,
          'bangumi:8:ep:802',
        );
        expect(h.backend.openRequests.single.startPosition, Duration.zero);
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'work detail opens production series guide and returns to the chosen chapter',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await tester.runAsync(() => _seedStreamFavorite(h));
        await _openWorkDetail(tester, h);
        await _scrollWorkDetailToNonZero(tester);
        await _tapVisible(tester, find.byKey(const ValueKey('work-detail-hero-overflow')));
        await _pumpUntil(
          tester,
          () => find.byKey(const ValueKey('work-detail-series-guide')).hitTestable().evaluate().isNotEmpty,
          reason: 'wait for detail menu entry',
        );
        await _tapVisible(
          tester,
          find.byKey(const ValueKey<String>('work-detail-series-guide')),
        );
        await _pumpUntil(
          tester,
          () =>
              find
                  .byKey(
                    const ValueKey<String>(
                      'series-guide-work-toggle-bangumi:8',
                    ),
                  )
                  .evaluate()
                  .isNotEmpty &&
              find.text('已收藏作品').evaluate().isNotEmpty,
          reason: 'series guide production work toggle and favorites',
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-binding-close')),
          findsOneWidget,
        );
        await _tapVisible(
          tester,
          find.byKey(
            const ValueKey<String>('series-guide-work-toggle-bangumi:8'),
          ),
        );
        final segmentKey = const ValueKey<String>(
          'series-guide-segment-bangumi:8:ep:801',
        );
        await _pumpUntil(
          tester,
          () => find.byKey(segmentKey).evaluate().isNotEmpty,
          reason: 'series guide segment',
        );
        await _tapVisible(tester, find.byKey(segmentKey));
        await _pumpCycles(tester, cycles: 4);
        expect(
          find.byKey(
            const ValueKey<String>('stream-workspace-series-guide'),
          ),
          findsNothing,
          reason: 'choosing a guide chapter closes the guide and returns to detail',
        );
        await _waitForBackendOpen(tester, h, expectedCount: 1);
        expect(
          find.byKey(
            const ValueKey<String>('stream-workspace-series-guide'),
          ),
          findsNothing,
        );
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  testWidgets(
    'command palette exposes stream discovery and rules commands',
    (tester) async {
      final h = await tester.runAsync(_ShellFlowHarness.start);
      if (h == null) fail('Failed to start harness');
      try {
        await _mountShell(tester, h);
        final searchTrigger = find.byKey(
          const ValueKey<String>('workspace-sidebar-search'),
        );
        await _tapVisible(tester, searchTrigger);
        await _pumpUntil(
          tester,
          () => find.byType(CommandPaletteOverlay).evaluate().isNotEmpty,
          reason: 'command palette open',
        );
        expect(find.text('发现 / 在线番剧'), findsOneWidget);
        expect(find.text('播放来源设置（导入规则/仓库）'), findsOneWidget);
        await _tapVisible(tester, find.text('播放来源设置（导入规则/仓库）'));
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey<String>('stream-workspace-rules'))
              .evaluate()
              .isNotEmpty,
          reason: 'rules workspace opened from command palette',
        );
        expect(find.byType(CommandPaletteOverlay), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('stream-workspace-back-rules')),
          findsNothing,
        );
        await _tapVisible(tester, _topBarTabFinder('首页'));
        await _pumpUntil(
          tester,
          () => searchTrigger.evaluate().isNotEmpty,
          reason: 'return home after rules workspace',
        );
        await _tapVisible(tester, searchTrigger);
        await _pumpUntil(
          tester,
          () => find.byType(CommandPaletteOverlay).evaluate().isNotEmpty,
          reason: 'command palette reopened',
        );
        await _tapVisible(tester, find.text('发现 / 在线番剧'));
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey<String>('stream-workspace-discovery'))
              .evaluate()
              .isNotEmpty,
          reason: 'discovery workspace opened from command palette',
        );
        expect(find.byType(CommandPaletteOverlay), findsNothing);
        await _pumpCycles(tester, cycles: 12);
        await tester.pump(const Duration(seconds: 2));
      } finally {
        await _disposeShell(tester, h);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
