import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show VelaDesktopApp;
import 'package:vela_desktop/src/app/stream_partition_binding.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_session.dart' show buildStreamRecentChapters;
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

const String _seriesId = 'bangumi:8';
const String _chapter1Key = 'bangumi:8:ep:801';
const String _chapter2Key = 'bangumi:8:ep:802';
const String _specialKey = 'bangumi:8:ep:803';
const String _chapter3Key = 'bangumi:8:ep:804';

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

StreamRuleHttpResult _ok(String body, {String? finalUri}) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: finalUri == null ? null : Uri.parse(finalUri),
      ),
    );

Map<String, Object?> _rulePayload({
  required String name,
  required String host,
  bool webview = false,
}) => <String, Object?>{
  ...webview ? <String, Object?>{'useWebview': true} : const <String, Object?>{},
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

CompiledStreamRule _compileRule({
  required String name,
  required String host,
  bool webview = false,
}) {
  final entry = const StreamRuleImporter()
      .importPayload(_rulePayload(name: name, host: host, webview: webview))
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

final class _RuleServer implements StreamRuleHttpClient {
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];
  StreamRequestCancellation? lastCancellation;
  String searchTitle = 'Target Work 第二季';
  String? requiredSearchKeyword;
  String episodeName = '第二季 第1集';
  String videoFile = 'media';
  String? playPageOverride;
  bool failSearch = false;
  String? failSearchHost;
  Completer<void>? gate;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    lastCancellation = cancellation;
    requests.add(request);
    final gate = this.gate;
    if (gate != null) {
      await gate.future;
    }
    if (cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    final uri = request.uri;
    if (failSearch &&
        request.stage == StreamRuleStageKind.search &&
        (failSearchHost == null || uri.host == failSearchHost)) {
      return const StreamRuleHttpResult.failure(
        StreamFetchStatus.httpError,
        statusCode: 500,
      );
    }
    final path = uri.path;
    if (path.endsWith('/search')) {
      final required = requiredSearchKeyword;
      if (required != null && uri.queryParameters['q'] != required) {
        return _ok('<root></root>', finalUri: uri.toString());
      }
      return _ok(
        _searchBody(searchTitle, '/r1/work/1'),
        finalUri: uri.toString(),
      );
    }
    if (path.endsWith('/work/1')) {
      return _ok(_chapterBody(episodeName), finalUri: uri.toString());
    }
    if (path.contains('/play/')) {
      final override = playPageOverride;
      if (override != null) {
        return _ok(override, finalUri: uri.toString());
      }
      final variant = hostVariant(uri.host);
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

  static String hostVariant(String host) =>
      host.startsWith('beta') ? 'beta' : 'alpha';
}

StreamPlayAssetEvidence _strongEvidence(
  StreamMediaLeaseGrant grant, {
  String etag = '"etag-1"',
  String binding = 'binding-1',
}) => StreamPlayAssetEvidence(
  strongEtag: etag,
  etagOrigin: grant.mediaUri.origin,
  etagResourcePath: grant.mediaUri.path,
  confirmedBindingRevision: binding,
);

final class _RecordingLeases {
  StreamPlayAssetEvidence? Function(StreamMediaLeaseGrant grant)?
  evidenceBuilder = _strongEvidence;
  int issued = 0;
  int releaseCalls = 0;
  final List<int> released = <int>[];
  final List<StreamMediaLeaseGrant> grants = <StreamMediaLeaseGrant>[];

  Future<StreamPlayIssuedLease> open(
    StreamMediaLeaseGrant grant, {
    required StreamTransport transport,
    required StreamAddressPolicy addressPolicy,
    required StreamRequestCancellation cancellation,
  }) async {
    final index = ++issued;
    grants.add(grant);
    return StreamPlayIssuedLease(
      uri: Uri.parse(
        'http://127.0.0.1:${4100 + index}/session-$index/media.m3u8',
      ),
      evidence: evidenceBuilder?.call(grant),
      release: () async {
        releaseCalls += 1;
        released.add(index);
      },
    );
  }
}

StreamPlayChapter _chapter({
  required int catalogId,
  required int episodeNumber,
  required String title,
  Future<LogicalEpisodeKey?> Function()? resolveLocal,
  bool nonMain = false,
  StreamEpisodeKind kind = StreamEpisodeKind.episode,
}) {
  final logical = LogicalEpisodeKey(_seriesId, 'bangumi:8:ep:$catalogId');
  return StreamPlayChapter(
    episode: logical,
    resolveLocalEpisode: resolveLocal,
    query: StreamEpisodeQuery(
      aliases: const <String>['Target Work', 'Target Work CN'],
      seasonNumber: 2,
      kind: kind,
      episodeNumber: episodeNumber,
      episodeTitle: title,
    ),
    displayTitle: title,
    seriesTitle: 'Target Work',
    seasonNumber: 2,
    episodeNumber: episodeNumber,
    isNonMainFeature: nonMain,
    duration: const Duration(minutes: 24),
  );
}

List<StreamPlayChapter> _twoChapters() => <StreamPlayChapter>[
  _chapter(
    catalogId: 801,
    episodeNumber: 1,
    title: '第二季 第1集',
  ),
  _chapter(
    catalogId: 802,
    episodeNumber: 2,
    title: '第二季 第2集',
  ),
];

StreamPlayIntent _intent({
  required List<CompiledStreamRule> rules,
  List<StreamPlayChapter>? chapters,
  LogicalEpisodeKey? selected,
  bool autoSelectSource = true,
  String? manualRuleId,
  String? manualRoadName,
  int? startPositionMs,
  Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)?
  onVerifiedPlayback,
}) {
  final list = chapters ?? _twoChapters();
  return StreamPlayIntent(
    workId: _seriesId,
    chapters: list,
    selectedEpisode: selected ?? list.first.episode,
    rules: rules,
    autoSelectSource: autoSelectSource,
    manualRuleId: manualRuleId,
    manualRoadName: manualRoadName,
    startPositionMs: startPositionMs,
    onVerifiedPlayback: onVerifiedPlayback,
  );
}

Future<void> _waitUntil(
  bool Function() condition, {
  String reason = 'condition',
  Duration timeout = const Duration(seconds: 6),
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int milliseconds = 40]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

const List<TrackInfo> _videoTrack = <TrackInfo>[
  TrackInfo(id: '1', type: TrackType.video, isSelected: true),
];

PlaybackState _videoState(
  String uri,
  Duration position, {
  List<TrackInfo> tracks = _videoTrack,
}) => PlaybackState(
  status: PlaybackStatus.playing,
  currentUri: uri,
  position: position,
  duration: const Duration(minutes: 24),
  tracks: tracks,
);

Future<StreamSessionResult> _openWithVideoOutput(
  _Harness h,
  StreamPlayIntent intent, {
  Duration Function(Duration startPosition)? position,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final before = h.backend.openRequests.length;
  final future = h.controller.openStreamPlay(intent);
  await _waitUntil(
    () => h.backend.openRequests.length > before,
    reason: 'stream backend open before output',
  );
  final request = h.backend.openRequests.last;
  final target = position == null
      ? request.startPosition + const Duration(milliseconds: 600)
      : position(request.startPosition);
  h.backend.emitState(_videoState(request.uri, target));
  return future.timeout(timeout);
}

final class _IntClock {
  int nowMs = 0;
  int call() => nowMs;
}

final class _DelayedSidecar extends DanmuApiSidecarClient {
  _DelayedSidecar() : super(baseEndpoint: 'https://fixture.invalid');
  final requests = <int, Completer<DanmuMatchFetchResult?>>{};
  final names = <String>[];
  final seasons = <int?>[];
  final titles = <String>[];

  @override
  Future<bool> ensureSidecarAvailable() async {
    probes++;
    return true;
  }

  int probes = 0;
  int supplements = 0;
  DateTime now = DateTime.utc(2026);
  bool warm = false;
  @override
  bool get isManagedRunning => warm;
  @override
  SidecarLifecycleState get state =>
      warm ? SidecarLifecycleState.running : super.state;

  @override
  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    DanmuSearchContext? context,
    required String sourceId,
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
  }) async {
    supplements++;
    return null;
  }

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context,
    DanmuMatchRun? execution,
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber,
    List<String> extraTitles = const [],
    Duration? deadlineOverride,
  }) {
    names.add(fileName);
    seasons.add(fallbackSeasonNumber);
    titles.addAll(context?.aliases ?? extraTitles);
    return (requests[fallbackEpisodeNumber!] = Completer()).future;
  }

  void finish(int number) {
    requests[number]?.complete(
      DanmuMatchFetchResult(
        label: 'pool',
        episodeId: number,
        serverUrl: baseEndpoint,
        serverLabel: 'fixture',
        comments: [
          DanmakuComment(
            id: 'c$number',
            sourceId: 'danmu_api',
            timestamp: const Duration(seconds: 1),
            text: 'episode $number',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xffffffff,
          ),
        ],
      ),
    );
  }
}

final class _Harness {
  _Harness._({
    required this.root,
    required this.dataDir,
    required this.repo,
    required this.backend,
    required this.leases,
    required this.server,
    required this.controller,
    required this.clock,
  });

  final Directory root;
  final VelaDataDir dataDir;
  final SqliteLibraryRepository repo;
  final MultiSourceTestBackend backend;
  final _RecordingLeases leases;
  final _RuleServer server;
  final VelaPlayerController controller;
  final _IntClock clock;
  int get elapsedMs => clock.nowMs;
  set elapsedMs(int value) => clock.nowMs = value;

  static Future<_Harness> start({
    Future<SqliteLibraryRepository?> Function(SqliteLibraryRepository)? resolvePartitionStore,
    StreamOpenBudgetConfig? budgetConfig,
    BangumiSearchClient? bangumiSearchClient,
    StreamWebViewSniffer? sniffer,
    DanmuApiSidecarClient? sidecar,
  }) async {
    final root = await Directory.systemTemp.createTemp('vela-i3-');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': root.path,
    });
    final repo = await SqliteLibraryRepository.open(dataDir);
    final backend = MultiSourceTestBackend();
    final leases = _RecordingLeases();
    final server = _RuleServer();
    final clock = _IntClock();
    final controller = VelaPlayerController(
      playerBackend: backend,
      runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: sidecar == null
          ? ControlCenterFakeDanmakuPipeline()
          : VelaDanmakuPipeline(
              sidecarClient: sidecar,
              clock: sidecar is _DelayedSidecar ? () => sidecar.now : null,
              userDanmakuDir: p.join(root.path, 'danmaku'),
              offlineArchive: FileOfflineDanmakuArchive(repo),
            ),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      bangumiSearchClient: bangumiSearchClient,
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo,
      credentialStore: MemoryCredentialStore(),
      dataDir: dataDir,
      watchElapsedMs: clock.call,
      nowUtc: () => DateTime.utc(2026, 12, 17, 12),
      streamHttpClient: server,
      streamPartitionBinding: resolvePartitionStore == null
          ? null
          : StreamPartitionBinding(repositoryResolver: () => resolvePartitionStore(repo)),
      streamLeaseFactory: leases.open,
      streamBudgetConfig:
          budgetConfig ??
          const StreamOpenBudgetConfig(
            queryTimeout: Duration(seconds: 2),
            resolveTimeout: Duration(seconds: 2),
            outputTimeout: Duration(seconds: 2),
            totalTimeout: Duration(seconds: 5),
            feedbackDelay: Duration(milliseconds: 50),
          ),
      streamClock: () => DateTime.utc(2026, 12, 17, 12),
      streamWebViewSniffer: sniffer,
    );
    await controller.initialize();
    return _Harness._(
      root: root,
      dataDir: dataDir,
      repo: repo,
      backend: backend,
      leases: leases,
      server: server,
      controller: controller,
      clock: clock,
    );
  }

  Future<void> close() async {
    await controller.closeWindow();
    controller.dispose();
    await _settle(10);
    await backend.dispose();
    await repo.close();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  }
}

String _recentStreamLocator(String episodeKey) =>
    'vela-stream://${Uri.encodeComponent(_seriesId)}/'
    '${Uri.encodeComponent(episodeKey)}';

RecentWatchEntry _recentStreamEntry({
  String episodeKey = _chapter2Key,
  String displayTitle = 'Target Work 第二季 第2集',
  Duration lastPosition = const Duration(seconds: 30),
  int? episodeNumber = 2,
}) => RecentWatchEntry(
  locator: _recentStreamLocator(episodeKey),
  displayTitle: displayTitle,
  episodeKey: episodeKey,
  lastPosition: lastPosition,
  duration: const Duration(minutes: 24),
  lastOpenedAt: DateTime.utc(2026, 12, 17, 12),
  bangumiSubjectId: 8,
  seriesKey: _seriesId,
  episodeNumber: episodeNumber,
  bangumiChineseTitle: 'Target Work 第二季',
);

Future<void> _seedStreamRuleSnapshot(
  _Harness h,
  CompiledStreamRule rule, {
  bool enabled = true,
}) async {
  final binding = StreamSourceSnapshotBinding(
    repositoryResolver: () async => h.repo,
  );
  final saved = await binding.writeRuleSnapshot(
    StreamRuleBindingSnapshot(
      rules: <StreamRuleStoredRule>[
        StreamRuleStoredRule(
          document: rule.document,
          enabled: enabled,
          compiled: rule,
        ),
      ],
    ).toJsonString(),
  );
  expect(saved, isTrue, reason: 'seed workspace:stream_rules snapshot');
}

Future<({StreamIdentity identity, int positionMs})> _prepareEpisode2Progress(
  _Harness h,
  CompiledStreamRule rule, {
  Duration position = const Duration(seconds: 30),
}) async {
  h.server.episodeName = '第二季 第2集';
  final episode2 = LogicalEpisodeKey(_seriesId, _chapter2Key);
  final first = await _openWithVideoOutput(
    h,
    _intent(rules: <CompiledStreamRule>[rule], selected: episode2),
  );
  expect(first.opened, isTrue);
  final identity = h.controller.multiSourcePlayback.activePartitionIdentity;
  expect(identity, isNotNull);
  final tempUri = h.backend.openRequests.last.uri;
  h.elapsedMs = position.inMilliseconds;
  h.backend.emitState(_videoState(tempUri, position));
  await _settle(80);
  await h.controller.multiSourcePlayback.drainPendingCommits();
  await h.controller.closeCurrentMedia().timeout(const Duration(seconds: 10));
  await _waitUntil(
    () => h.leases.releaseCalls == 1,
    reason: 'first recent-prep lease release',
  );
  final saved = await h.repo.readStreamProgress(identity!);
  expect(saved, isNotNull);
  expect(saved!.positionMs, greaterThanOrEqualTo(position.inMilliseconds));
  return (identity: identity, positionMs: saved.positionMs);
}

