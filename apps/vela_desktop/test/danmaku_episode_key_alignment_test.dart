// M4 audit regressions (Node 2):
//  * Major 1 — first-open `episodeKey` drift: display metadata must be re-keyed
//    to `episodeIdentity.episodeKey` once identity resolution settles, and a
//    manual rename must still refresh the UI when the raw path was never
//    primed under that key.
//  * Major 2 — phase 2 must merge the remote pool exactly once, and the
//    manual-search offer is only allowed when a sidecar is both
//    configured and actually reachable (launcher missing / cold start that never
//    listened must stay silent).
//
// Deliberately self-contained (own fakes) so it never collides with
// `display_info_controller_test.dart` or `danmaku_auto_load_wiring_test.dart`.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _item = MediaItem(
  id: 'ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: '[ANi] Frieren - 01 [1080p].mkv',
  locator: '[ANi] Frieren - 01 [1080p].mkv',
);

const _episodeKey = 'episode-key-01';
const _locatorKey = '[ani] frieren - 01 [1080p].mkv';

const _identity = MediaEpisodeIdentity(
  episodeKey: _episodeKey,
  series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren'),
  episodeIndex: 1,
);

const _frierenCandidate = BangumiSubjectCandidate(
  id: 400602,
  name: 'Frieren',
  nameCn: '葬送的芙莉莲',
);