Future<({StreamIdentity identity, int positionMs})>
_prepareQ3Episode2Progress(_Harness h, CompiledStreamRule rule) async {
  const seriesId = 'bangumi:900201';
  const episodeKey = 'bangumi:900201:ep:90020102';
  final episode = LogicalEpisodeKey(seriesId, episodeKey);
  h.server
    ..searchTitle = '星 海&+ S2'
    ..requiredSearchKeyword = '星 海&+'
    ..episodeName = '第2集';
  final chapter = StreamPlayChapter(
    episode: episode,
    query: const StreamEpisodeQuery(
      aliases: <String>['星 海&+', '星 海&+ S2'],
      seasonNumber: 2,
      kind: StreamEpisodeKind.episode,
      episodeNumber: 2,
      episodeTitle: '第2集',
    ),
    displayTitle: '第2集',
    seriesTitle: '星 海&+ S2',
    seasonNumber: 2,
    episodeNumber: 2,
    duration: const Duration(milliseconds: 85000),
  );
  final first = await _openWithVideoOutput(
    h,
    StreamPlayIntent(
      workId: seriesId,
      chapters: <StreamPlayChapter>[chapter],
      selectedEpisode: episode,
      rules: <CompiledStreamRule>[rule],
    ),
  );
  expect(first.opened, isTrue);
  final identity = h.controller.multiSourcePlayback.activePartitionIdentity;
  expect(identity, isNotNull);
  final tempUri = h.backend.openRequests.last.uri;
  h.elapsedMs = 23300;
  h.backend.emitState(
    PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: tempUri,
      position: const Duration(milliseconds: 23300),
      duration: const Duration(milliseconds: 85000),
      tracks: _videoTrack,
    ),
  );
  await _settle(80);
  await h.controller.multiSourcePlayback.drainPendingCommits();
  await h.controller.closeCurrentMedia().timeout(const Duration(seconds: 10));
  await _waitUntil(
    () => h.leases.releaseCalls == 1,
    reason: 'q3 recent-prep lease release',
  );
  final saved = await h.repo.readStreamProgress(identity!);
  expect(saved, isNotNull);
  expect(saved!.positionMs, greaterThanOrEqualTo(23300));
  return (identity: identity, positionMs: saved.positionMs);
}

final _testTokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData(useMaterial3: true),
  home: VelaAppearanceScope(
    tokens: _testTokens,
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
  'name': 'Test Show Season 2',
  'name_cn': '测试作品 第二季',
  'eps': 2,
  'images': <String, Object?>{'common': 'https://lain.bgm.tv/cover/$id.jpg'},
};

MockClient _discoveryClient(List<String> requests) =>
    MockClient((request) async {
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
      if (request.url.path.contains('calendar')) return _json(<Object?>[]);
      return http.Response('not found', 404);
    });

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

// Shared production-session fixtures for stream_prefetch_bridge_test.dart.
final streamFixtures = (
  start: _Harness.start,
  sidecar: _DelayedSidecar.new,
  chapter: _chapter,
  rule: _compileRule,
  intent: _intent,
  open: _openWithVideoOutput,
  video: _videoState,
  wait: _waitUntil,
);