void main() {
  late Directory tempDir;
  late LocalWatchHistoryStore history;
  late _FakeBangumiClient client;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_episode_key_');
    history = LocalWatchHistoryStore(persistToDisk: false);
    client = _FakeBangumiClient();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  VelaPlayerController buildController({
    required DanmakuPipeline pipeline,
    MediaEpisodeIdentity? identity = _identity,
  }) {
    return VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: _FakeBackend(),
      qualityEngine: _FakeQualityEngine(),
      danmakuPipeline: pipeline,
      mediaProvider: _IdentityProvider(identity: identity),
      identityResolver: _IdentityProvider(identity: identity),
      historyStore: history,
      titleMatcher: BangumiTitleMatcher(
        client: client,
        overrideStore: history,
        minRequestInterval: Duration.zero,
      ),
    );
  }

  group('Major 1 — first-open episodeKey alignment', () {
    test('display info is re-keyed to the resolved episodeKey', () async {
      final controller = buildController(pipeline: _FakePipeline());
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await pumpEventQueue();

      expect(controller.currentIdentity?.episodeKey, _episodeKey);
      final info = controller.displayInfoListenable.value[_episodeKey];
      expect(info, isNotNull);
      expect(info!.source, DisplayTitleSource.bangumiMatched);
      expect(info.primaryTitle, '葬送的芙莉莲');
      expect(info.bangumiSubjectId, 400602);
      // The locator placeholder and the episodeKey share one series lookup.
      expect(client.queries, hasLength(1));
    });

    test('an override already resolved on the locator key migrates with it',
        () async {
      final controller = buildController(pipeline: _FakePipeline());
      addTearDown(controller.dispose);
      await controller.initialize();
      // Older sessions could persist a rename before any episodeKey existed.
      // Seeded after initialize(): load() resets the in-memory override map.
      await history.setManualTitle(_locatorKey, '旧的名字');

      await controller.openMediaItem(_item, showToast: false);
      await pumpEventQueue();

      final infos = controller.displayInfoListenable.value;
      final migrated = infos[_episodeKey];
      expect(migrated, isNotNull);
      expect(migrated!.source, DisplayTitleSource.manualOverride);
      expect(migrated.primaryTitle, '旧的名字');
      expect(infos.containsKey(_locatorKey), isFalse,
          reason: 'the locator placeholder must not survive the migration');
      expect(client.queries, isEmpty,
          reason: 'a resolved title must never re-query Bangumi');
    });

    test('manual rename refreshes the UI when no raw path was primed',
        () async {
      final controller = buildController(pipeline: _FakePipeline());
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await pumpEventQueue();
      expect(history.findByLocator(_item.locator), isNull);
      final backend = controller.playerBackend as _FakeBackend;
      for (final ms in [40, 80]) {
        backend._stateController.add(PlaybackState(
          currentUri: _item.locator,
          status: PlaybackStatus.playing,
          position: Duration(milliseconds: ms),
          duration: const Duration(minutes: 24),
          tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
        ));
      }
      await pumpEventQueue();
      // Closing clears `_displayRawPaths`, but history keeps the episodeKey
      // entry — exactly the state a resumed rename starts from.
      await controller.closeCurrentMedia();
      expect(controller.displayInfoListenable.value, isEmpty);

      await controller.setManualMediaDisplayTitle(_episodeKey, '我的芙莉莲');

      final info = controller.displayInfoListenable.value[_episodeKey];
      expect(info, isNotNull);
      expect(info!.source, DisplayTitleSource.manualOverride);
      expect(info.primaryTitle, '我的芙莉莲');
      expect(history.getManualTitle(_episodeKey), '我的芙莉莲');
    });
  });

  group('Major 2 — phase 2 merge and prompt gating', () {
    test('a remote hit is merged exactly once (no re-apply on completed)',
        () async {
      final pipeline = _StubPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarConfigured: true,
      )..matchResult = _remoteMatch();
      addTearDown(pipeline.dispose);
      final controller = buildController(pipeline: pipeline);
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await _waitFor(
        () => controller.danmakuSources.any((s) => s.sourceId == 'danmu_api'),
      );
      await pumpEventQueue();

      expect(pipeline.applyRemoteCalls, 1);
      // Phase 1 rebuild + phase 2 rebuild; a duplicated merge would bump twice.
      expect(pipeline.timelineRevision, 2);
      expect(pipeline.mergedComments, hasLength(2));
      expect(controller.danmakuSearchPromptVersion, 0);
    });

    test('no sidecar and no local danmaku never opens the search prompt',
        () async {
      final pipeline = _StubPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarConfigured: false,
      );
      addTearDown(pipeline.dispose);
      final controller = buildController(pipeline: pipeline);
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await _waitFor(() => pipeline.timelineRevision >= 1);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(pipeline.applyRemoteCalls, 0);
      expect(controller.danmakuSearchPromptVersion, 0,
          reason: 'an unconfigured sidecar must never pop the search dialog');
    });

    test('manual search offer expires on episode or source change',
        () async {
      final pipeline = _StubPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarConfigured: true,
      );
      addTearDown(pipeline.dispose);
      final controller = buildController(pipeline: pipeline);
      addTearDown(controller.dispose);
      await controller.initialize();

      Future<VelaToastMessage> offerFor(MediaItem item) async {
        final previousId = controller.activeToast?.id;
        await controller.openMediaItem(item, showToast: false);
        await _waitFor(() =>
            controller.activeToast?.id != previousId &&
            controller.activeToast?.title == '未自动匹配到弹幕');
        expect(controller.danmakuSearchPromptVersion, 0);
        return controller.activeToast!;
      }

      MediaItem secondEpisode(String locator) => MediaItem(
        id: 'ep2',
        providerId: _item.providerId,
        kind: _item.kind,
        displayTitle: 'Frieren - 02',
        locator: locator,
      );

      final first = await offerFor(_item);
      final second = await offerFor(secondEpisode('Frieren - 02.mkv'));
      first.onAction!();
      expect(controller.danmakuSearchPromptVersion, 0);
      final changed = await offerFor(secondEpisode('Frieren - 02.mp4'));
      second.onAction!();
      expect(controller.danmakuSearchPromptVersion, 0);

      expect(pipeline.applyRemoteCalls, 0);
      changed.onAction!();
      changed.onAction!();
      expect(controller.danmakuSearchPromptVersion, 1);
      expect(controller.lastSearchPromptAuto, isFalse);
    });

    test('a configured but unreachable sidecar never opens the search prompt',
        () async {
      // Real-machine Major (4.2): the launcher was missing, yet the dialog
      // auto-opened after ~6 s. `canQuerySidecar` is configuration-only, so the
      // prompt must be gated on the launcher error / reachability instead.
      final pipeline = _StubPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarConfigured: true,
        sidecarReachable: false,
        sidecarError: '未找到侧车启动器：H:/vela/tools/danmu-api/launch.cmd',
      );
      addTearDown(pipeline.dispose);
      final controller = buildController(pipeline: pipeline);
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await _waitFor(
        () => controller.activeToast?.title == '弹幕服务启动失败',
      );
      await pumpEventQueue();

      expect(controller.danmakuSearchPromptVersion, 0,
          reason: 'a configured but dead sidecar must never pop the dialog');
      expect(controller.lastSearchPromptAuto, isFalse);
      expect(pipeline.applyRemoteCalls, 0);
      // The launch failure stays visible as a warning instead of a dialog.
      expect(controller.activeToast?.kind, VelaToastKind.warning);
      expect(controller.activeToast?.subtitle, '弹幕服务未就绪，请稍后重试');
    });

    test('a sidecar that never became reachable is not prompted', () async {
      // Cold start in progress: `lastError` is still empty because the launcher
      // cleared it before polling, so only the confirming ensure probe can tell
      // that the process never listened.
      final pipeline = _StubPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarConfigured: true,
        sidecarReachable: false,
      );
      addTearDown(pipeline.dispose);
      final controller = buildController(pipeline: pipeline);
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(_item, showToast: false);
      await _waitFor(
        () => controller.activeToast?.title == '弹幕服务启动失败',
      );
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(controller.danmakuSearchPromptVersion, 0,
          reason: 'an unreachable sidecar must never pop the search dialog');
      expect(controller.lastSearchPromptAuto, isFalse);
      expect(controller.activeToast?.subtitle, '弹幕服务未就绪，请稍后重试');
    });
  });
}

DanmuMatchFetchResult _remoteMatch() => DanmuMatchFetchResult(
      label: '葬送的芙莉莲 · 第1话',
      episodeId: 4001,
      comments: const <DanmakuComment>[
        DanmakuComment(
          id: 'r-1',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 5),
          text: '远端弹幕一',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
        DanmakuComment(
          id: 'r-2',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 9),
          text: '远端弹幕二',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
      serverUrl: 'http://127.0.0.1:9321',
      serverLabel: 'danmu_api',
    );

/// Polls [condition] on the real event loop so phase-1 file I/O can settle.
Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within 5s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Real pipeline with the network-facing edges stubbed, so the controller's
/// C2 wiring (coordinator + onUpdate) runs end to end without HTTP.
class _StubPipeline extends VelaDanmakuPipeline {
  _StubPipeline({
    required String userDanmakuDir,
    required this.sidecarConfigured,
    this.sidecarReachable = true,
    this.sidecarError = '',
  }) : super(userDanmakuDir: userDanmakuDir);

  final bool sidecarConfigured;

  /// Whether [ensureSidecarAvailable] reports a reachable process. Kept apart
  /// from [sidecarConfigured] so a configured-but-dead sidecar can be modelled.
  final bool sidecarReachable;

  /// Mirrors the real client's `_lastError`, which the launcher writes when it
  /// cannot spawn the process.
  final String sidecarError;

  int applyRemoteCalls = 0;
  DanmuMatchFetchResult? matchResult;

  @override
  bool get canQuerySidecar => sidecarConfigured;

  @override
  String get sidecarLastError => sidecarError;

  @override
  Future<bool> ensureSidecarAvailable() async => sidecarReachable;

  @override
  Future<List<DanmakuComment>> fetchSidecarComments(
    int episodeId, {
    DanmuMatchRun? execution,
    String? serverUrl,
    Duration? timeoutOverride,
  }) async =>
      const <DanmakuComment>[];

  @override
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) async =>
      matchResult;

  @override
  Future<DanmakuLoadResult> applyRemoteComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
  }) {
    applyRemoteCalls++;
    return super.applyRemoteComments(
      episodeKey: episodeKey,
      comments: comments,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      sourceId: sourceId,
    );
  }
}

class _FakeBangumiClient implements BangumiSearchClient {
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    queries.add(cleanKeyword);
    return const <BangumiSubjectCandidate>[_frierenCandidate];
  }
}

class _FakeBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final _host = _FakeSurfaceHost();

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => const PlaybackState();

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => null;

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _windowController = StreamController<WindowStateSnapshot>.broadcast();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _windowController.stream;

  @override
  Future<int?> acquireNativeHandle() async => null;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {}

  @override
  Future<bool> toggleFullscreen() async => false;

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _windowController.close();
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();

  static const _slots = <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
  ];

  @override
  List<QualitySlotSpec> get availableSlots => _slots;

  @override
  int get activeSlot => 0;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      _slots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async =>
      null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _FakePipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) =>
      const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) =>
      throw UnimplementedError();

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _IdentityProvider implements MediaSourceProvider, MediaIdentityResolver {
  _IdentityProvider({this.identity});

  final MediaEpisodeIdentity? identity;

  @override
  String get providerId => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => false;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      identity;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      identity;
}