void main() {
  for (final close in [false, true]) {
    test('failed search after shutdown close=$close', () async {
      final h = await _Harness.start();
      final gate = h.server.gate = Completer<void>();
      try {
        h.server.failSearch = true;
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final pending = h.controller.openStreamPlay(_intent(rules: [rule]));
        await _waitUntil(() => h.server.requests.isNotEmpty, reason: 'pending search');
        expect(h.controller.activeToast, isNull);
        final closing = close ? h.controller.closeWindow() : null;
        gate.complete();
        final result = await pending.timeout(const Duration(seconds: 10));
        await closing;
        final toast = h.controller.activeToast;
        expect(h.server.requests, hasLength(1));
        expect(h.leases.issued, 0);
        expect(h.backend.openRequests, isEmpty);
        if (close) {
          expect(toast, isNull);
        } else {
          expect(result.outcome, StreamSessionOutcome.failed);
          expect(toast?.onAction, isNotNull);
        }
      } finally {
        if (!gate.isCompleted) gate.complete();
        await h.close();
      }
    });
  }

  test('Helium manual numbering keeps identity, special and feature evidence', () {
    const original = StreamEpisodeQuery(
      aliases: ['Work'], primaryTitle: 'Work Part.2', partNumber: 2,
      seasonNumber: 2, episodeNumber: 29, seasonEpisodeNumber: 1,
      singleFeature: true, confirmedSpecialSort: true, mergedEpisodeNumber: 17,
    );
    for (final number in [1, 29]) {
      final query = StreamSessionBinding.confirmedQuery(original, number);
      expect(query.episodeNumber, number);
      expect(query.seasonEpisodeNumber, isNull);
      expect(query.partNumber, 2);
      expect(query.primaryTitle, original.primaryTitle);
      expect(query.singleFeature, isTrue);
      expect(query.confirmedSpecialSort, isTrue);
      expect(query.mergedEpisodeNumber, 17);
      expect(query.numberingConfirmed, isTrue);
    }
  });

  test('Helium reselecting a rebuilt work preserves only its own offset', () {
    StreamRuleSearchItem item(String path) => StreamRuleSearchItem(
      name: 'Work', url: Uri.https('example.invalid', path), id: 'same',
    );
    final key = StreamPlaybackState.numberingKey;
    final offsets = {key(item('/a')): 16};
    expect(offsets[key(item('/a'))], 16);
    expect(offsets[key(item('/b'))], isNull);
    expect(key(const StreamRuleSearchItem(name: 'Work', id: 'id')), 'id');
    expect(key(const StreamRuleSearchItem(name: 'Work', source: 'src')), 'src');
    expect(key(const StreamRuleSearchItem(name: 'Work')), 'Work');
    expect(key(null), isNull);
  });
  for (final mode in StreamSourceMode.values) {
    test('Q12-14 local and online catalogue transitions: $mode', () async {
      final h = await _Harness.start();
      addTearDown(h.close);
      final now = DateTime.utc(2026);
      final files = <int, SourceItemRef>{};
      await h.repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'disk',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'disk',
            baseUri: Uri.directory(h.root.path),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(canonicalId: 'local-p1', displayTitle: 'Local P1', createdAt: now, updatedAt: now),
        );
        for (final n in [1, 3]) {
          final file = File(p.join(h.root.path, 'episode-$n.mkv'))..writeAsStringSync('fixture$n');
          final source = files[n] = SourceItemRef(
            endpointId: 'disk',
            providerItemId: 'item$n',
            kind: MediaSourceKind.localFile,
            locator: file.path,
            seriesCanonicalId: 'local-p1',
            episodeKey: 'ep$n',
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'disk',
              scanSessionId: 'scan$n',
              items: [
                (
                  item: source,
                  facts: SourceItemFacts(
                    sourceKey: source.key,
                    availability: SourceItemAvailability.available,
                    directPlay: true,
                  ),
                  metadata: EpisodeMetadataPatch(
                    seriesCanonicalId: 'local-p1',
                    episodeKey: 'ep$n',
                    title: 'Local episode $n',
                    episodeNumber: n,
                    durationMs: 1440000,
                  ),
                ),
              ],
            ),
          );
        }
      });
      LogicalEpisodeKey local(int n) => LogicalEpisodeKey('local-p1', 'ep$n');
      final chapters = [
        for (var n = 1; n <= 3; n++)
          _chapter(
            catalogId: 800 + n,
            episodeNumber: n,
            title: '第二季 第$n集',
            resolveLocal: () async => files.containsKey(n) ? local(n) : null,
          ),
      ];
      final intent = StreamPlayIntent(
        workId: _seriesId,
        chapters: chapters,
        selectedEpisode: chapters.first.episode,
        rules: [_compileRule(name: 'P1 mixed', host: 'alpha')],
        sourceMode: mode,
        initialLocalTarget: mode == StreamSourceMode.onlineOnly ? null : (episode: local(1), source: files[1]!),
      );
      if (mode != StreamSourceMode.onlineOnly) {
        await h.controller.workspaceLibrary.recordOpened(local(1), now, positionMs: 600000,
            durationMs: 1440000, source: files[1]!.key);
      }
      final initial = mode == StreamSourceMode.onlineOnly
          ? await _openWithVideoOutput(h, intent)
          : await h.controller.openStreamPlay(intent);
      expect(initial.opened, isTrue, reason: initial.message);
      if (mode != StreamSourceMode.onlineOnly) {
        expect(h.backend.openRequests.single.startPosition.inSeconds, inInclusiveRange(595, 600));
      }
      expect(h.controller.localQueueSnapshot().length, 3);
      for (final n in [2, 3]) {
        h.server.episodeName = '第二季 第$n集';
        final next = h.controller.playNextLocalEpisode();
        if (mode == StreamSourceMode.localOnly) {
          await next;
          expect(h.controller.localQueueSnapshot().currentIndex, 0);
          expect(h.server.requests, isEmpty);
          expect(
            h.controller.streamPlaybackSession.streamSessionBinding.navigationResult.value!.message,
            contains('仅本地'),
          );
          break;
        }
        await _waitUntil(() => h.backend.openRequests.length == n);
        h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
        await next;
        final queue = h.controller.localQueueSnapshot();
        expect(queue.currentIndex, n - 1);
        expect(queue.current!.logicalEpisodeKey, chapters[n - 1].episode);
        expect(
          queue.current!.item.kind,
          n == 3 && mode == StreamSourceMode.localFirst
              ? MediaSourceKind.localFile
              : MediaSourceKind.communityExtension,
        );
      }
    });
  }

  Future<(_Harness, RecentWatchEntry)> recentQueue(bool sparse, {Future<void> Function()? beforeCatalog, bool offline = false}) async {
    final h = await _Harness.start(
      bangumiSearchClient: HttpBangumiSearchClient(
        client: MockClient((request) async {
          if (request.url.path == '/v0/episodes') await beforeCatalog?.call();
          if (offline) return http.Response('offline', 404);
          if (request.url.path == '/v0/episodes') {
            return _json({
              'total': 12,
              'data': [
                for (var n = 1; n <= 12; n++) {'id': 800 + n, 'type': 0, 'sort': n, 'name': 'Ep$n', 'name_cn': '第$n集'},
              ],
            });
          }
          return _json({
            'id': 88001,
            'type': 2,
            'name': 'Target Work Season 2',
            'name_cn': 'Target Work 第二季',
            'eps': 12,
          });
        }),
      ),
    );
    await _seedStreamRuleSnapshot(h, _compileRule(name: 'Alpha Rule', host: 'alpha'));
    RecentWatchEntry entry(int number) {
      final key = LogicalEpisodeKey('bangumi:88001', 'bangumi:88001:ep:${800 + number}');
      return RecentWatchEntry(
        locator: encodeStreamRecentLocator(key),
        displayTitle: '第$number集',
        episodeKey: key.episodeKey,
        episodeNumber: number,
        lastPosition: Duration.zero,
        duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.utc(2026),
        bangumiSubjectId: 88001,
        bangumiChineseTitle: 'Target Work 第二季',
      );
    }

    final first = entry(1);
    await h.controller.historyStore.upsert(first);
    if (sparse) {
      for (final n in [4, 9]) {
        await h.controller.historyStore.upsert(entry(n));
      }
    }
    return (h, first);
  }

  for (final action in ['local', 'preparing', 'series', 'cancel', 'close', 'second', 'resume', 'offline']) {
    test('recent preflight: $action', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final nextEntered = Completer<void>(), nextRelease = Completer<void>();
      final (h, first) = await recentQueue(false, offline: action == 'offline', beforeCatalog: () {
        if (!entered.isCompleted) {
          entered.complete();
          return release.future;
        }
        if (!nextEntered.isCompleted) nextEntered.complete();
        return nextRelease.future;
      });
      addTearDown(h.close);
      final c = h.controller;
      final session = c.streamPlaybackSession;
      final requests = h.backend.openRequests;
      final path = p.join(h.root.path, 'B.mkv');
      if (action == 'local' || action == 'close') {
        c.playbackQueueCoordinator.setLocalPlaylist([path, 'C.mkv'], path);
        if (action == 'close') await c.playLocalQueueIndex(0);
      }
      final initial = session.generation;
      final a = c.openRecentEntry(first);
      await entered.future;
      Future<void> confirm(Future<void> open, String key) async {
        await _waitUntil(() => requests.isNotEmpty);
        h.backend.emitState(_videoState(requests.single.uri, const Duration(seconds: 1)));
        await open;
        expect(requests, hasLength(1));
        expect(c.localQueueSnapshot().current?.logicalEpisodeKey?.episodeKey, key);
      }

      Future<void> finishConfirmedEntry() async {
        // dispose schedules a final write. Finish the winning entry before
        // the fixture closes SQLite and removes its temporary directory.
        final partition = c.multiSourcePlayback.activePartitionIdentity!;
        await c.closeCurrentMedia();
        expect((await h.repo.readStreamProgress(partition))?.positionMs, 1000);
      }

      if (action == 'resume' || action == 'offline') {
        release.complete();
        await confirm(a, first.episodeKey);
        expect(c.localQueueSnapshot().length, action == 'offline' ? 1 : 12);
        await finishConfirmedEntry();
        return;
      }
      Future<void>? b;
      switch (action) {
        case 'local':
          await c.playLocalQueueIndex(0);
          expect(requests.single.uri, path);
          expect(c.playbackState.currentUri, path);
          expect(c.localQueueSnapshot().current?.item.locator, path);
        case 'preparing':
          h.server.gate = nextRelease;
          final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
          b = c.openStreamPlay(_intent(rules: [rule])).then((result) => expect(result.opened, isTrue));
          await _waitUntil(() => h.server.requests.isNotEmpty);
          h.server.gate = null;
          expect(session.streamPlayPhase.value, isNotNull);
          expect(session.generation, initial);
        case 'series':
          await c.openSeriesAction('missing-series');
          expect(session.generation, initial);
        case 'cancel':
          c.cancelPendingStreamPlay();
        case 'close':
          expect(requests.single.uri, path);
          await c.closeCurrentMedia();
          expect(c.currentItem, isNull);
        case 'second':
          b = c.openRecentEntry(_recentStreamEntry(episodeKey: _chapter1Key, episodeNumber: 1));
          await nextEntered.future;
          expect(session.generation, initial);
      }
      final queue = c.localQueueSnapshot();
      final before = requests.toList();
      final uri = c.playbackState.currentUri;
      final phase = session.streamPlayPhase.value;
      final toast = c.activeToast;
      final attempt = session.streamSessionBinding.attempt;
      final state = (c.statusMessage, c.playbackState.status, c.lastStreamIntent, h.server.requests.length);
      release.complete();
      await a;
      expect(requests, before);
      expect(c.playbackState.currentUri, uri);
      expect(c.localQueueSnapshot().currentIndex, queue.currentIndex);
      expect(c.localQueueSnapshot().entries.map((e) => e.item), queue.entries.map((e) => e.item));
      expect(session.streamPlayPhase.value, phase);
      expect(c.activeToast, same(toast));
      expect(session.streamSessionBinding.attempt, attempt);
      expect((c.statusMessage, c.playbackState.status, c.lastStreamIntent, h.server.requests.length), state);
      if (b != null) {
        nextRelease.complete();
        await confirm(b, _chapter1Key);
        await finishConfirmedEntry();
      }
    });
  }

  test('recent preflight: missing rules cannot replace newer error', () async {
    final h = await _Harness.start();
    addTearDown(h.close);
    final c = h.controller;
    final a = c.openRecentEntry(_recentStreamEntry());
    await c.openRecentEntry(_recentStreamEntry(episodeKey: ''));
    final failure = c.activeToast;
    final status = c.statusMessage;
    expect(failure?.subtitle, contains('记录无效'));
    await a;
    expect(c.activeToast, same(failure));
    expect(c.statusMessage, status);
    expect(c.currentItem, isNull);
    expect(h.backend.openRequests, isEmpty);
  });

  testWidgets('Q06 natural EOF from recent playback advances verified EP02 output', (tester) async {
    final (h, first) = (await tester.runAsync(() => recentQueue(false)))!;
    Future<void> waitFor(bool Function() predicate) async {
      for (var i = 0; i < 200 && !predicate(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(predicate(), isTrue);
    }

    try {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      await tester.pumpWidget(VelaDesktopApp(controller: h.controller, disposeController: false));
      await _pumpAsync(tester);
      final open = h.controller.openRecentEntry(first);
      await waitFor(() => h.backend.openRequests.isNotEmpty);
      final uri = h.backend.openRequests.single.uri;
      h.backend.emitState(_videoState(uri, const Duration(seconds: 1)));
      final binding = h.controller.streamPlaybackSession.streamSessionBinding;
      await waitFor(() => binding.confirmedIntent != null);
      await open;
      h.server.episodeName = '第二季 第2集';
      h.backend.emitState(
        PlaybackState(
          status: PlaybackStatus.completed,
          currentUri: uri,
          position: const Duration(minutes: 24),
          duration: const Duration(minutes: 24),
          tracks: _videoTrack,
        ),
      );
      await waitFor(() => h.backend.openRequests.length == 2);
      h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 2)));
      await waitFor(() => binding.navigationResult.value?.opened == true);
      expect(h.controller.localQueueSnapshot().currentIndex, 1);
      expect(h.controller.localQueueSnapshot().length, 12);
      expect(h.controller.playbackState.position, const Duration(seconds: 2));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      var closed = false;
      // Pump both the widget clock and real I/O until the whole fixture is closed.
      final closing = h.close().whenComplete(() => closed = true);
      await waitFor(() => closed);
      await closing;
      await tester.binding.setSurfaceSize(null);
    }
  });

  for (final sparse in [false, true]) {
    test('Q01-03 recent history ($sparse) joins 12 catalogue IDs and advances to EP02', () async {
      final (h, first) = await recentQueue(sparse);
      addTearDown(h.close);
      final open = h.controller.openRecentEntry(first);
      await _waitUntil(() => h.backend.openRequests.isNotEmpty);
      h.backend.emitState(_videoState(h.backend.openRequests.single.uri, const Duration(seconds: 1)));
      await open;
      final queue = h.controller.localQueueSnapshot();
      expect(queue.entries.map((e) => e.logicalEpisodeKey?.episodeKey), [
        for (var n = 1; n <= 12; n++) 'bangumi:88001:ep:${800 + n}',
      ]);
      expect(queue.next?.logicalEpisodeKey?.episodeKey, 'bangumi:88001:ep:802');
      expect(h.controller.playbackQueueCoordinator.nextAutoPlayIndex(), 1);
      h.server.episodeName = '第二季 第2集';
      final next = h.controller.playNextLocalEpisode(respectSkipNonMainFeature: true);
      await _waitUntil(() => h.backend.openRequests.length == 2);
      h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
      await next;
      expect(h.controller.localQueueSnapshot().currentIndex, 1);
      expect(h.controller.localQueueSnapshot().length, 12);
      expect(h.leases.released, [1]);
    });
  }

  test('Q08 ambiguity returns selectionRequired without opening the wrong season', () async {
    final h = await _Harness.start();
    addTearDown(h.close);
    final rule = _compileRule(name: 'P1 season', host: 'alpha');
    expect((await _openWithVideoOutput(h, _intent(rules: [rule]))).opened, isTrue);
    h.server.searchTitle = 'Target Work';
    h.server.episodeName = '第2集';
    await h.controller.playNextLocalEpisode();
    final binding = h.controller.streamPlaybackSession.streamSessionBinding;
    expect(binding.navigationResult.value?.outcome, StreamSessionOutcome.selectionRequired);
    expect(binding.navigationResult.value?.message, contains('确认'));
    expect(binding.confirmedIntent!.selectedEpisode.episodeKey, _chapter1Key);
    expect(binding.lastIntent!.selectedEpisode.episodeKey, _chapter2Key);
    expect(h.backend.openRequests, hasLength(1));
    expect(h.leases.issued, 1);
  });

  test('only rejected definitions produce the rule compatibility message', () async {
    final h = await _Harness.start();
    addTearDown(h.close);
    final valid = _compileRule(name: 'Alpha', host: 'alpha');
    final broken = CompiledStreamRule(
      document: valid.document,
      stages: const {},
      baseUri: valid.baseUri,
      diagnostics: const [StreamRuleDiagnostic(code: 'missing_stage', message: 'missing search')],
    );
    final result = await h.controller.openStreamPlay(_intent(rules: [broken]));
    expect(result.message, '播放规则不可用或版本不兼容');
    expect(h.server.requests, isEmpty);
    final empty = await h.controller.openStreamPlay(_intent(rules: []));
    expect(empty.message, isNot(contains('版本不兼容')));
    h.server.searchTitle = '';
    final runtime = await h.controller.openStreamPlay(_intent(rules: [valid]));
    expect(runtime.opened, isFalse);
    expect(runtime.message, isNot(contains('版本不兼容')));
    expect(h.server.requests, isNotEmpty);
  });

  test('navigation replaces disabled rules and never reuses the previous road', () async {
    final h = await _Harness.start();
    addTearDown(h.close);
    final a = _compileRule(name: 'Alpha', host: 'alpha');
    final b = _compileRule(name: 'Beta', host: 'beta');
    final binding = h.controller.streamPlaybackSession.streamSessionBinding;
    binding.readEnabledRules = () async => [b];
    expect((await _openWithVideoOutput(h, _intent(rules: [a]))).opened, isTrue);
    h.server.requests.clear();
    h.server.episodeName = '第二季 第2集';
    final next = h.controller.playNextLocalEpisode();
    await _waitUntil(() => h.backend.openRequests.length == 2);
    h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
    await next;
    expect(h.server.requests.map((r) => r.uri.host).toSet(), {b.baseUri!.host});
    expect(binding.roads.keys, [b.document.id]);
  });

  for (final mode in ['reuse', 'fallback', 'locked', 'once']) {
    test('Q07 current source first, $mode', () async {
      final h = await _Harness.start();
      addTearDown(h.close);
      final rules = [
        for (final name in ['alpha', 'beta', 'gamma']) _compileRule(name: 'P1 $name $mode', host: name),
      ];
      final first = await _openWithVideoOutput(
        h,
        _intent(rules: rules, manualRuleId: ['locked', 'once'].contains(mode) ? rules.first.document.id : null, autoSelectSource: mode != 'locked'),
      );
      expect(first.opened, isTrue);
      final host = rules
          .singleWhere((r) => first.openedSource!.endpointId == 'stream-rule:${r.document.id}')
          .baseUri!
          .host;
      h.server.requests.clear();
      h.server.episodeName = '第二季 第2集';
      h.server.failSearch = mode != 'reuse';
      h.server.failSearchHost = host;
      final next = h.controller.playNextLocalEpisode();
      if (mode != 'locked') {
        await _waitUntil(() => h.backend.openRequests.length == 2);
        h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
      }
      await next;
      final result = h.controller.streamPlaybackSession.streamSessionBinding.navigationResult.value!;
      expect(result.opened, mode != 'locked');
      expect(h.server.requests.first.uri.host, host);
      expect(h.server.requests.map((r) => r.uri.host).toSet().length, ['fallback', 'once'].contains(mode) ? greaterThan(1) : equals(1));
      if (mode == 'locked') {
        expect(result.message, isNotEmpty);
        expect(h.controller.localQueueSnapshot().currentIndex, 0);
        expect(h.leases.issued, 1);
      }
    });
  }

  test('Q15-17 duplicate target coalesces, explicit EP03 beats pending EP02 and stale EOF', () async {
    final h = await _Harness.start();
    addTearDown(h.close);
    final chapters = [..._twoChapters(), _chapter(catalogId: 804, episodeNumber: 3, title: '第二季 第3集')];
    expect(
      (await _openWithVideoOutput(
        h,
        _intent(
          rules: [_compileRule(name: 'Alpha Rule', host: 'alpha')],
          chapters: chapters,
        ),
      )).opened,
      isTrue,
    );
    final gate = h.server.gate = Completer<void>();
    final initial = h.server.requests.length;
    final pending = h.controller.playNextLocalEpisode();
    await _waitUntil(() => h.server.requests.length > initial);
    final token = h.server.lastCancellation!;
    await h.controller.playNextLocalEpisode();
    expect(token.isCancelled, isFalse);
    h.server.gate = null;
    h.server.episodeName = '第二季 第3集';
    final winner = h.controller.playLocalQueueIndex(2);
    await h.controller.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    await _waitUntil(() => token.isCancelled);
    gate.complete();
    await _waitUntil(() => h.backend.openRequests.length == 2);
    h.backend.emitState(_videoState(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
    await Future.wait([pending, winner]);
    expect(h.controller.localQueueSnapshot().currentIndex, 2);
    expect(h.leases.releaseCalls, 1);
    expect(h.controller.historyStore.entries.any((e) => e.episodeKey == _chapter2Key), isFalse);
    await h.controller.closeCurrentMedia();
    expect(h.leases.releaseCalls, 2);
  });

  testWidgets('episode 52 history preserves series and official Hero replaces a stale candidate', (tester) async {
    const series = '药屋少女的呢喃 第三季';
    const episode = '最后一册';
    final entry = await tester.runAsync(() async {
      final h = await _Harness.start();
      try {
        h.server
          ..searchTitle = series
          ..episodeName = '第三季 第52集';
        final chapter = StreamPlayChapter(
          episode: LogicalEpisodeKey(_seriesId, _chapter1Key),
          subjectId: 8,
          query: const StreamEpisodeQuery(
            aliases: [series], seasonNumber: 3, episodeNumber: 52, episodeTitle: episode,
          ),
          displayTitle: episode,
          seriesTitle: series,
          seasonNumber: 3,
          episodeNumber: 52,
        );
        final result = await _openWithVideoOutput(h, _intent(
          rules: [_compileRule(name: 'Alpha Rule', host: 'alpha')],
          chapters: [chapter],
        ));
        expect(result.opened, isTrue);
        for (final seconds in [10, 22, 36]) {
          h.elapsedMs = seconds * 1000;
          h.backend.emitState(_videoState(h.backend.openRequests.last.uri, Duration(seconds: seconds)));
          await _settle(80);
          await h.controller.multiSourcePlayback.drainPendingCommits();
        }
        await h.controller.closeCurrentMedia();
        final saved = h.controller.historyStore.entries.singleWhere((e) => e.episodeKey == _chapter1Key);
        return RecentWatchEntry.fromJson(jsonDecode(jsonEncode(saved.toJson())))!;
      } finally {
        await h.close();
      }
    });
    expect(entry!.seriesTitle, series);
    expect(entry.episodeTitle, episode);
    expect(entry.episodeNumber, 52);
    expect(entry.streamSubject(8).nameCn, series);
    final legacy = RecentWatchEntry.fromJson(entry.toJson()..remove('bangumiChineseTitle'))!;
    expect(legacy.streamSubject(8).name, isEmpty);
    expect(legacy.streamSubject(8).nameCn, isEmpty);
    final offline = buildStreamRecentChapters(
      [legacy], legacy, LogicalEpisodeKey(_seriesId, _chapter1Key),
    ).single;
    expect(offline.seriesTitle, isEmpty);
    expect(offline.query.aliases, isNot(contains(episode)));
    final detail = BangumiSubjectDetail(subjectId: 8, name: '薬屋のひとりごと 第3期', nameCn: series);
    for (final subject in [
      entry.streamSubject(8),
      legacy.streamSubject(8),
      const BangumiSubjectCandidate(id: 8, name: episode, nameCn: episode),
    ]) {
      final model = await loadStreamWorkDetail(
        store: BangumiDiscoveryStore(client: HttpBangumiSearchClient(client: _discoveryClient([]))),
        subject: subject, subjectDetail: detail,
      );
      expect(model.title, series);
      await tester.pumpWidget(MaterialApp(home: WorkDetailView(model: model)));
      await tester.pump();
      expect(find.text(series), findsOneWidget);
      expect(find.text(episode), findsNothing);
    }
  });

  test(
    'D1 cancelled unconfirmed handoff never mounts or archives the pool',
    () async {
      final sidecar = _DelayedSidecar();
      final h = await _Harness.start(sidecar: sidecar);
      final pipeline = h.controller.danmakuPipeline as VelaDanmakuPipeline;
      try {
        final open = h.controller.openStreamPlay(
          _intent(
            rules: [_compileRule(name: 'Alpha Rule', host: 'alpha')],
          ),
        );
        await _waitUntil(
          () =>
              sidecar.requests.containsKey(1) &&
              h.backend.openRequests.isNotEmpty,
        );
        sidecar.finish(1);
        await _settle(150);
        final beforeCancel = pipeline.totalMergedCount;
        h.controller.cancelPendingStreamPlay();
        expect((await open).opened, isFalse);
        await _settle(60);
        expect(beforeCancel, 0);
        expect(pipeline.mergedComments, isEmpty);
        expect(
          await FileOfflineDanmakuArchive(h.repo).listAllEntries(),
          isEmpty,
        );
      } finally {
        await h.close();
      }
    },
  );

  test(
    'D1 replay without a detail route reuses the unique local catalog mapping',
    () async {
      final sidecar = _DelayedSidecar();
      final h = await _Harness.start(sidecar: sidecar);
      const root = 'local-anime';
      const ep = 's02e01';
      try {
        final now = DateTime.utc(2026);
        final ref = SourceItemRef(
          endpointId: 'library',
          providerItemId: 'file',
          kind: MediaSourceKind.localFile,
          seriesCanonicalId: root,
          episodeKey: ep,
          locator: p.join(h.root.path, 'local.mkv'),
        );
        await h.repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'library',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'Library',
              baseUri: h.root.uri,
              enabled: true,
            ),
          );
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: root,
              displayTitle: 'Target Work',
              externalIds: const {'bangumi': '8'},
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'library',
              scanSessionId: '1',
              items: [
                (
                  item: ref,
                  facts: SourceItemFacts(
                    sourceKey: ref.key,
                    availability: SourceItemAvailability.available,
                    directPlay: true,
                    seasonNumber: 2,
                    episodeNumber: 1,
                  ),
                  metadata: EpisodeMetadataPatch(
                    seriesCanonicalId: root,
                    episodeKey: ep,
                    seasonNumber: 2,
                    episodeNumber: 1,
                  ),
                ),
              ],
            ),
          );
          await tx.setPreference(
            root,
            const SeriesPreference(danmakuOffsetMs: 422),
          );
        });
        final pipeline = h.controller.danmakuPipeline as VelaDanmakuPipeline;
        await pipeline.applyRemoteArchiveComments(
          mediaCanonicalId: root,
          episodeKey: ep,
          comments: const [
            DanmakuComment(
              id: 'local',
              sourceId: 'danmu_api',
              timestamp: Duration(seconds: 2),
              text: 'local episode',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xffffffff,
            ),
          ],
          label: 'local',
          serverUrl: sidecar.baseEndpoint,
          serverLabel: 'fixture',
          episodeId: 9,
        );
        pipeline.advanceSessionGeneration();
        sidecar.warm = true;
        for (var i = 1; i <= 2; i++) {
          if (i == 2) sidecar.now = sidecar.now.add(const Duration(days: 10));
          final open = h.controller.openStreamPlay(
            _intent(
              rules: [_compileRule(name: 'Alpha Rule', host: 'alpha')],
            ),
          );
          await _waitUntil(() => h.backend.openRequests.length == i);
          final request = h.backend.openRequests.last;
          await _settle(50);
          h.backend.emitState(
            _videoState(request.uri, Duration(seconds: 2 * i)),
          );
          final result = await open;
          expect(result.opened, isTrue, reason: 'open $i: ${result.outcome}');
          expect(h.controller.seriesPreference.activeSeriesId, root);
          await _waitUntil(() => pipeline.totalMergedCount > 0);
          expect(pipeline.mergedComments.single.text, 'local episode');
          expect(
            pipeline.currentSources
                .singleWhere((s) => s.sourceId == 'danmu_api')
                .offset
                .inMilliseconds,
            422,
          );
          expect(
            pipeline.lastRestoreDecision?.status,
            i == 1
                ? OfflineArchiveRestoreStatus.freshComplete
                : OfflineArchiveRestoreStatus.staleComplete,
          );
          await pumpEventQueue();
          expect(sidecar.supplements, 0);
          expect(sidecar.probes, 0);
          expect(sidecar.names, isEmpty);
          await h.controller.closeCurrentMedia();
        }
      } finally {
        await h.close();
      }
    },
  );

  for (final disabled in [false, true]) {
    test(
      'D1 projected library key and preference before route disabled=$disabled',
      () async {
        final sidecar = _DelayedSidecar();
        final h = await _Harness.start(sidecar: sidecar);
        final pipeline = h.controller.danmakuPipeline as VelaDanmakuPipeline;
        final gate = h.server.gate = Completer<void>();
        const root = 'library-root';
        const episode = 's02e01';
        try {
          await h.controller.saveSeriesPreference(
            root,
            SeriesPreference(danmakuOffsetMs: 347, danmakuEnabled: !disabled),
          );
          if (!disabled) {
            await pipeline.applyRemoteArchiveComments(
              mediaCanonicalId: root,
              episodeKey: episode,
              comments: const [
                DanmakuComment(
                  id: 'a',
                  sourceId: 'danmu_api',
                  timestamp: Duration(seconds: 2),
                  text: 'local',
                  mode: DanmakuMode.scrollRtl,
                  colorArgb: 0xffffffff,
                ),
              ],
              label: 'cached',
              serverUrl: sidecar.baseEndpoint,
              serverLabel: 'fixture',
              episodeId: 9,
            );
            pipeline.advanceSessionGeneration();
          }
          final intent = _intent(
            rules: [_compileRule(name: 'Alpha Rule', host: 'alpha')],
            chapters: [
              _chapter(
                catalogId: 801,
                episodeNumber: 1,
                title: '第二季 第1集',
                resolveLocal: () async => LogicalEpisodeKey(root, episode),
              ),
            ],
          );
          final open = h.controller.openStreamPlay(intent);
          await _waitUntil(() => h.server.requests.isNotEmpty);
          await _settle(100);
          expect(sidecar.probes, 0);
          gate.complete();
          await _waitUntil(() => h.backend.openRequests.isNotEmpty);
          h.backend.emitState(
            _videoState(
              h.backend.openRequests.single.uri,
              const Duration(seconds: 1),
            ),
          );
          expect((await open).opened, isTrue);
          expect(h.controller.seriesPreference.activeSeriesId, root);
          expect(h.controller.currentIdentity?.episodeKey, _chapter1Key);
          if (!disabled) {
            await _waitUntil(() => pipeline.mergedComments.isNotEmpty);
            expect(pipeline.mergedComments.single.text, 'local');
            expect(
              pipeline.currentSources
                  .singleWhere((s) => s.sourceId == 'danmu_api')
                  .offset
                  .inMilliseconds,
              347,
            );
          }
          expect(h.controller.danmakuVisible, !disabled);
          expect(sidecar.probes, 0);
        } finally {
          if (!gate.isCompleted) gate.complete();
          await h.close();
        }
      },
    );
  }

  for (final replace in [false, true]) {
    test('D1 pending route replace=$replace drops late pool', () async {
      final sidecar = _DelayedSidecar();
      final h = await _Harness.start(sidecar: sidecar);
      final pipeline = h.controller.danmakuPipeline as VelaDanmakuPipeline;
      final gate = h.server.gate = Completer<void>();
      final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
      final first = h.controller.openStreamPlay(_intent(rules: [rule]));
      try {
        await _waitUntil(() => h.server.requests.isNotEmpty);
        await _waitUntil(() => sidecar.requests.containsKey(1));
        expect(sidecar.requests.keys, [1]);
        expect(sidecar.names.single, contains('Target Work'));
        expect(sidecar.seasons, [2]);
        expect(sidecar.titles, contains('Target Work CN'));
        expect(pipeline.mergedComments, isEmpty);
        if (replace) {
          h.server.gate = null;
          h.server.episodeName = '第二季 第2集';
          final second = h.controller.openStreamPlay(
            _intent(
              rules: [rule],
              selected: LogicalEpisodeKey(_seriesId, _chapter2Key),
            ),
          );
          await _waitUntil(() => sidecar.requests.containsKey(2));
          sidecar.finish(2);
          await _waitUntil(() => h.backend.openRequests.isNotEmpty);
          h.backend.emitState(
            _videoState(
              h.backend.openRequests.single.uri,
              const Duration(seconds: 1),
            ),
          );
          expect((await second).opened, isTrue);
          await _waitUntil(() => pipeline.mergedComments.isNotEmpty);
        } else {
          h.controller.cancelPendingStreamPlay();
        }
        gate.complete();
        sidecar.finish(1);
        await first;
        await _settle(100);
        expect(
          pipeline.mergedComments.map((c) => c.text),
          replace ? ['episode 2'] : isEmpty,
        );
        expect(sidecar.names, hasLength(replace ? 2 : 1));
        expect(
          await FileOfflineDanmakuArchive(h.repo).list(
            const DanmakuBindingKey(
              mediaCanonicalId: _seriesId,
              episodeKey: 's02e01',
            ),
          ),
          isEmpty,
        );
      } finally {
        if (!gate.isCompleted) gate.complete();
        await h.close();
      }
    });
  }

  test('shared stream season alias helpers strip suffixes and expand bases', () {
    expect(stripStreamSeasonBaseAlias('星 海&+ S2'), '星 海&+');
    expect(stripStreamSeasonBaseAlias('Target Work 第二季'), 'Target Work');
    expect(stripStreamSeasonBaseAlias('Foo Season 2'), 'Foo');
    expect(stripStreamSeasonBaseAlias('Foo 2nd Season'), 'Foo');
    expect(stripStreamSeasonBaseAlias('Foo (S2)'), 'Foo');
    expect(stripStreamSeasonBaseAlias('Foo S2 Extra'), isNull);
    expect(stripStreamSeasonBaseAlias('FooS2'), isNull);
    expect(stripStreamSeasonBaseAlias(''), isNull);
    final aliases = expandStreamSearchAliases(<String?>[
      '星 海&+ S2',
      ' 星 海&+ ',
      null,
      '第2集',
    ]);
    expect(aliases, <String>['星 海&+', '星 海&+ S2', '第2集']);
    expect(() => aliases.add('x'), throwsUnsupportedError);
  });

  testWidgets(
    'F3 full chapters produce a real stream intent and U2 verified playback persists only from its callback',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final store = _MemoryWorkspaceStore();
      final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
      store.ruleSnapshot = StreamRuleBindingSnapshot(
        rules: <StreamRuleStoredRule>[
          StreamRuleStoredRule(
            document: rule.document,
            enabled: true,
            compiled: rule,
          ),
        ],
      ).toJsonString();
      // The detail backdrop also downloads artwork. Keep DNS offline and
      // verify that a local answer cannot reach a client or block playback.
      final previous = StreamCoverCache.instance;
      var coverRequests = 0;
      final cache = StreamCoverCache.instance = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress.loopbackIPv4],
        clientFactory: () async => MockClient((_) async {
          coverRequests++;
          return http.Response('', 403);
        }),
      );
      addTearDown(() {
        StreamCoverCache.instance = previous;
        cache.close();
        expect(coverRequests, 0);
      });
      StreamPlayIntent? captured;
      final requests = <String>[];
      await tester.pumpWidget(
        _host(
          StreamWorkspace(
            onClose: () {},
            workspaceStore: store,
            storeFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(
                client: _discoveryClient(requests),
              ),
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
      expect(
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
        findsOneWidget,
      );
      await _tapVisible(
        tester,
        find.byKey(
          const ValueKey<String>('work-detail-chapter-bangumi:8:ep:801'),
        ),
      );
      expect(captured, isNotNull);
      final intent = captured!;
      expect(intent.workId, 'bangumi:8');
      expect(intent.chapters, hasLength(2));
      expect(intent.selectedEpisode.episodeKey, 'bangumi:8:ep:801');
      final selected = intent.chapters.firstWhere(
        (chapter) => chapter.episode == intent.selectedEpisode,
      );
      expect(selected.query.aliases, contains('测试作品 第二季'));
      expect(selected.query.seasonNumber, 2);
      expect(selected.query.episodeNumber, 1);
      expect(selected.query.episodeTitle, '第一话');
      expect(selected.query.kind, StreamEpisodeKind.episode);
      expect(intent.rules.single.document.id, rule.document.id);
      expect(intent.manualRuleId, isNull);
      expect(intent.autoSelectSource, isTrue);
      expect(intent.onVerifiedPlayback, isNotNull);
      expect(
        StreamRuleBindingSnapshot.parseSnapshot(
          store.ruleSnapshot,
        ).recentFor(rule.document),
        isNull,
      );
      await tester.runAsync(() async {
        await intent.onVerifiedPlayback!(
          rule.document.id,
          rule.document.version,
          Uri.parse('https://alpha.example.test/r1'),
        );
      });
      await tester.pump();
      expect(
        StreamRuleBindingSnapshot.parseSnapshot(
          store.ruleSnapshot,
        ).recentFor(rule.document),
        isNotNull,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'real controller opens stream, confirms only on advancing output, keeps queue free of temp urls and releases lease on close',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        var openCompleted = false;
        final openFuture = h.controller.openStreamPlay(intent);
        unawaited(openFuture.then((_) => openCompleted = true));
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'initial stream backend open',
        );
        await _settle(80);
        // Coordinator open completion / empty state is not confirmed output.
        expect(openCompleted, isFalse);
        expect(verified, isEmpty);
        final tempUri = h.backend.openRequests.single.uri;
        h.backend.emitState(
          _videoState(tempUri, const Duration(milliseconds: 600)),
        );
        final result = await openFuture.timeout(const Duration(seconds: 10));
        expect(result.opened, isTrue);
        expect(result.stats, isNotNull);
        expect(result.stats!.configuredCandidates, 1);
        expect(h.controller.streamLastStats?.qualifiedAttempts, 1);
        expect(
          h.controller.streamConfigDuration,
          greaterThanOrEqualTo(Duration.zero),
        );
        expect(
          h.controller.streamSearchDuration,
          greaterThanOrEqualTo(Duration.zero),
        );
        expect(verified, hasLength(1));
        await _settle(80);
        expect(openCompleted, isTrue);
        expect(h.backend.openRequests, hasLength(1));
        expect(Uri.parse(tempUri).host, '127.0.0.1');
        expect(h.leases.issued, 1);
        expect(h.leases.releaseCalls, 0);

        final activeIdentity = h.controller.multiSourcePlayback
            .activeStreamIdentity;
        expect(activeIdentity, isNotNull);
        expect(activeIdentity!.sourceKey.endpointId, 'stream-rule:${rule.document.id}');
        expect(activeIdentity.episode.episodeKey, _chapter1Key);

        final queue = h.controller.localQueueSnapshot();
        expect(queue.length, 2);
        for (final entry in queue.entries) {
          final series = entry.item.episodeIdentity!.series;
          expect(series.externalIds['bangumi'], '8');
          expect(series.bangumiId, 8);
          expect(entry.item.metadata['seasonNumber'], '2');
          expect(entry.item.metadata['aliases'], contains('Target Work CN'));
        }
        expect(queue.currentIndex, 0);
        expect(queue.current?.logicalEpisodeKey?.episodeKey, _chapter1Key);
        expect(
          queue.entries.every(
            (entry) =>
                entry.item.kind == MediaSourceKind.communityExtension &&
                entry.localPath == null,
          ),
          isTrue,
        );
        final queuedLocators = queue.entries
            .map((entry) => entry.item.locator)
            .toList();
        expect(
          queuedLocators.any(
            (locator) =>
                locator.contains('127.0.0.1') || locator.contains('/session-'),
          ),
          isFalse,
        );
        expect(queuedLocators.first, startsWith('vela-stream://'));

        h.backend.emitState(
          _videoState(tempUri, const Duration(milliseconds: 900)),
        );
        h.backend.emitState(
          _videoState(
            tempUri,
            const Duration(seconds: 2),
            tracks: _videoTrack,
          ),
        );
        await _settle();
        expect(verified, hasLength(1));
        expect(verified.single.$1, rule.document.id);
        expect(verified.single.$2, rule.document.version);
        expect(verified.single.$3.toString(), isNot(contains('127.0.0.1')));

        h.elapsedMs = 10000;
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 10)),
        );
        await _settle();
        await h.controller.multiSourcePlayback.drainPendingCommits();
        h.elapsedMs = 22000;
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 22)),
        );
        await _settle();
        await h.controller.multiSourcePlayback.drainPendingCommits();
        h.elapsedMs = 36000;
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 36)),
        );
        await _settle();
        await h.controller.multiSourcePlayback.drainPendingCommits();
        expect(verified, hasLength(1));

        await h.controller
            .closeCurrentMedia()
            .timeout(const Duration(seconds: 10));
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release on close',
        );
        final history = h.controller
            .playbackQueueCoordinator
            .historyStore
            .entries;
        expect(
          history.any(
            (entry) =>
                entry.locator.contains('127.0.0.1') ||
                entry.locator.contains('/session-'),
          ),
          isFalse,
        );
        expect(history.any((entry) => entry.locator.startsWith('vela-stream://')), isTrue);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('resume prioritizes one of twelve rules and retains both numbers after manual numbering', () async {
    final h = await _Harness.start();
    try {
      final rules = [
        for (var i = 0; i < 12; i++)
          _compileRule(name: 'Race $i', host: 'race$i'),
      ];
      final base = _twoChapters().first;
      final chapter = StreamPlayChapter(
        episode: base.episode,
        query: base.query,
        displayTitle: base.displayTitle,
        seriesTitle: base.seriesTitle,
        catalogComplete: true,
        year: '2026',
        originalTitle: 'Original',
        seasonNumber: 2,
        absoluteEpisodeNumber: 29,
        seasonEpisodeNumber: 1,
        episodeNumber: 29,
        resumePreferredRuleId: rules.last.document.id,
      );
      h.server.failSearch = true;
      h.server.failSearchHost = 'race11.example.test';
      final result = await _openWithVideoOutput(
        h,
        _intent(rules: rules, chapters: [chapter], startPositionMs: 131005),
      );
      expect(result.opened, isTrue);
      expect(result.stats!.configuredCandidates, 12);
      expect(h.server.requests.first.uri.host, 'race11.example.test');
      expect(h.backend.openRequests.single.startPosition, Duration.zero);
      final metadata = h.controller.localQueueSnapshot().current!.item.metadata;
      for (final field in {
        'catalogComplete': 'true',
        'year': '2026',
        'originalTitle': 'Original',
        'seasonNumber': '2',
        'absoluteEpisodeNumber': '29',
        'seasonEpisodeNumber': '1',
      }.entries) {
        expect(metadata[field.key], field.value);
      }
    } finally {
      await h.close();
    }
  });

  test(
    'manual rule and line selection are forwarded with aliases, season and episode while auto preference is respected',
    () async {
      final h = await _Harness.start();
      try {
        final alpha = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final beta = _compileRule(name: 'Beta Rule', host: 'beta');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[alpha, beta],
          autoSelectSource: false,
          manualRuleId: beta.document.id,
          manualRoadName: '线路二',
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        expect(intent.manualRuleId, beta.document.id);
        final result = await _openWithVideoOutput(h, intent);
        expect(result.opened, isTrue);
        expect(verified, hasLength(1));
        expect(h.backend.openRequests, hasLength(1));
        final active = h.controller.multiSourcePlayback.activeStreamIdentity!;
        expect(active.sourceKey.endpointId, 'stream-rule:${beta.document.id}');
        expect(
          h.server.requests.every(
            (request) => request.uri.host == 'beta.example.test',
          ),
          isTrue,
        );
        final search = h.server.requests.firstWhere(
          (request) => request.stage == StreamRuleStageKind.search,
        );
        expect(search.uri.queryParameters['q'], contains('Target Work'));
        expect(
          h.server.requests.any(
            (request) =>
                request.stage == StreamRuleStageKind.play &&
                request.uri.path.endsWith('/play/2'),
          ),
          isTrue,
        );
        final queue = h.controller.localQueueSnapshot();
        expect(
          queue.current?.item.providerId,
          'stream-rule:${beta.document.id}',
        );
        // Selected line still matches the requested season/episode.
        expect(active.episode.episodeKey, _chapter1Key);
        await _settle();
        h.backend.emitState(
          _videoState(
            h.backend.openRequests.last.uri,
            const Duration(seconds: 2),
          ),
        );
        await _settle();
        expect(verified, hasLength(1));
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after manual open',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'cancel, delayed feedback, failure toast retry and explicit retry release no leaked lease and only open once',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final gate = Completer<void>();
        h.server.gate = gate;
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        final pending = h.controller.openStreamPlay(intent);
        await _waitUntil(
          () =>
              h.controller.streamPlaybackSession.streamPlayPhase.value?.phase ==
              StreamPlayPhase.matchingRoute,
          reason: 'pending stream play phase',
        );
        expect(
          h.controller.streamPlaybackSession.streamPlayPhase.value?.phase,
          StreamPlayPhase.matchingRoute,
        );
        expect(h.controller.activeToast, isNull);
        expect(const StreamOpenBudgetConfig().feedbackDelay,
            const Duration(seconds: 2));
        h.controller.cancelPendingStreamPlay();
        final cancelled = await pending.timeout(const Duration(seconds: 5));
        expect(cancelled.outcome, StreamSessionOutcome.cancelled);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);
        gate.complete();
        h.server.gate = null;
        await _settle();

        // Failure shows a real retry action; invoking it retries the same intent.
        h.server.failSearch = true;
        final failed = await h.controller
            .retryStreamPlay()
            .timeout(const Duration(seconds: 10));
        expect(failed.outcome, StreamSessionOutcome.failed);
        expect(failed.message, isNotEmpty);
        final failureToast = h.controller.activeToast;
        expect(failureToast?.title, '在线播放失败');
        expect(failureToast?.actionLabel, '重试');
        expect(failureToast?.onAction, isNotNull);
        expect(h.leases.issued, 0);

        h.server.failSearch = false;
        failureToast!.onAction!();
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'retry action to open stream',
        );
        await _waitUntil(
          () => h.leases.issued == 1,
          reason: 'retry lease issued',
        );
        final retryUri = h.backend.openRequests.single.uri;
        h.backend.emitState(
          _videoState(retryUri, const Duration(milliseconds: 600)),
        );
        await _waitUntil(
          () => verified.isNotEmpty,
          reason: 'retry verified output',
        );
        expect(verified, hasLength(1));
        expect(h.controller.multiSourcePlayback.activeStreamIdentity, isNotNull);
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after retry close',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'failed backend open releases the handed-off lease and reports failure',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        h.backend.failOpenByUri['http://127.0.0.1:4101/session-1/media.m3u8'] =
            StateError('backend open failed');
        final result = await h.controller
            .openStreamPlay(_intent(rules: <CompiledStreamRule>[rule]))
            .timeout(const Duration(seconds: 10));
        expect(result.outcome, StreamSessionOutcome.failed);
        expect(h.leases.issued, 1);
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after failed backend open',
        );
        expect(h.controller.multiSourcePlayback.activeStreamIdentity, isNull);
        expect(h.controller.activeToast?.title, '在线播放失败');
        expect(h.controller.activeToast?.actionLabel, '重试');
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'v4 partition persists stream progress and resumes known version; unknown version zero starts without crossing versions',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final intent = _intent(rules: <CompiledStreamRule>[rule]);
        final first = await _openWithVideoOutput(h, intent);
        expect(first.opened, isTrue);
        expect(h.backend.openRequests.first.startPosition, Duration.zero);
        final identity = h.controller.multiSourcePlayback.activePartitionIdentity;
        expect(identity, isNotNull);
        expect(identity!.isolated, isFalse);
        final tempUri1 = h.backend.openRequests.single.uri;
        h.elapsedMs = 30000;
        h.backend.emitState(
          _videoState(tempUri1, const Duration(seconds: 30)),
        );
        await _settle(80);
        await h.controller.multiSourcePlayback.drainPendingCommits();
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'first lease release',
        );
        final saved = await h.repo.readStreamProgress(identity);
        expect(saved, isNotNull);
        expect(saved!.positionMs, greaterThanOrEqualTo(30000));

        final second = await _openWithVideoOutput(h, intent);
        expect(second.opened, isTrue);
        expect(h.backend.openRequests, hasLength(2));
        expect(
          h.backend.openRequests[1].startPosition.inMilliseconds,
          saved.positionMs,
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
        expect(h.leases.issued, 2);
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'second lease release on switch/close',
        );

        // Unknown version has no asset revision: it must zero-start and never
        // inherit the known version's breakpoint.
        h.leases.evidenceBuilder = null;
        final third = await _openWithVideoOutput(h, intent);
        expect(third.opened, isTrue);
        expect(h.backend.openRequests, hasLength(3));
        expect(h.backend.openRequests[2].startPosition, Duration.zero);
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.zeroStart,
        );
        expect(
          h.controller.multiSourcePlayback.activeStreamIdentity?.assetRevision,
          isNull,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 3,
          reason: 'third lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'complete chapter queue drives auto-next skip and manual next through existing stream session and releases prior lease',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final chapters = <StreamPlayChapter>[
          _chapter(
            catalogId: 801,
            episodeNumber: 1,
            title: '第二季 第1集',
          ),
          _chapter(
            catalogId: 803,
            episodeNumber: 2,
            title: '特典',
            nonMain: true,
            kind: StreamEpisodeKind.special,
          ),
          _chapter(
            catalogId: 802,
            episodeNumber: 2,
            title: '第二季 第2集',
          ),
          _chapter(
            catalogId: 804,
            episodeNumber: 3,
            title: '第二季 第3集',
          ),
        ];
        StreamPlayIntent nextIntent(StreamPlayChapter chapter) =>
            StreamPlayIntent(
              workId: _seriesId,
              chapters: chapters,
              selectedEpisode: chapter.episode,
              rules: <CompiledStreamRule>[rule],
            );
        final initial = nextIntent(chapters.first);
        final opened = await _openWithVideoOutput(h, initial);
        expect(opened.opened, isTrue);
        final queue = h.controller.localQueueSnapshot();
        expect(queue.length, 4);
        expect(
          queue.entries.map((entry) => entry.logicalEpisodeKey?.episodeKey).toList(),
          <String>[_chapter1Key, _specialKey, _chapter2Key, _chapter3Key],
        );
        final uri1 = h.backend.openRequests.single.uri;
        h.backend.emitState(
          _videoState(uri1, const Duration(seconds: 2)),
        );
        await _settle();
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.completed,
            currentUri: uri1,
            position: const Duration(minutes: 24),
            duration: const Duration(minutes: 24),
            tracks: _videoTrack,
          ),
        );
        await _settle();
        h.server.episodeName = '第二季 第2集';
        final autoNextFuture = h.controller.playNextLocalEpisode(
          silent: true,
          respectSkipNonMainFeature: true,
        );
        await _waitUntil(
          () => h.backend.openRequests.length == 2,
          reason: 'auto-next stream open',
        );
        final uri2 = h.backend.openRequests[1].uri;
        h.backend.emitState(
          _videoState(uri2, const Duration(seconds: 1)),
        );
        await autoNextFuture.timeout(const Duration(seconds: 10));
        await _waitUntil(
          () => h.backend.openRequests.length == 2,
          reason: 'auto-next stream open',
        );
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode?.episodeKey,
          _chapter2Key,
        );
        expect(h.controller.localQueueSnapshot().currentIndex, 2);
        expect(
          h.controller.localQueueSnapshot().current?.item.kind,
          MediaSourceKind.communityExtension,
        );
        expect(h.leases.released, contains(1));
        expect(h.leases.releaseCalls, 1);

        h.backend.emitState(
          _videoState(uri2, const Duration(seconds: 2)),
        );
        await _settle();
        h.server.episodeName = '第二季 第3集';
        final manualNextFuture = h.controller.playNextLocalEpisode(silent: true);
        await _waitUntil(
          () => h.backend.openRequests.length == 3,
          reason: 'manual next stream open',
        );
        final uri3 = h.backend.openRequests[2].uri;
        h.backend.emitState(
          _videoState(uri3, const Duration(seconds: 1)),
        );
        await manualNextFuture.timeout(const Duration(seconds: 10));
        await _waitUntil(
          () => h.backend.openRequests.length == 3,
          reason: 'manual next stream open',
        );
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode?.episodeKey,
          _chapter3Key,
        );
        expect(h.controller.localQueueSnapshot().currentIndex, 3);
        expect(h.leases.released, contains(2));
        expect(h.leases.releaseCalls, 2);
        expect(
          h.backend.openRequests.any(
            (request) => request.uri.contains('/session-'),
          ),
          isTrue,
        );
        expect(
          h.controller.localQueueSnapshot().entries.every(
            (entry) =>
                entry.localPath == null ||
                !entry.localPath!.contains('127.0.0.1'),
          ),
          isTrue,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 3,
          reason: 'third lease release on close',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'conflicted or revoked stream identity is rejected before coordinator and lease is released',
    () async {
      for (final label in <String>['conflicted', 'revoked']) {
        final h = await _Harness.start();
        try {
          final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
          h.leases.evidenceBuilder = (grant) => StreamPlayAssetEvidence(
            strongEtag: '"etag-1"',
            etagOrigin: grant.mediaUri.origin,
            etagResourcePath: grant.mediaUri.path,
            confirmedBindingRevision: 'binding-1',
            conflicted: label == 'conflicted',
            revoked: label == 'revoked',
          );
          final verified = <(String, String, Uri)>[];
          final result = await h.controller
              .openStreamPlay(
                _intent(
                  rules: <CompiledStreamRule>[rule],
                  onVerifiedPlayback: (ruleId, version, outputUri) async {
                    verified.add((ruleId, version, outputUri));
                  },
                ),
              )
              .timeout(const Duration(seconds: 3));
          expect(result.opened, isFalse, reason: label);
          expect(h.backend.openRequests, isEmpty, reason: label);
          await _waitUntil(
            () => h.leases.releaseCalls == 1,
            reason: '$label lease release',
          );
          expect(verified, isEmpty);
        } finally {
          await h.close();
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('total budget expires before output and stops the pending generation once', () async {
    final h = await _Harness.start(
      budgetConfig: const StreamOpenBudgetConfig(
        outputTimeout: Duration(seconds: 5),
        totalTimeout: Duration(milliseconds: 450),
      ),
    );
    final stops = <PlaybackState>[];
    final subscription = h.backend.states.stream
        .where((state) => state.status == PlaybackStatus.idle)
        .listen(stops.add);
    try {
      final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
      final opening = h.controller.openStreamPlay(_intent(rules: [rule]));
      await _waitUntil(() => h.backend.openRequests.isNotEmpty);
      expect(h.backend.currentState.status, PlaybackStatus.playing);
      stops.clear();
      final result = await opening.timeout(const Duration(seconds: 3));
      expect(result.outcome, StreamSessionOutcome.failed);
      expect(stops, hasLength(1));
      expect(h.backend.currentState.status, PlaybackStatus.idle);
      expect(h.leases.released, [1]);
      h.controller.streamPlaybackSession.streamSessionBinding.cancelPending();
      await _settle(50);
      expect(stops, hasLength(1));
      expect(h.leases.released, [1]);
    } finally {
      await subscription.cancel();
      await h.close();
    }
  });

  test(
    'pending stream without any output fails at a bounded deadline and late output cannot record playback',
    () async {
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 1),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(milliseconds: 120),
          totalTimeout: Duration(seconds: 1),
          feedbackDelay: Duration(milliseconds: 20),
        ),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        final watch = Stopwatch()..start();
        var completed = false;
        final future = h.controller.openStreamPlay(intent);
        unawaited(future.then((_) => completed = true));
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'empty-open backend request',
        );
        final tempUri = h.backend.openRequests.single.uri;
        expect(completed, isFalse);
        final result = await future.timeout(const Duration(seconds: 3));
        watch.stop();
        expect(result.opened, isFalse);
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(verified, isEmpty);
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after output timeout',
        );
        expect(h.backend.currentState.status, PlaybackStatus.idle);
        // Late output after timeout/cancel must not confirm or execute callback.
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 2)),
        );
        await _settle(80);
        expect(verified, isEmpty);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'audio-only advancing output never confirms stream playback or executes callback',
    () async {
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 1),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(milliseconds: 160),
          totalTimeout: Duration(seconds: 1),
          feedbackDelay: Duration(milliseconds: 20),
        ),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        var completed = false;
        final future = h.controller.openStreamPlay(intent);
        unawaited(future.then((_) => completed = true));
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'audio-only backend request',
        );
        final tempUri = h.backend.openRequests.single.uri;
        h.backend.emitState(
          _videoState(
            tempUri,
            const Duration(seconds: 2),
            tracks: const <TrackInfo>[
              TrackInfo(id: '2', type: TrackType.audio, isSelected: true),
            ],
          ),
        );
        await _settle(60);
        expect(completed, isFalse);
        final result = await future.timeout(const Duration(seconds: 3));
        expect(result.opened, isFalse);
        expect(verified, isEmpty);
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after audio-only failure',
        );
        // A later valid video state after failure must not be recorded.
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 3)),
        );
        await _settle(80);
        expect(verified, isEmpty);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'error before output fails promptly, stops backend, releases lease and ignores late video',
    () async {
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 1),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(seconds: 2),
          totalTimeout: Duration(seconds: 3),
          feedbackDelay: Duration(milliseconds: 20),
        ),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        var completed = false;
        final future = h.controller.openStreamPlay(intent);
        unawaited(future.then((_) => completed = true));
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'error backend request',
        );
        final tempUri = h.backend.openRequests.single.uri;
        await _settle(50);
        expect(completed, isFalse);
        h.backend.emitState(
          PlaybackState(
            status: PlaybackStatus.error,
            currentUri: tempUri,
            errorMessage: 'decode error',
          ),
        );
        final result = await future.timeout(const Duration(seconds: 2));
        expect(result.opened, isFalse);
        expect(verified, isEmpty);
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after error',
        );
        expect(h.backend.currentState.status, PlaybackStatus.idle);
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 2)),
        );
        await _settle(80);
        expect(verified, isEmpty);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'cancel pending opened output stops backend, releases lease before result and ignores late output',
    () async {
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 1),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(seconds: 2),
          totalTimeout: Duration(seconds: 3),
          feedbackDelay: Duration(milliseconds: 20),
        ),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final verified = <(String, String, Uri)>[];
        final intent = _intent(
          rules: <CompiledStreamRule>[rule],
          onVerifiedPlayback: (ruleId, version, outputUri) async {
            verified.add((ruleId, version, outputUri));
          },
        );
        final future = h.controller.openStreamPlay(intent);
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'cancel pending backend request',
        );
        final tempUri = h.backend.openRequests.single.uri;
        await _settle(50);
        h.controller.cancelPendingStreamPlay();
        final result = await future.timeout(const Duration(seconds: 3));
        expect(result.opened, isFalse);
        expect(verified, isEmpty);
        await _waitUntil(
          () => h.leases.releaseCalls == 1,
          reason: 'lease release after pending cancel',
        );
        expect(h.backend.currentState.status, PlaybackStatus.idle);
        h.backend.emitState(
          _videoState(tempUri, const Duration(seconds: 2)),
        );
        await _settle(80);
        expect(verified, isEmpty);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'manual rule selection never falls back; missing manual id and auto-disabled without selection fail closed',
    () async {
      final h = await _Harness.start();
      try {
        final alpha = _compileRule(name: 'Alpha Rule', host: 'alpha');
        final beta = _compileRule(name: 'Beta Rule', host: 'beta');

        final missing = await h.controller
            .openStreamPlay(
              _intent(
                rules: <CompiledStreamRule>[alpha, beta],
                manualRuleId: 'missing-rule-id',
              ),
            )
            .timeout(const Duration(seconds: 3));
        expect(missing.opened, isFalse);
        expect(missing.message, contains('手选'));
        expect(h.server.requests, isEmpty);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);

        final needsSelection = await h.controller
            .openStreamPlay(
              _intent(
                rules: <CompiledStreamRule>[alpha, beta],
                autoSelectSource: false,
              ),
            )
            .timeout(const Duration(seconds: 3));
        expect(needsSelection.opened, isFalse);
        expect(needsSelection.message, contains('选择'));
        expect(h.server.requests, isEmpty);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);

        h.server.failSearch = true;
        h.server.failSearchHost = 'beta.example.test';
        final failedManual = await h.controller
            .openStreamPlay(
              _intent(
                rules: <CompiledStreamRule>[alpha, beta],
                manualRuleId: beta.document.id,
              ),
            )
            .timeout(const Duration(seconds: 5));
        expect(failedManual.opened, isFalse);
        expect(
          h.server.requests.every(
            (request) => request.uri.host == 'beta.example.test',
          ),
          isTrue,
        );
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'strict coordinator admission keeps proven same-source local resume but blocks cross-cut inheritance',
    () async {
      final root = await Directory.systemTemp.createTemp('vela-i3-local-');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': root.path,
      });
      final repo = await SqliteLibraryRepository.open(dataDir);
      final backend = MultiSourceTestBackend();
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final localProvider = LocalFileMediaSourceProvider(historyStore: history);
      final controller = VelaPlayerController(
        playerBackend: backend,
        runtimeConfig: kTestRuntimeConfig,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: localProvider,
        identityResolver: localProvider,
        historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: repo,
        credentialStore: MemoryCredentialStore(),
        dataDir: dataDir,
        nowUtc: () => DateTime.utc(2026, 12, 18, 12),
        watchElapsedMs: () => 0,
      );
      try {
        final mediaDir = Directory(p.join(root.path, 'media'))
          ..createSync(recursive: true);
        final oneFile = File(p.join(mediaDir.path, 'one.mkv'))
          ..writeAsStringSync('one');
        final aFile = File(p.join(mediaDir.path, 'a.mkv'))
          ..writeAsStringSync('a');
        final bFile = File(p.join(mediaDir.path, 'b.mkv'))
          ..writeAsStringSync('b');
        final now = DateTime.utc(2026, 12, 17, 12);
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'disk',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'disk',
              baseUri: Uri.directory(mediaDir.path),
            ),
          );
          for (final id in <String>['local-one', 'local-multi']) {
            await tx.putSeries(
              LibrarySeriesRecord(
                canonicalId: id,
                displayTitle: id,
                createdAt: now,
                updatedAt: now,
              ),
            );
          }
        });
        Future<void> seed({
          required String seriesId,
          required String episodeKey,
          required List<(String, File)> files,
        }) async {
          await repo.catalogTransaction((tx) async {
            await tx.applyScanBatch(
              LibraryScanBatch(
                endpointId: 'disk',
                scanSessionId: 'scan-$seriesId-$episodeKey',
                items: <LibraryScanItem>[
                  for (final (itemId, file) in files)
                    (
                      item: SourceItemRef(
                        endpointId: 'disk',
                        providerItemId: itemId,
                        kind: MediaSourceKind.localFile,
                        locator: file.path,
                        seriesCanonicalId: seriesId,
                        episodeKey: episodeKey,
                      ),
                      facts: SourceItemFacts(
                        sourceKey: (
                          endpointId: 'disk',
                          providerItemId: itemId,
                        ),
                        availability: SourceItemAvailability.available,
                        directPlay: true,
                      ),
                      metadata: EpisodeMetadataPatch(
                        seriesCanonicalId: seriesId,
                        episodeKey: episodeKey,
                        title: '$seriesId $episodeKey',
                        seasonNumber: 1,
                        episodeNumber: 1,
                        durationMs: 1440000,
                      ),
                    ),
                ],
              ),
            );
            await tx.commitProgress(
              ProgressCommit(
                episode: LogicalEpisodeKey(seriesId, episodeKey),
                positionMs: 320000,
                durationMs: 1440000,
                watchedMs: 320000,
                revision: 1,
                updatedAt: now,
              ),
            );
          });
        }

        await seed(
          seriesId: 'local-one',
          episodeKey: 'ep1',
          files: <(String, File)>[('a', oneFile)],
        );
        await seed(
          seriesId: 'local-multi',
          episodeKey: 'ep1',
          files: <(String, File)>[('ma', aFile), ('mb', bFile)],
        );

        await controller.initialize();
        final oneKey = LogicalEpisodeKey('local-one', 'ep1');
        final resumed = await controller
            .openLogicalEpisode(oneKey, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(resumed.succeeded, isTrue);
        // Strict admission is active (legacy mode gives null identity).
        expect(controller.multiSourcePlayback.activeStreamIdentity, isNotNull);
        expect(
          controller.multiSourcePlayback.activeStreamIdentity!.sourceKey.endpointId,
          'disk',
        );
        expect(
          backend.openRequests.last.startPosition,
          const Duration(milliseconds: 315000),
        );
        await controller.closeCurrentMedia();

        final multiKey = LogicalEpisodeKey('local-multi', 'ep1');
        final crossCut = await controller
            .openLogicalEpisode(multiKey, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(crossCut.succeeded, isTrue);
        expect(controller.multiSourcePlayback.activeStreamIdentity, isNotNull);
        expect(
          controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.zeroStart,
        );
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();
      } finally {
        controller.dispose();
        await backend.dispose();
        await repo.close();
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'local/private cross-source switch without explicit same-version evidence never shares tracker progress',
    () async {
      final root = await Directory.systemTemp.createTemp('vela-src-local-');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': root.path,
      });
      final repo = await SqliteLibraryRepository.open(dataDir);
      final backend = MultiSourceTestBackend();
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final localProvider = LocalFileMediaSourceProvider(historyStore: history);
      var elapsedMs = 0;
      final controller = VelaPlayerController(
        playerBackend: backend,
        runtimeConfig: kTestRuntimeConfig,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: localProvider,
        identityResolver: localProvider,
        historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: repo,
        credentialStore: MemoryCredentialStore(),
        dataDir: dataDir,
        nowUtc: () => DateTime.utc(2026, 12, 18, 12),
        watchElapsedMs: () => elapsedMs,
      );
      try {
        final mediaDir = Directory(p.join(root.path, 'media'))
          ..createSync(recursive: true);
        final aFile = File(p.join(mediaDir.path, 'a.mkv'))
          ..writeAsStringSync('a');
        final bFile = File(p.join(mediaDir.path, 'b.mkv'))
          ..writeAsStringSync('b');
        final now = DateTime.utc(2026, 12, 17, 12);
        const seriesId = 'local-switch';
        const episodeKey = 'ep1';
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'disk',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'disk',
              baseUri: Uri.directory(mediaDir.path),
            ),
          );
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: seriesId,
              displayTitle: seriesId,
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'disk',
              scanSessionId: 'scan-local-switch',
              items: <LibraryScanItem>[
                for (final (itemId, file) in <(String, File)>[
                  ('ma', aFile),
                  ('mb', bFile),
                ])
                  (
                    item: SourceItemRef(
                      endpointId: 'disk',
                      providerItemId: itemId,
                      kind: MediaSourceKind.localFile,
                      locator: file.path,
                      seriesCanonicalId: seriesId,
                      episodeKey: episodeKey,
                    ),
                    facts: SourceItemFacts(
                      sourceKey: (endpointId: 'disk', providerItemId: itemId),
                      availability: SourceItemAvailability.available,
                      directPlay: true,
                    ),
                    metadata: EpisodeMetadataPatch(
                      seriesCanonicalId: seriesId,
                      episodeKey: episodeKey,
                      title: 'Episode 1',
                      seasonNumber: 1,
                      episodeNumber: 1,
                      durationMs: 1440000,
                    ),
                  ),
              ],
            ),
          );
        });
        await controller.initialize();
        final key = LogicalEpisodeKey(seriesId, episodeKey);
        final opened = await controller
            .openLogicalEpisode(key, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(opened.succeeded, isTrue);
        final initialSource = controller.multiSourcePlayback.activeSource;
        expect(initialSource, isNotNull);
        final sources = await controller.workspaceLibrary.sourcesForEpisode(
          seriesId,
          episodeKey,
        );
        expect(sources, hasLength(2));
        final other = sources.firstWhere(
          (source) => source.key != initialSource!.key,
        );
        final uri = backend.openRequests.last.uri;
        elapsedMs = 20000;
        backend.emitState(
          PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: uri,
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: const Duration(seconds: 20),
            duration: const Duration(minutes: 24),
          ),
        );
        await pumpEventQueue();
        expect(controller.multiSourcePlayback.activeWatchedMs, greaterThan(0));

        final switched = await controller
            .switchEpisodeSource(other, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(switched.succeeded, isTrue);
        expect(switched.admission?.exactInheritance, isFalse);
        expect(switched.admission?.inheritProgress, isFalse);
        expect(switched.admission?.inheritCompletion, isFalse);
        expect(switched.admission?.retainTracker, isFalse);
        expect(switched.admission?.inheritOffset, isFalse);
        expect(controller.multiSourcePlayback.activeWatchedMs, 0);
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();
      } finally {
        controller.dispose();
        await backend.dispose();
        await repo.close();
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'same-chapter explicit version change or different source never inherits tracker progress',
    () async {
      final root = await Directory.systemTemp.createTemp('vela-src-version-');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': root.path,
      });
      final repo = await SqliteLibraryRepository.open(dataDir);
      final backend = MultiSourceTestBackend();
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final localProvider = LocalFileMediaSourceProvider(historyStore: history);
      var elapsedMs = 0;
      var revisionA = 'asset-r1';
      StreamIdentity? resolver(
        LogicalEpisodeKey episode,
        SourceItemRef source,
        SourceItemFacts? facts,
      ) {
        if (episode.resolvedSeriesId != 'local-version' ||
            episode.episodeKey != 'ep1') {
          return null;
        }
        if (source.providerItemId != 'ma' && source.providerItemId != 'mb') {
          return null;
        }
        return StreamIdentity(
          episode: episode,
          sourceKey: source.key,
          assetRevision: source.providerItemId == 'ma' ? revisionA : 'asset-r2',
          bindingRevision: 'bind-v1',
        );
      }

      final controller = VelaPlayerController(
        playerBackend: backend,
        runtimeConfig: kTestRuntimeConfig,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: localProvider,
        identityResolver: localProvider,
        historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: repo,
        credentialStore: MemoryCredentialStore(),
        dataDir: dataDir,
        nowUtc: () => DateTime.utc(2026, 12, 18, 12),
        watchElapsedMs: () => elapsedMs,
        streamIdentityResolver: resolver,
      );
      try {
        final mediaDir = Directory(p.join(root.path, 'media'))
          ..createSync(recursive: true);
        final aFile = File(p.join(mediaDir.path, 'a.mkv'))
          ..writeAsStringSync('a');
        final bFile = File(p.join(mediaDir.path, 'b.mkv'))
          ..writeAsStringSync('b');
        final now = DateTime.utc(2026, 12, 17, 12);
        const seriesId = 'local-version';
        const episodeKey = 'ep1';
        await repo.catalogTransaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'disk',
              kind: MediaSourceKind.localFile,
              protocol: MediaSourceProtocol.localDirectory,
              displayName: 'disk',
              baseUri: Uri.directory(mediaDir.path),
            ),
          );
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: seriesId,
              displayTitle: seriesId,
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: 'disk',
              scanSessionId: 'scan-local-version',
              items: <LibraryScanItem>[
                for (final (itemId, file) in <(String, File)>[
                  ('ma', aFile),
                  ('mb', bFile),
                ])
                  (
                    item: SourceItemRef(
                      endpointId: 'disk',
                      providerItemId: itemId,
                      kind: MediaSourceKind.localFile,
                      locator: file.path,
                      seriesCanonicalId: seriesId,
                      episodeKey: episodeKey,
                    ),
                    facts: SourceItemFacts(
                      sourceKey: (endpointId: 'disk', providerItemId: itemId),
                      availability: SourceItemAvailability.available,
                      directPlay: true,
                    ),
                    metadata: EpisodeMetadataPatch(
                      seriesCanonicalId: seriesId,
                      episodeKey: episodeKey,
                      title: 'Episode 1',
                      seasonNumber: 1,
                      episodeNumber: 1,
                      durationMs: 1440000,
                    ),
                  ),
              ],
            ),
          );
        });
        await controller.initialize();
        final key = LogicalEpisodeKey(seriesId, episodeKey);
        final opened = await controller
            .openLogicalEpisode(key, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(opened.succeeded, isTrue);
        final initialSource = controller.multiSourcePlayback.activeSource;
        expect(initialSource, isNotNull);
        final sources = await controller.workspaceLibrary.sourcesForEpisode(
          seriesId,
          episodeKey,
        );
        expect(sources, hasLength(2));
        final initialRef = sources.firstWhere(
          (source) => source.key == initialSource!.key,
        );
        final other = sources.firstWhere(
          (source) => source.key != initialSource!.key,
        );
        elapsedMs = 20000;
        backend.emitState(
          PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: backend.openRequests.last.uri,
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: const Duration(seconds: 20),
            duration: const Duration(minutes: 24),
          ),
        );
        await pumpEventQueue();
        expect(controller.multiSourcePlayback.activeWatchedMs, greaterThan(0));

        // Same chapter, same source, but explicit asset revision changed.
        revisionA = 'asset-r2';
        final versionChanged = await controller
            .switchEpisodeSource(initialRef, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(versionChanged.succeeded, isTrue);
        expect(versionChanged.admission?.exactInheritance, isFalse);
        expect(versionChanged.admission?.inheritProgress, isFalse);
        expect(versionChanged.admission?.inheritCompletion, isFalse);
        expect(versionChanged.admission?.retainTracker, isFalse);
        expect(versionChanged.admission?.inheritOffset, isFalse);
        expect(controller.multiSourcePlayback.activeWatchedMs, 0);
        expect(backend.openRequests.last.startPosition, Duration.zero);

        elapsedMs += 20000;
        backend.emitState(
          PlaybackState(
            status: PlaybackStatus.playing,
            currentUri: backend.openRequests.last.uri,
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
            position: const Duration(seconds: 20),
            duration: const Duration(minutes: 24),
          ),
        );
        await pumpEventQueue();
        expect(controller.multiSourcePlayback.activeWatchedMs, greaterThan(0));

        // Different source of the same chapter cannot reuse the tracker.
        final sourceChanged = await controller
            .switchEpisodeSource(other, showToast: false)
            .timeout(const Duration(seconds: 10));
        expect(sourceChanged.succeeded, isTrue);
        expect(sourceChanged.admission?.exactInheritance, isFalse);
        expect(sourceChanged.admission?.inheritProgress, isFalse);
        expect(sourceChanged.admission?.inheritCompletion, isFalse);
        expect(sourceChanged.admission?.retainTracker, isFalse);
        expect(sourceChanged.admission?.inheritOffset, isFalse);
        expect(controller.multiSourcePlayback.activeWatchedMs, 0);
        expect(backend.openRequests.last.startPosition, Duration.zero);
        await controller.closeCurrentMedia();
      } finally {
        controller.dispose();
        await backend.dispose();
        await repo.close();
        if (await root.exists()) await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'vela-stream recent entry resumes same-version breakpoint after restart',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareEpisode2Progress(h, rule);
        final recent = _recentStreamEntry(
          lastPosition: Duration(milliseconds: saved.positionMs),
        );
        await h.controller.historyStore.upsert(recent);
        final beforeRequests = h.backend.openRequests.length;
        final future = h.controller.openRecentEntry(recent);
        await _waitUntil(
          () => h.backend.openRequests.length > beforeRequests,
          reason: 'recent stream backend open',
          timeout: const Duration(seconds: 3),
        );
        final request = h.backend.openRequests.last;
        expect(request.startPosition.inMilliseconds, saved.positionMs);
        h.backend.emitState(
          _videoState(
            request.uri,
            request.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await future.timeout(const Duration(seconds: 10));
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode?.episodeKey,
          _chapter2Key,
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
        expect(
          h.controller.multiSourcePlayback.activePartitionIdentity,
          saved.identity,
        );
        expect(
          h.controller.currentItem?.kind,
          MediaSourceKind.communityExtension,
        );
        expect(
          h.controller.currentItem?.locator,
          startsWith('vela-stream://'),
        );
        expect(
          h.controller.historyStore.entries.any(
            (entry) => entry.locator == recent.locator,
          ),
          isTrue,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'recent stream lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'vela-stream recent entry uses saved subject metadata when history title is weak',
    () async {
      final metadataRequests = <String>[];
      final client = MockClient((request) async {
        metadataRequests.add('${request.method} ${request.url.path}');
        if (request.url.path == '/v0/subjects/8') {
          return _json(<String, Object?>{
            'id': 8,
            'type': 2,
            'name': 'Target Work Season 2',
            'name_cn': 'Target Work 第二季',
            'eps': 2,
            'images': <String, Object?>{},
          });
        }
        return http.Response('not found', 404);
      });
      final h = await _Harness.start(
        bangumiSearchClient: HttpBangumiSearchClient(client: client),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareEpisode2Progress(h, rule);
        final recent = RecentWatchEntry(
          locator: _recentStreamLocator(_chapter2Key),
          displayTitle: '第2集',
          episodeKey: _chapter2Key,
          lastPosition: Duration(milliseconds: saved.positionMs),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime.utc(2026, 12, 17, 12),
          episodeNumber: 2,
        );
        await h.controller.historyStore.upsert(recent);
        final beforeRequests = h.backend.openRequests.length;
        final future = h.controller.openRecentEntry(recent);
        await _waitUntil(
          () => h.backend.openRequests.length > beforeRequests,
          reason: 'weak-title recent backend open',
          timeout: const Duration(seconds: 3),
        );
        final request = h.backend.openRequests.last;
        expect(request.startPosition.inMilliseconds, saved.positionMs);
        h.backend.emitState(
          _videoState(
            request.uri,
            request.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await future.timeout(const Duration(seconds: 10));
        expect(metadataRequests, contains('GET /v0/subjects/8'));
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'weak-title lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'vela-stream recent entry expands season base alias for Q3 subject search',
    () async {
      final metadataRequests = <String>[];
      final client = MockClient((request) async {
        metadataRequests.add('${request.method} ${request.url.path}');
        if (request.url.path == '/v0/subjects/900201') {
          return _json(<String, Object?>{
            'id': 900201,
            'type': 2,
            'name': '星 海&+ S2',
            'name_cn': '星 海&+ S2',
            'eps': 3,
            'images': <String, Object?>{},
          });
        }
        return http.Response('not found', 404);
      });
      final h = await _Harness.start(
        bangumiSearchClient: HttpBangumiSearchClient(client: client),
      );
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareQ3Episode2Progress(h, rule);
        const locator =
            'vela-stream://bangumi%3A900201/'
            'bangumi%3A900201%3Aep%3A90020102';
        final recent = RecentWatchEntry(
          locator: locator,
          displayTitle: '第2集',
          episodeKey: 'bangumi:900201:ep:90020102',
          lastPosition: Duration(milliseconds: saved.positionMs),
          duration: const Duration(milliseconds: 85000),
          lastOpenedAt: DateTime.utc(2026, 12, 17, 12),
          episodeNumber: 2,
        );
        await h.controller.historyStore.upsert(recent);
        h.server.requests.clear();
        final beforeRequests = h.backend.openRequests.length;
        final future = h.controller.openRecentEntry(recent);
        await _waitUntil(
          () => h.backend.openRequests.length > beforeRequests,
          reason: 'Q3 recent stream open',
          timeout: const Duration(seconds: 3),
        );
        final request = h.backend.openRequests.last;
        expect(request.startPosition.inMilliseconds, saved.positionMs);
        final searchKeywords = h.server.requests
            .where((item) => item.stage == StreamRuleStageKind.search)
            .map((item) => item.uri.queryParameters['q'])
            .toList();
        expect(searchKeywords, isNotEmpty);
        expect(searchKeywords.first, '星 海&+');
        h.backend.emitState(
          _videoState(
            request.uri,
            request.startPosition + const Duration(milliseconds: 600),
          ),
        );
        await future.timeout(const Duration(seconds: 10));
        expect(metadataRequests, contains('GET /v0/subjects/900201'));
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode,
          LogicalEpisodeKey(
            'bangumi:900201',
            'bangumi:900201:ep:90020102',
          ),
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.ownBreakpoint,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'Q3 recent lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'vela-stream recent entry fails safely on known version change and keeps history',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareEpisode2Progress(h, rule);
        final recent = _recentStreamEntry(
          lastPosition: Duration(milliseconds: saved.positionMs),
        );
        await h.controller.historyStore.upsert(recent);
        final beforeHistory = h.controller.historyStore.entries
            .where((entry) => entry.locator == recent.locator)
            .single;
        final beforeOpens = h.backend.openRequests.length;
        final beforeLeases = h.leases.issued;
        h.leases.evidenceBuilder = (grant) =>
            _strongEvidence(grant, etag: '"etag-2"', binding: 'binding-1');
        await h.controller.openRecentEntry(recent).timeout(
          const Duration(seconds: 5),
        );
        expect(h.backend.openRequests.length, beforeOpens);
        expect(h.leases.issued, beforeLeases + 1);
        await _waitUntil(
          () => h.leases.releaseCalls >= 2,
          reason: 'version guard releases lease',
        );
        expect(h.controller.activeToast, isNotNull);
        expect(h.controller.activeToast!.title, '在线播放失败');
        expect(h.controller.activeToast!.subtitle ?? '', contains('版本'));
        final afterHistory = h.controller.historyStore.entries
            .where((entry) => entry.locator == recent.locator)
            .single;
        expect(afterHistory.lastPosition, beforeHistory.lastPosition);
        expect(afterHistory.displayTitle, beforeHistory.displayTitle);
        expect(afterHistory.episodeKey, beforeHistory.episodeKey);
        expect(h.controller.currentItem, isNull);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'vela-stream recent entry without enabled rules fails safely and keeps history',
    () async {
      final h = await _Harness.start();
      try {
        final recent = _recentStreamEntry();
        await h.controller.historyStore.upsert(recent);
        final beforeHistory = h.controller.historyStore.entries
            .where((entry) => entry.locator == recent.locator)
            .single;
        await h.controller.openRecentEntry(recent).timeout(
          const Duration(seconds: 2),
        );
        expect(h.server.requests, isEmpty);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);
        expect(h.controller.activeToast, isNotNull);
        expect(h.controller.activeToast!.title, '在线播放失败');
        expect(
          h.controller.activeToast!.subtitle ?? '',
          contains('播放来源'),
        );
        expect(h.controller.localQueueSnapshot().isEmpty, isTrue);
        expect(h.controller.currentItem, isNull);

        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule, enabled: false);
        await h.controller.openRecentEntry(recent).timeout(
          const Duration(seconds: 2),
        );
        expect(h.server.requests, isEmpty);
        expect(h.backend.openRequests, isEmpty);
        expect(h.leases.issued, 0);
        final afterHistory = h.controller.historyStore.entries
            .where((entry) => entry.locator == recent.locator)
            .single;
        expect(afterHistory.lastPosition, beforeHistory.lastPosition);
        expect(afterHistory.displayTitle, beforeHistory.displayTitle);
        expect(afterHistory.episodeKey, beforeHistory.episodeKey);
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'StreamPlayIntent startPositionMs zero overrides own persisted breakpoint',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareEpisode2Progress(
          h,
          rule,
          position: const Duration(milliseconds: 23300),
        );
        expect(saved.positionMs, greaterThanOrEqualTo(23300));
        final episode2 = LogicalEpisodeKey(_seriesId, _chapter2Key);
        final opened = await _openWithVideoOutput(
          h,
          _intent(
            rules: <CompiledStreamRule>[rule],
            selected: episode2,
            startPositionMs: 0,
          ),
        );
        expect(opened.opened, isTrue);
        expect(h.backend.openRequests.last.startPosition, Duration.zero);
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'start-over lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'vela-stream recent entry zero starts unknown version without reusing old breakpoint',
    () async {
      final h = await _Harness.start();
      try {
        final rule = _compileRule(name: 'Alpha Rule', host: 'alpha');
        await _seedStreamRuleSnapshot(h, rule);
        final saved = await _prepareEpisode2Progress(h, rule);
        final recent = _recentStreamEntry(
          lastPosition: Duration(milliseconds: saved.positionMs),
        );
        await h.controller.historyStore.upsert(recent);
        h.leases.evidenceBuilder = null;
        final beforeRequests = h.backend.openRequests.length;
        final future = h.controller.openRecentEntry(recent);
        await _waitUntil(
          () => h.backend.openRequests.length > beforeRequests,
          reason: 'unknown version recent open',
          timeout: const Duration(seconds: 3),
        );
        final request = h.backend.openRequests.last;
        expect(request.startPosition, Duration.zero);
        h.backend.emitState(
          _videoState(request.uri, const Duration(milliseconds: 600)),
        );
        await future.timeout(const Duration(seconds: 10));
        expect(
          h.controller.multiSourcePlayback.activeLogicalEpisode?.episodeKey,
          _chapter2Key,
        );
        expect(
          h.controller.multiSourcePlayback.activeAdmission?.outcome,
          StreamAdmissionOutcome.zeroStart,
        );
        expect(
          h.controller.multiSourcePlayback.activePartitionIdentity?.assetRevision,
          isNull,
        );
        await h.controller.closeCurrentMedia().timeout(
          const Duration(seconds: 10),
        );
        await _waitUntil(
          () => h.leases.releaseCalls == 2,
          reason: 'unknown version lease release',
        );
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'webview rule challenge flows through binding notifier, opens window and transfers sniffed lease headers',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final completer = Completer<WebViewSniffResult>();
        sniffer.handler = (request) async {
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return completer.future;
        };
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.controller.streamPlaybackSession.streamWebViewChallenge.value !=
              null,
          reason: 'webview challenge notifier',
        );
        final event = h.controller.streamPlaybackSession.streamWebViewChallenge.value!;
        expect(
          h.controller.activeToast?.title,
          '目标站点需要手动人机验证',
        );
        expect(event.sessionId, sniffer.requests.single.sessionId);
        await h.controller.streamPlaybackSession.openStreamWebViewChallenge();
        expect(sniffer.shown, <String>[event.sessionId]);
        completer.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/ep1.m3u8',
            mediaKind: StreamMediaKind.hls,
            headers: <String, String>{
              'Referer': 'https://alpha.example.test/r1/play/1',
              'User-Agent': 'SniffUA/1.0',
            },
          ),
        );
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'webview stream backend open',
        );
        final request = h.backend.openRequests.last;
        h.backend.emitState(
          _videoState(request.uri, const Duration(milliseconds: 600)),
        );
        final result = await future.timeout(const Duration(seconds: 10));
        expect(result.opened, isTrue);
        expect(h.leases.grants, hasLength(1));
        expect(
          h.leases.grants.single.mediaUri.toString(),
          'https://media.cdn.test/ep1.m3u8',
        );
        expect(
          h.leases.grants.single.headers['Referer'],
          'https://alpha.example.test/r1/play/1',
        );
        expect(
          h.leases.grants.single.headers['User-Agent'],
          'SniffUA/1.0',
        );
        expect(
          h.controller.streamPlaybackSession.streamWebViewChallenge.value,
          isNull,
        );
        expect(h.controller.activeToast, isNull);
        expect(
          h.controller.streamPlaybackSession.streamSessionBinding
              .activeWebViewChallenge,
          isNull,
        );
        expect(sniffer.cancelled, isNot(contains(event.sessionId)));
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'showChallengeWindow false clears expired challenge prompt and toast',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final completer = Completer<WebViewSniffResult>();
        sniffer.handler = (request) async {
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return completer.future;
        };
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.controller.streamPlaybackSession.streamWebViewChallenge.value !=
              null,
          reason: 'webview challenge notifier',
        );
        expect(h.controller.activeToast?.title, '目标站点需要手动人机验证');
        sniffer.showChallengeResult = false;
        await h.controller.streamPlaybackSession.openStreamWebViewChallenge();
        expect(
          h.controller.streamPlaybackSession.streamWebViewChallenge.value,
          isNull,
        );
        expect(
          h.controller.activeToast?.title,
          '验证窗口已失效或超时，请重新点击播放',
        );
        expect(
          h.controller.streamPlaybackSession.streamSessionBinding
              .activeWebViewChallenge,
          isNull,
        );
        h.controller.cancelPendingStreamPlay();
        final result = await future.timeout(const Duration(seconds: 10));
        expect(result.opened, isFalse);
        completer.complete(
          const WebViewSniffResult.error(errorCode: 'cancelled'),
        );
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'transient webview challenge cleared before debounce never shows prompt or toast',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        sniffer.handler = (request) async {
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/ep1.m3u8',
            mediaKind: StreamMediaKind.hls,
          );
        };
        final seen = <WebViewChallengeEvent?>[];
        h.controller.streamPlaybackSession.streamWebViewChallenge.addListener(() {
          seen.add(h.controller.streamPlaybackSession.streamWebViewChallenge.value);
        });
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'webview stream backend open',
        );
        final request = h.backend.openRequests.last;
        h.backend.emitState(
          _videoState(request.uri, const Duration(milliseconds: 600)),
        );
        final result = await future.timeout(const Duration(seconds: 10));
        expect(result.opened, isTrue);
        await _settle(2200);
        expect(seen.where((event) => event != null), isEmpty);
        expect(h.controller.activeToast?.title, isNot('目标站点需要手动人机验证'));
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'cancelPending during challenge sends cancelSession and discards late sniff result',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final completer = Completer<WebViewSniffResult>();
        sniffer.handler = (request) async {
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return completer.future;
        };
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.controller.streamPlaybackSession.streamWebViewChallenge.value !=
              null,
          reason: 'webview challenge notifier',
        );
        final event = h.controller.streamPlaybackSession.streamWebViewChallenge.value!;
        h.controller.cancelPendingStreamPlay();
        final result = await future.timeout(const Duration(seconds: 10));
        expect(result.opened, isFalse);
        expect(sniffer.cancelled, contains(event.sessionId));
        expect(
          h.controller.streamPlaybackSession.streamWebViewChallenge.value,
          isNull,
        );
        expect(h.backend.openRequests, isEmpty);
        completer.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/late.m3u8',
            mediaKind: StreamMediaKind.hls,
          ),
        );
        await _settle(80);
        expect(h.backend.openRequests, isEmpty);
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'switching episode cancels prior challenge session and ignores its late callback',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final completers = <String, Completer<WebViewSniffResult>>{};
        sniffer.handler = (request) async {
          final completer = Completer<WebViewSniffResult>();
          completers[request.sessionId] = completer;
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return completer.future;
        };
        final firstFuture = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => sniffer.requests.length == 1,
          reason: 'first sniff request',
        );
        final firstSession = sniffer.requests.first.sessionId;
        final secondFuture = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        final firstResult = await firstFuture.timeout(const Duration(seconds: 10));
        expect(firstResult.opened, isFalse);
        expect(sniffer.cancelled, contains(firstSession));
        await _waitUntil(
          () => sniffer.requests.length == 2,
          reason: 'second sniff request',
        );
        final secondSession = sniffer.requests.last.sessionId;
        expect(secondSession, isNot(firstSession));
        completers[firstSession]!.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/stale-first.m3u8',
            mediaKind: StreamMediaKind.hls,
          ),
        );
        await _settle(60);
        expect(h.backend.openRequests, isEmpty);
        completers[secondSession]!.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/current-second.m3u8',
            mediaKind: StreamMediaKind.hls,
          ),
        );
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'second stream backend open',
        );
        await _settle(80);
        final request = h.backend.openRequests.single;
        h.backend.emitState(
          _videoState(request.uri, const Duration(milliseconds: 600)),
        );
        final secondResult = await secondFuture.timeout(const Duration(seconds: 10));
        expect(
          secondResult.opened,
          isTrue,
          reason: 'outcome=${secondResult.outcome} message=${secondResult.message} '
              'stats=${secondResult.stats?.configuredCandidates}/'
              '${secondResult.stats?.qualifiedAttempts}/'
              '${secondResult.stats?.openAttempts}/'
              '${secondResult.stats?.shardFailures} opens=${h.backend.openRequests.length}',
        );
        expect(
          h.leases.grants.single.mediaUri.toString(),
          'https://media.cdn.test/current-second.m3u8',
        );
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'default construction wires MethodChannelWebViewSniffer into session binding and play request',
    () async {
      const channel = MethodChannel('vela/webview_sniffer');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'sniffMediaPage') {
              return <String, Object?>{
                'status': 'found',
                'mediaUrl': 'https://media.cdn.test/ep1.m3u8',
                'mediaKind': 'hls',
                'headers': <String, Object?>{
                  'Referer': 'https://alpha.example.test/r1/play/1',
                  'User-Agent': 'SniffUA/1.0',
                },
              };
            }
            return null;
          });
      final h = await _Harness.start();
      try {
        expect(
          h.controller.streamPlaybackSession.streamWebViewSniffer,
          isA<MethodChannelWebViewSniffer>(),
        );
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.backend.openRequests.isNotEmpty,
          reason: 'default webview sniff opens stream',
        );
        final request = h.backend.openRequests.last;
        h.backend.emitState(
          _videoState(request.uri, const Duration(milliseconds: 600)),
        );
        final result = await future.timeout(const Duration(seconds: 10));
        expect(
          result.opened,
          isTrue,
          reason:
              'outcome=${result.outcome} message=${result.message} '
              'stats=${result.stats?.configuredCandidates}/'
              '${result.stats?.qualifiedAttempts}/'
              '${result.stats?.openAttempts}/'
              '${result.stats?.shardFailures}',
        );
        expect(
          calls.where((call) => call.method == 'sniffMediaPage'),
          hasLength(1),
        );
        expect(
          h.leases.grants.single.mediaUri.toString(),
          'https://media.cdn.test/ep1.m3u8',
        );
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'manual webview sniff obeys totalTimeout and cancels native',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 1),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(seconds: 1),
          totalTimeout: Duration(milliseconds: 300),
          feedbackDelay: Duration(milliseconds: 20),
        ),
        sniffer: sniffer,
      );
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        sniffer.handler = (request) async {
          await Future<void>.delayed(const Duration(milliseconds: 600));
          return const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/ep1.m3u8',
            mediaKind: StreamMediaKind.hls,
          );
        };
        final future = h.controller.openStreamPlay(
          _intent(manualRuleId: rule.document.id, rules: <CompiledStreamRule>[rule]),
        );
        final result = await future.timeout(const Duration(seconds: 2));
        expect(result.opened, isFalse);
        expect(sniffer.cancelled, contains(sniffer.requests.single.sessionId));
        expect(result.message, contains('超时'));
        expect(h.backend.openRequests, isEmpty);
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'webview session completion clears active challenge prompt immediately',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(sniffer: sniffer);
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        h.server.playPageOverride = '<html><body>no static media</body></html>';
        final completer = Completer<WebViewSniffResult>();
        sniffer.handler = (request) async {
          Future<void>.microtask(() {
            sniffer.challengeController.add(
              WebViewChallengeEvent(sessionId: request.sessionId, url: request.url),
            );
          });
          return completer.future;
        };
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.controller.streamPlaybackSession.streamWebViewChallenge.value !=
              null,
          reason: 'webview challenge notifier',
        );
        final event =
            h.controller.streamPlaybackSession.streamWebViewChallenge.value!;
        expect(
          h.controller.streamPlaybackSession.streamSessionBinding
              .activeWebViewChallenge
              ?.sessionId,
          event.sessionId,
        );
        completer.complete(
          const WebViewSniffResult.error(errorCode: 'site_blocked'),
        );
        await _waitUntil(
          () =>
              h.controller.streamPlaybackSession.streamWebViewChallenge.value ==
                  null &&
              h.controller.streamPlaybackSession.streamSessionBinding
                      .activeWebViewChallenge ==
                  null,
          reason: 'challenge cleared when session ended',
        );
        final result = await future.timeout(const Duration(seconds: 10));
        expect(result.opened, isFalse);
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'webview rule probe query timeout remains bounded',
    () async {
      final sniffer = _BindingSniffer();
      final h = await _Harness.start(
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(milliseconds: 60),
          resolveTimeout: Duration(seconds: 1),
          outputTimeout: Duration(seconds: 1),
          totalTimeout: Duration(milliseconds: 300),
          feedbackDelay: Duration(milliseconds: 20),
        ),
        sniffer: sniffer,
      );
      try {
        final rule = _compileRule(
          name: 'Webview Rule',
          host: 'alpha',
          webview: true,
        );
        await _seedStreamRuleSnapshot(h, rule);
        final gate = Completer<void>();
        h.server.gate = gate;
        sniffer.handler = (request) async =>
            const WebViewSniffResult.found(
              mediaUrl: 'https://media.cdn.test/ep1.m3u8',
              mediaKind: StreamMediaKind.hls,
            );
        final future = h.controller.openStreamPlay(
          _intent(rules: <CompiledStreamRule>[rule]),
        );
        await _waitUntil(
          () => h.server.requests.isNotEmpty,
          reason: 'webview probe started',
        );
        await _settle(150);
        gate.complete();
        final result = await future.timeout(const Duration(seconds: 2));
        expect(result.opened, isFalse);
        expect(result.message, contains('超时'));
        expect(h.backend.openRequests, isEmpty);
      } finally {
        await h.close();
        await sniffer.dispose();
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

final class _BindingSniffer extends StreamWebViewSniffer {
  Future<WebViewSniffResult> Function(WebViewSniffRequest request)? handler;
  final StreamController<WebViewChallengeEvent> challengeController =
      StreamController<WebViewChallengeEvent>.broadcast();
  final StreamController<String> closedController =
      StreamController<String>.broadcast();
  final List<WebViewSniffRequest> requests = <WebViewSniffRequest>[];
  final List<String> shown = <String>[];
  final List<String> hidden = <String>[];
  final List<String> cancelled = <String>[];

  @override
  Stream<WebViewChallengeEvent> get challengeRequired =>
      challengeController.stream;

  @override
  Stream<String> get challengeWindowClosed => closedController.stream;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    final fn = handler;
    if (fn == null) {
      return const WebViewSniffResult.error(errorCode: 'no_media');
    }
    return fn(request);
  }

  bool showChallengeResult = true;

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    shown.add(sessionId);
    return showChallengeResult;
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    hidden.add(sessionId);
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    cancelled.add(sessionId);
  }

  Future<void> dispose() async {
    await challengeController.close();
    await closedController.close();
  }
}
