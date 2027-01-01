import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/gestures.dart' show PointerDeviceKind;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/testing/vela_test_bridge.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/shell/shell_shortcut_dispatcher.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

final class _LoopbackHttpOverrides extends HttpOverrides {}

final class _RecordingSurfaceHost implements NativeVideoSurfaceHost {
  int beginDragCalls = 0;
  int toggleMaximizeCalls = 0;
  int fullscreenToggles = 0;
  WindowStateSnapshot _state = const WindowStateSnapshot();
  final _controller = StreamController<WindowStateSnapshot>.broadcast();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 42;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async {
    fullscreenToggles++;
    final next = !_state.isFullscreen;
    _state = _state.copyWith(isFullscreen: next);
    if (!_controller.isClosed) _controller.add(_state);
    return next;
  }

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {
    beginDragCalls++;
  }

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async {
    toggleMaximizeCalls++;
    final next = !_state.isMaximized;
    _state = _state.copyWith(isMaximized: next);
    if (!_controller.isClosed) _controller.add(_state);
    return next;
  }

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

final class _W6PlayerBackend extends ControlCenterFakePlayerBackend {
  _W6PlayerBackend({NativeVideoSurfaceHost? host})
    : _host = host ?? _RecordingSurfaceHost();

  final NativeVideoSurfaceHost _host;
  final StreamController<PlaybackState> _states =
      StreamController<PlaybackState>.broadcast(sync: true);
  final List<MediaOpenRequest> openRequests = <MediaOpenRequest>[];
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  @override
  Future<void> open(MediaOpenRequest request) async {
    openRequests.add(request);
    _state = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: request.startPosition,
      duration: const Duration(minutes: 24),
    );
    _states.add(_state);
  }

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _states.add(_state);
  }

  @override
  Future<void> dispose() async {
    await _states.close();
    await _host.dispose();
    await super.dispose();
  }
}

/// Fast, non-isolate [LibraryCatalogRepository] implementation for synchronous
/// Flutter widget tests that also tracks read snapshot count to verify
/// `GET /state` never triggers catalog queries.
final class _MemoryCatalogRepository implements LibraryCatalogRepository {
  final Map<String, LibrarySeriesRecord> _series = {};
  final Map<String, Map<String, LibraryEpisodeRecord>> _episodes = {};
  final Map<String, MediaSourceEndpoint> _endpoints = {};
  final Map<SourceItemKey, SourceItemRef> _sourceItems = {};
  final Map<SourceItemKey, SourceItemFacts> _facts = {};
  final List<IdentityOverride> _overrides = [];
  final Map<String, SeriesPreference> _preferences = {};
  final Map<String, ManualBangumiSeriesBinding> _manualBangumi = {};
  final List<DanmakuSeriesBinding> _seriesBindings = [];
  final List<DanmakuEpisodeBinding> _episodeBindings = [];
  final List<PendingPlaybackReport> _pendingReports = [];
  final List<LibraryWatchRecord> _watchHistory = [];
  final List<PendingWatchRecord> _pendingWatch = [];
  final Map<String, String> _displayOverrides = {};

  int readCatalogSnapshotCount = 0;

  @override
  Future<T> readSnapshot<T>(Future<T> Function(LibrarySnapshot view) read) =>
      read(_MemoryView(this));

  @override
  Future<T> transaction<T>(
    Future<T> Function(LibraryTransaction tx) write,
  ) => write(_MemoryView(this));

  @override
  Future<T> readCatalogSnapshot<T>(
    Future<T> Function(LibraryCatalogSnapshot view) read,
  ) {
    readCatalogSnapshotCount++;
    return read(_MemoryView(this));
  }

  @override
  Future<T> catalogTransaction<T>(
    Future<T> Function(LibraryCatalogTransaction tx) write,
  ) => write(_MemoryView(this));

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {}
}

final class _MemoryView implements LibraryCatalogTransaction {
  _MemoryView(this._repo);
  final _MemoryCatalogRepository _repo;

  @override
  Future<List<LibrarySeriesRecord>> series() async =>
      _repo._series.values.toList(growable: false);

  @override
  Future<List<LibraryEpisodeRecord>> episodes(String seriesCanonicalId) async =>
      (_repo._episodes[seriesCanonicalId]?.values ?? const [])
          .toList(growable: false);

  @override
  Future<List<MediaSourceEndpoint>> endpoints() async =>
      _repo._endpoints.values.toList(growable: false);

  @override
  Future<List<SourceItemRef>> sourceItems({String? seriesCanonicalId}) async {
    final all = _repo._sourceItems.values;
    if (seriesCanonicalId == null) return all.toList(growable: false);
    return all
        .where((s) => s.seriesCanonicalId == seriesCanonicalId)
        .toList(growable: false);
  }

  @override
  Future<List<IdentityEvidence>> evidence(SourceItemKey key) async => const [];

  @override
  Future<List<IdentityOverride>> overrides() async =>
      List<IdentityOverride>.of(_repo._overrides);

  @override
  Future<List<LibraryWatchRecord>> watchHistory() async =>
      List<LibraryWatchRecord>.of(_repo._watchHistory);

  @override
  Future<List<PendingWatchRecord>> pendingWatch() async =>
      List<PendingWatchRecord>.of(_repo._pendingWatch);

  @override
  Future<List<DanmakuEpisodeBinding>> episodeBindings() async =>
      List<DanmakuEpisodeBinding>.of(_repo._episodeBindings);

  @override
  Future<List<DanmakuSeriesBinding>> seriesBindings() async =>
      List<DanmakuSeriesBinding>.of(_repo._seriesBindings);

  @override
  Future<Map<String, String>> displayOverrides() async =>
      Map<String, String>.of(_repo._displayOverrides);

  @override
  Future<Map<String, ManualBangumiSeriesBinding>> manualBangumiBindings() async =>
      Map<String, ManualBangumiSeriesBinding>.of(_repo._manualBangumi);

  @override
  Future<SeriesPreference?> preference(String seriesCanonicalId) async =>
      _repo._preferences[seriesCanonicalId];

  @override
  Future<SeriesPreference?> resolvedPreference(String seriesCanonicalId) async {
    final engine = IdentityResolutionEngine(_repo._overrides);
    final root = engine.resolveSeries(seriesCanonicalId);
    final mergedSources = <SeriesPreference>[];
    for (final o in _repo._overrides.reversed) {
      if (o.revertedAt == null &&
          o.kind == IdentityOverrideKind.merge &&
          engine.resolveSeries(o.fromSeriesId) == root) {
        final p = _repo._preferences[o.fromSeriesId];
        if (p != null) mergedSources.add(p);
      }
    }
    return resolveMergedSeriesPreference(
      target: _repo._preferences[root],
      sources: mergedSources,
    );
  }

  @override
  Future<List<OfflineDanmakuIndexEntry>> offlineIndex(DanmakuBindingKey key) async =>
      const [];

  @override
  Future<LibraryProfileImport?> pendingImport() async => null;

  @override
  Future<LibrarySeriesPage> querySeries(LibrarySeriesQuery query) async =>
      LibrarySeriesPage(items: _repo._series.values.toList(growable: false));

  @override
  Future<List<SourceItemRef>> sourcesForEpisode(
    String seriesCanonicalId,
    String episodeKey,
  ) async {
    final engine = IdentityResolutionEngine(_repo._overrides);
    final root = engine.resolveSeries(seriesCanonicalId);
    return _repo._sourceItems.values
        .where((s) => s.episodeKey == episodeKey && engine.resolve(s) == root)
        .toList(growable: false);
  }

  @override
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(
    Iterable<SourceItemKey> keys,
  ) async {
    return {
      for (final k in keys)
        if (_repo._facts[k] != null) k: _repo._facts[k]!,
    };
  }

  @override
  Future<List<PendingPlaybackReport>> pendingPlaybackReports({
    String? endpointId,
  }) async =>
      _repo._pendingReports
          .where((r) => endpointId == null || r.endpointId == endpointId)
          .toList(growable: false);

  @override
  Future<void> putSeries(LibrarySeriesRecord series) async {
    _repo._series[series.canonicalId] = series;
  }

  @override
  Future<void> putEpisode(LibraryEpisodeRecord episode) async {
    _repo._episodes
        .putIfAbsent(episode.seriesCanonicalId, () => {})[episode.episodeKey] =
        episode;
  }

  @override
  Future<void> putEndpoint(MediaSourceEndpoint endpoint) async {
    _repo._endpoints[endpoint.endpointId] = endpoint;
  }

  @override
  Future<void> putSourceItem(SourceItemRef item) async {
    _repo._sourceItems[item.key] = item;
  }

  @override
  Future<void> removeEndpoint(String endpointId) async {
    _repo._endpoints.remove(endpointId);
  }

  @override
  Future<void> removeSourceItem(SourceItemKey key) async {
    _repo._sourceItems.remove(key);
  }

  @override
  Future<void> appendEvidence(IdentityEvidence evidence) async {}

  @override
  Future<void> appendOverride(IdentityOverride decision) async {
    _repo._overrides.add(decision);
  }

  @override
  Future<void> revertOverride(String overrideId, DateTime at) async {
    for (var i = 0; i < _repo._overrides.length; i++) {
      if (_repo._overrides[i].overrideId == overrideId) {
        _repo._overrides[i] = _repo._overrides[i].revert(at);
      }
    }
  }

  @override
  Future<void> putWatch(LibraryWatchRecord watch) async {}

  @override
  Future<void> removeWatch(String recordId) async {}

  @override
  Future<void> putPendingWatch(PendingWatchRecord record) async {}

  @override
  Future<void> setEpisodeBinding(
    DanmakuBindingKey key,
    DanmakuEpisodeBinding? value,
  ) async {}

  @override
  Future<void> setSeriesBinding(
    String seriesKey,
    DanmakuSeriesBinding? value,
  ) async {}

  @override
  Future<void> setDisplayOverride(String key, String? title) async {}

  @override
  Future<void> setManualBangumiBinding(
    String key,
    ManualBangumiSeriesBinding? value,
  ) async {
    if (value == null) {
      _repo._manualBangumi.remove(key);
    } else {
      _repo._manualBangumi[key] = value;
    }
  }

  @override
  Future<void> setPreference(
    String seriesCanonicalId,
    SeriesPreference? value,
  ) async {
    if (value == null) {
      _repo._preferences.remove(seriesCanonicalId);
    } else {
      _repo._preferences[seriesCanonicalId] = value;
    }
  }

  @override
  Future<void> putOfflineIndex(OfflineDanmakuIndexEntry entry) async {}

  @override
  Future<void> removeOfflineIndex(
    DanmakuBindingKey key,
    String sourceId,
  ) async {}

  @override
  Future<void> prepareImport(String operationId, VelaProfileBackup profile) async {}

  @override
  Future<void> markImportApplied(String operationId) async {}

  @override
  Future<void> finishImport(String operationId) async {}

  @override
  Future<void> applyScanBatch(LibraryScanBatch batch) async {
    for (final row in batch.items) {
      _repo._sourceItems[row.item.key] = row.item;
      _repo._facts[row.item.key] = row.facts;
    }
  }

  @override
  Future<void> finishScan(LibraryScanCompletion completion) async {}

  @override
  Future<void> patchEpisodeMetadata(EpisodeMetadataPatch patch) async {}

  @override
  Future<void> commitProgress(ProgressCommit commit) async {}

  @override
  Future<void> putPendingPlaybackReport(PendingPlaybackReport report) async {}

  @override
  Future<void> ackPendingPlaybackReport(
    String reportKey,
    int ackedRevision,
  ) async {}
}

VelaPlayerController _buildShellController({
  required Directory tempDir,
  required _W6PlayerBackend backend,
  LibraryCatalogRepository? catalogRepository,
  DesktopLibrary? library,
}) {
  final settings = AppSettingsStore(
    stateFilePath: p.join(tempDir.path, 'settings.json'),
    persistToDisk: false,
  );
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    settingsStore: settings,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: ControlCenterFakeMediaProvider(),
    identityResolver: ControlCenterFakeMediaProvider(),
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    dataDir: VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path}),
    catalogRepository: catalogRepository,
    credentialStore: MemoryCredentialStore(),
    library: library,
    enableLocalFontProbe: false,
  );
}

Future<void> _seedSampleCatalog(
  _MemoryCatalogRepository repo,
  Directory mediaDir, {
  bool includeNetwork = false,
}) async {
  final now = DateTime.utc(2026, 12, 14);
  final ep1File = File(p.join(mediaDir.path, 'Watching_01.mkv'))
    ..writeAsBytesSync(const [1, 2, 3, 4]);
  final epDoneFile = File(p.join(mediaDir.path, 'Completed_01.mkv'))
    ..writeAsBytesSync(const [1, 2, 3, 4]);

  await repo.catalogTransaction((tx) async {
    await tx.putEndpoint(
      MediaSourceEndpoint(
        endpointId: 'local-1',
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: '本地番剧库',
        baseUri: Uri.directory(mediaDir.path),
        lastScannedAt: now,
      ),
    );
    if (includeNetwork) {
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: 'emby-1',
          kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.emby,
          displayName: 'Emby 家庭库',
          baseUri: Uri.parse('https://emby.example.com:8920'),
          credentialRef: 'cred-emby-1',
          lastScannedAt: now,
        ),
      );
    }

    // 1. Watching series (playable)
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: 's-watching',
        displayTitle: '正在追的番剧',
        createdAt: now,
        updatedAt: now,
      ),
    );
    await tx.putEpisode(
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-watching',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '第一话',
        lastPositionMs: 120000,
        durationMs: 1440000,
        watchedMs: 60000,
        lastWatchedAt: now,
        updatedAt: now,
      ),
    );
    await tx.putSourceItem(
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-watching-1',
        kind: MediaSourceKind.localFile,
        locator: ep1File.path,
        seriesCanonicalId: 's-watching',
        episodeKey: 'ep-1',
      ),
    );

    // 2. Completed series (left-click opens drawer, never replays)
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: 's-completed',
        displayTitle: '已看完的番剧',
        createdAt: now.subtract(const Duration(hours: 1)),
        updatedAt: now,
      ),
    );
    await tx.putEpisode(
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-completed',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '完结话',
        lastPositionMs: 1440000,
        durationMs: 1440000,
        watchedMs: 1440000,
        completed: true,
        lastWatchedAt: now.subtract(const Duration(minutes: 30)),
        updatedAt: now,
      ),
    );
    await tx.putSourceItem(
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-completed-1',
        kind: MediaSourceKind.localFile,
        locator: epDoneFile.path,
        seriesCanonicalId: 's-completed',
        episodeKey: 'ep-1',
      ),
    );

    // 3. Unavailable series (no source -> dialog, never black stage)
    await tx.putSeries(
      LibrarySeriesRecord(
        canonicalId: 's-unavail',
        displayTitle: '离线缺源番剧',
        createdAt: now.subtract(const Duration(hours: 2)),
        updatedAt: now,
      ),
    );
    await tx.putEpisode(
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-unavail',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '失联话',
        updatedAt: now,
      ),
    );
  });
}

void showFixtureVideo(VelaPlayerController player) {
  final backend = player.playerBackend as _W6PlayerBackend;
  final initial = backend.currentState;
  for (final ms in [40, 80]) {
    backend._state = initial.copyWith(
      position: initial.position + Duration(milliseconds: ms),
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    );
    backend._states.add(backend._state);
  }
}

/// Reuse the W6 in-memory catalog and shell backend for cold-start transitions.
({VelaPlayerController controller, Future<void> Function() seed}) emptyShellFixture(
  Directory directory,
) {
  final repo = _MemoryCatalogRepository();
  return (
    controller: _buildShellController(
      tempDir: directory,
      backend: _W6PlayerBackend(host: _RecordingSurfaceHost()),
      catalogRepository: repo,
    ),
    seed: () => _seedSampleCatalog(repo, directory),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'M2-R10 cold start never opens SQLite on frame 1 and syncs defaultStartTab asynchronously',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_cold_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final appearanceFile = File(p.join(tempDir.path, 'vela_appearance.json'));
      await tester.runAsync(() async {
        final preloadAppearance = AppearanceStore(file: appearanceFile);
        await preloadAppearance.setDefaultStartTab(WorkspaceStartTab.library);
        preloadAppearance.dispose();
      });

      final appearance = AppearanceStore(file: appearanceFile);
      addTearDown(appearance.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      StartupTimingRecorder.instance.resetForTest();
      addTearDown(StartupTimingRecorder.instance.resetForTest);

      var openCalls = 0;
      final frame = Completer<void>();
      final openGate = Completer<SqliteLibraryRepository>();
      final library = DesktopLibrary(
        VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path}),
        open: (_) {
          openCalls++;
          return openGate.future;
        },
        endOfFrame: () => frame.future,
      );
      final backend = _W6PlayerBackend();
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        library: library,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      // Frame 1: SQLite open MUST NOT have started synchronously during initState/build.
      expect(openCalls, 0);

      // Pump post-frame & let async dart:io hops in AppearanceStore.load() settle
      // without opening SQLite (endOfFrame gate still held).
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump();
        if (find.byType(WorkspaceLibraryView).evaluate().isNotEmpty) break;
      }
      expect(openCalls, 0);

      // defaultStartTab == library synced asynchronously before user touched any tab!
      expect(find.byType(WorkspaceLibraryView), findsOneWidget);

      // Completing endOfFrame schedules SQLite open asynchronously after frame 1.
      frame.complete();
      await tester.pump();
      expect(openCalls, 1);

      const warning = '片库暂时不可用，本次使用临时存储';
      expect(find.text(warning), findsNothing);
      openGate.completeError(StateError('aborted'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(warning), findsOneWidget);
      expect(find.text('退出后，新的观看进度和弹幕绑定可能会丢失。'), findsOneWidget);
      final warningId = controller.activeToast!.id;
      await controller.ensureHistoryLoaded();
      await tester.pump();
      expect(controller.activeToast!.id, warningId);
      await tester.pump(const Duration(seconds: 9));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(warning), findsNothing);
      await tester.runAsync(() => library.close());
      await tester.pump();
    },
  );

  testWidgets(
    'TopBar mutual exclusion: !mediaVisible shows WorkspaceTopBar (+ minimalHideTopBar), mediaVisible shows CustomTitleBar',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_topbar_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await appearance.setNavLayout(WorkspaceNavLayout.topBar);
        await shortcuts.load();
      });

      final host = _RecordingSurfaceHost();
      final backend = _W6PlayerBackend(host: host);
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        catalogRepository: _MemoryCatalogRepository(),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pumpAndSettle();

      // The first-run workspace keeps the opaque stage mask.
      expect(find.text('片库暂时不可用，本次使用临时存储'), findsNothing);
      expect(find.byType(WorkspaceTopBar), findsOneWidget);
      expect(find.byType(CustomTitleBar), findsNothing);
      expect(find.byType(WorkspaceStarOrbitEmptyState), findsOneWidget);
      final mask = tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('workspace-stage-mask')),
      );
      expect(mask.color, const Color(0xFF0D0D0D));

      // Blank area drag & double-tap maximize wire through to NativeVideoSurfaceHost.
      final dragBox = tester.getRect(
        find.byKey(const ValueKey<String>('workspace-top-bar-drag-area')),
      );
      await tester.dragFrom(
        dragBox.topLeft + const Offset(10, 24),
        const Offset(30, 0),
      );
      expect(host.beginDragCalls, 1);

      // Enable minimalHideTopBar via ControlCenter AppearanceSettingsPane.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-top-bar-settings-button')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-appearance')),
      );
      await tester.pumpAndSettle();
      final minSwitch = find
          .descendant(
            of: find.byType(AppearanceSettingsPane),
            matching: find.byType(Switch),
          )
          .last;
      await tester.ensureVisible(minSwitch);
      await tester.pumpAndSettle();
      await tester.tap(minSwitch);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(appearance.preferences.minimalHideTopBar, isTrue);
      expect(
        find.byKey(const ValueKey<String>('workspace-top-bar-surface')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('workspace-top-bar-minimal-sensor')),
        findsOneWidget,
      );

      // Hovering top 8px sensor reveals WorkspaceTopBar surface.
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await gesture.addPointer(location: const Offset(400, 4));
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('workspace-top-bar-surface')),
        findsOneWidget,
      );
      await gesture.removePointer();

      // Open media -> CustomTitleBar mounts and WorkspaceTopBar disappears.
      final video = File(p.join(tempDir.path, 'sample.mkv'))
        ..writeAsBytesSync(const [1, 2, 3]);
      await controller.openMediaItem(
        MediaItem(
          id: 'v1',
          providerId: 'local',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Sample',
          locator: video.path,
        ),
        showToast: false,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(CustomTitleBar), findsOneWidget);
      expect(find.byType(WorkspaceTopBar), findsNothing);

      // Close media -> WorkspaceTopBar returns and CustomTitleBar unmounts.
      await controller.closeCurrentMedia();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(WorkspaceTopBar), findsOneWidget);
      expect(find.byType(CustomTitleBar), findsNothing);
    },
  );

  testWidgets(
    'Home layout toggle (cinemaFocus <-> efficiencyGrid) persists and pure-local hides network filter tabs',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_layout_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final repo = _MemoryCatalogRepository();
      await _seedSampleCatalog(repo, tempDir, includeNetwork: false);

      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      final backend = _W6PlayerBackend();
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        catalogRepository: repo,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
      });

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pumpAndSettle();

      // Cinema Focus by default: WorkspaceHomeView visible with Cinema Hero.
      expect(find.byType(WorkspaceHomeView), findsOneWidget);
      expect(find.byType(WorkspaceCinemaHero), findsOneWidget);

      // Switch to Efficiency Grid via ControlCenter -> AppearanceSettingsPane.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sidebar-settings')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-appearance')),
      );
      await tester.pumpAndSettle();
      final efficiencyChip = find.widgetWithText(ChoiceChip, '效率平铺');
      await tester.ensureVisible(efficiencyChip);
      await tester.pumpAndSettle();
      await tester.tap(efficiencyChip);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(
        appearance.preferences.homeLayoutMode,
        HomeLayoutMode.efficiencyGrid,
      );
      expect(find.byType(WorkspaceCinemaHero), findsNothing);

      // Switch back to Cinema Focus.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sidebar-settings')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-appearance')),
      );
      await tester.pumpAndSettle();
      final cinemaChip = find.widgetWithText(ChoiceChip, '影院焦点');
      await tester.ensureVisible(cinemaChip);
      await tester.pumpAndSettle();
      await tester.tap(cinemaChip);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(appearance.preferences.homeLayoutMode, HomeLayoutMode.cinemaFocus);
      expect(find.byType(WorkspaceCinemaHero), findsOneWidget);

      // Navigate to 番剧库 tab -> pure local hides WebDAV/Emby/Jellyfin tabs,
      // and posters never display progress bars.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sidebar-tab-library')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(WorkspaceLibraryView), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('workspace-library-filter-all')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('workspace-library-filter-local')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('workspace-library-filter-emby')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(WorkspaceLibraryView),
          matching: find.byType(LinearProgressIndicator),
        ),
        findsNothing,
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        final pending = tempDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.tmp'))
            .toList();
        if (pending.isEmpty) break;
      }
    },
  );

  test(
    'S-01 Esc 8-rung ladder prioritizes CommandPalette -> ControlCenter -> SeriesDrawer -> OsdPopover -> TextInput -> QueueDrawer -> Stats -> Fullscreen',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('vela_w6_s01_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final host = _RecordingSurfaceHost();
      final backend = _W6PlayerBackend(host: host);
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
      );
      addTearDown(controller.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      var palette = true;
      var center = true;
      var drawer = true;
      var popover = true;
      var textFocused = true;
      var queue = true;
      final stats = ValueNotifier<MediaStatsOverlayMode>(
        MediaStatsOverlayMode.temporary,
      );
      addTearDown(stats.dispose);
      await controller.initialize();
      await host.toggleFullscreen();
      await Future<void>.delayed(Duration.zero);

      final dispatcher = ShellShortcutDispatcher(
        readController: () => controller,
        readShortcuts: () => shortcuts,
        isTextInputFocused: () => textFocused,
        isDanmakuFocused: () => textFocused,
        isCommandPaletteOpen: () => palette,
        isControlCenterOpen: () => center,
        isSeriesDrawerOpen: () => drawer,
        isQueueDrawerOpen: () => queue,
        isSearchDialogOpen: () => false,
        isOsdPopoverOpen: () => popover,
        statsOverlayMode: stats,
        statsOverlayKey: GlobalKey<MediaStatsOverlayState>(),
        onCloseCommandPalette: () => palette = false,
        onToggleCommandPalette: () {},
        onCloseControlCenter: () => center = false,
        onCloseSeriesDrawer: () => drawer = false,
        onToggleDiagnosticsCenter: () {},
        onCloseOsdPopover: () => popover = false,
        onCloseEpisodeQueue: () => queue = false,
        onDismissTextInput: () => textFocused = false,
        onHideTextInputInControlCenter: () => textFocused = false,
        onBumpOsdVisibility: () {},
        onSpeedBoostChanged: () {},
      );
      addTearDown(dispatcher.dispose);

      final node = FocusNode();
      addTearDown(node.dispose);
      const esc = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.escape,
        logicalKey: LogicalKeyboardKey.escape,
        timeStamp: Duration.zero,
      );

      // Rung 1: CommandPalette
      dispatcher.handleKeyEvent(node, esc);
      expect(palette, isFalse);
      expect(center, isTrue);

      // Rung 2: ControlCenter (unfocuses input first if focused, then closes center)
      dispatcher.handleKeyEvent(node, esc);
      expect(textFocused, isFalse);
      expect(center, isTrue);
      dispatcher.handleKeyEvent(node, esc);
      expect(center, isFalse);
      expect(drawer, isTrue);

      // Rung 3: SeriesDrawer
      dispatcher.handleKeyEvent(node, esc);
      expect(drawer, isFalse);
      expect(popover, isTrue);

      // Rung 4: OSD Popover
      dispatcher.handleKeyEvent(node, esc);
      expect(popover, isFalse);
      expect(queue, isTrue);

      // Rung 5: TextInput (re-arm text focus to verify rung 5 before rung 6)
      textFocused = true;
      dispatcher.handleKeyEvent(node, esc);
      expect(textFocused, isFalse);
      expect(queue, isTrue);

      // Rung 6: QueueDrawer
      dispatcher.handleKeyEvent(node, esc);
      expect(queue, isFalse);
      expect(stats.value, MediaStatsOverlayMode.temporary);

      // Rung 7: MediaStats
      dispatcher.handleKeyEvent(node, esc);
      expect(stats.value, MediaStatsOverlayMode.hidden);
      expect(controller.windowState.isFullscreen, isTrue);

      // Rung 8: Fullscreen
      dispatcher.handleKeyEvent(node, esc);
      await Future<void>.delayed(Duration.zero);
      expect(controller.windowState.isFullscreen, isFalse);
    },
  );

  testWidgets(
    'SeriesDrawer blocks underlying shortcuts, respects Esc ladder above overlays, and prevents click-through while open AND during 160ms close animation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_drawer_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final repo = _MemoryCatalogRepository();
      await _seedSampleCatalog(repo, tempDir);

      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      final backend = _W6PlayerBackend();
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        catalogRepository: repo,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
      });

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pumpAndSettle();

      // Open drawer via completed card (6-state completed -> openDrawer).
      final completedPoster = find.byKey(
        const ValueKey<String>('workspace-home-poster-s-completed'),
      );
      await tester.ensureVisible(completedPoster);
      await tester.tap(completedPoster);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('workspace-series-drawer-panel')),
        findsOneWidget,
      );

      // Underlying quality shortcut (digit 1) is blocked while drawer is open.
      final slotBefore = controller.activeSlot;
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
      await tester.pump();
      expect(controller.activeSlot, slotBefore);

      // Stack CommandPalette above SeriesDrawer -> 1st Esc closes palette, drawer stays open!
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(CommandPaletteOverlay), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(CommandPaletteOverlay), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('workspace-series-drawer-panel')),
        findsOneWidget,
      );

      // Tapping scrim directly over the playable watching card closes drawer with 0 playback leak!
      final watchingCard = find.byKey(
        const ValueKey<String>('workspace-continue-card-s-watching'),
      );
      final watchingCenter = tester.getCenter(watchingCard);
      await tester.tapAt(watchingCenter);
      expect(backend.openRequests, isEmpty);

      // Mid-way (50ms) through the 160ms closing animation: tapping over watchingCard STILL blocks!
      await tester.pump(const Duration(milliseconds: 50));
      final drawerState = tester.state<WorkspaceSeriesDrawerState>(
        find.byType(WorkspaceSeriesDrawer),
      );
      expect(drawerState.isAnimating, isTrue);
      await tester.tapAt(watchingCenter);
      expect(
        backend.openRequests,
        isEmpty,
        reason: 'Click leaked through closing drawer scrim!',
      );

      // After animation settles, hovering watchingCard renders neither ▶ nor ···, and tapping re-opens detail/drawer.
      await tester.pumpAndSettle();
      expect(drawerState.isVisibleOrClosing, isFalse);
      await tester.ensureVisible(watchingCard);
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(watchingCard));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: watchingCard,
          matching: find.byKey(const ValueKey<String>('vela-poster-quick-play')),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: watchingCard,
          matching: find.byIcon(Icons.more_horiz_rounded),
        ),
        findsNothing,
      );
      await tester.tap(watchingCard);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('workspace-series-drawer-panel')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    '6-state click-to-play unavailable never enters black stage, Ctrl+K jumps to series/source, and single-series null vs 0 preference persists',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_6state_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final repo = _MemoryCatalogRepository();
      await _seedSampleCatalog(repo, tempDir, includeNetwork: true);

      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      final backend = _W6PlayerBackend();
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        catalogRepository: repo,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
      });

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pumpAndSettle();

      // Unavailable series left-click shows clear dialog and NEVER opens black playback stage.
      final unavailCard = find.byKey(
        const ValueKey<String>('workspace-home-poster-s-unavail'),
      );
      await tester.ensureVisible(unavailCard);
      await tester.tap(unavailCard);
      await tester.pumpAndSettle();
      expect(find.textContaining('无法开始播放'), findsOneWidget);
      expect(controller.mediaVisible, isFalse);
      expect(backend.openRequests, isEmpty);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Ctrl+K search series -> opens SeriesDrawer for that series.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(CommandPaletteOverlay), findsOneWidget);

      await tester.enterText(
        find.descendant(
          of: find.byType(CommandPaletteOverlay),
          matching: find.byType(TextField),
        ),
        '正在追的番剧',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('番剧 · 正在追的番剧'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('workspace-series-drawer-panel')),
        findsOneWidget,
      );

      // Single-series danmaku offset: null (跟随全局) -> 0 (设 0s -> explicit zero).
      expect(find.text('跟随全局'), findsWidgets);
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('workspace-drawer-offset-zero')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-drawer-offset-zero')),
      );
      await tester.pumpAndSettle();
      final savedPref = await repo.readCatalogSnapshot(
        (v) => v.preference('s-watching'),
      );
      expect(savedPref?.danmakuOffsetMs, 0);

      // Close drawer, Ctrl+K search source -> jumps to 片源 tab & selects endpoint.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(CommandPaletteOverlay),
          matching: find.byType(TextField),
        ),
        'Emby 家庭库',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('片源 · Emby 家庭库'));
      await tester.pumpAndSettle();

      expect(find.byType(WorkspaceSourcesView), findsOneWidget);
      expect(find.text('https://emby.example.com:8920'), findsOneWidget);

      // Remove endpoint dialog explicitly states original files are NOT deleted.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sources-remove')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('不会删除原始文件'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'VelaTestBridge GET /state returns bounded workspace + sourcePlayback primitives with 0 sentinel leaks and 0 SQLite queries',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_w6_bridge_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final repo = _MemoryCatalogRepository();
      final now = DateTime.utc(2026, 12, 14);
      const secretTitle = 'SecretTitleSentinelXYZ';
      const secretEpTitle = 'SecretEpisodeSentinelABC';
      const secretProviderItem = 'provider-secret-999';
      const secretPassword = 'PASS_SENTINEL_SECRET';

      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'emby-sentinel',
            kind: MediaSourceKind.privateCloud,
            protocol: MediaSourceProtocol.emby,
            displayName: 'NasSecretName',
            baseUri: Uri.parse('https://nas.secret.example:8920'),
            credentialRef: 'cred-sentinel',
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'series-sentinel',
            displayTitle: secretTitle,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'series-sentinel',
            episodeKey: 'ep-1',
            episodeNumber: 1,
            title: secretEpTitle,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'emby-sentinel',
            providerItemId: secretProviderItem,
            kind: MediaSourceKind.privateCloud,
            locator: 'vela-source://emby-sentinel/$secretProviderItem',
            seriesCanonicalId: 'series-sentinel',
            episodeKey: 'ep-1',
          ),
        );
      });

      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      await tester.runAsync(
        () => appearance.setHomeLayoutMode(HomeLayoutMode.cinemaFocus),
      );
      final shortcuts = ShortcutCoordinator(
        file: File(p.join(tempDir.path, 'shortcuts.json')),
      );
      addTearDown(shortcuts.dispose);

      final backend = _W6PlayerBackend();
      final controller = _buildShellController(
        tempDir: tempDir,
        backend: backend,
        catalogRepository: repo,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
      });

      await tester.pumpWidget(
        VelaDesktopApp(
          controller: controller,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pumpAndSettle();

      // Open drawer to verify seriesDrawerOpen = true in /state.
      await tester.tap(find.byKey(const ValueKey<String>('workspace-hero-drawer-button')));
      await tester.pumpAndSettle();

      final bridge = VelaTestBridge(controller, appearanceStore: appearance);
      addTearDown(bridge.close);
      final token = 'cd' * 32;
      final port = await tester.runAsync(() async {
        final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final p = s.port;
        await s.close();
        await bridge.start({
          'VELA_TEST_BRIDGE_PORT': '$p',
          'VELA_TEST_BRIDGE_TOKEN': token,
        });
        return p;
      });
      if (!kVelaTestBridgeEnabled) return;

      final readsBeforeState = repo.readCatalogSnapshotCount;
      final responseBody = await tester.runAsync(() async {
        final client = _LoopbackHttpOverrides().createHttpClient(null)
          ..findProxy = (_) => 'DIRECT';
        try {
          final req = await client.openUrl(
            'GET',
            Uri.http('127.0.0.1:$port', '/state'),
          );
          req.headers.set('Authorization', 'Bearer $token');
          final res = await req.close();
          expect(res.statusCode, 200);
          return await res.transform(utf8.decoder).join();
        } finally {
          client.close(force: true);
        }
      });

      // Zero extra SQLite queries during GET /state!
      expect(repo.readCatalogSnapshotCount, readsBeforeState);

      // Zero sentinel hits in /state payload!
      for (final forbidden in [
        secretTitle,
        secretEpTitle,
        secretProviderItem,
        secretPassword,
        'nas.secret.example',
        'NasSecretName',
        'emby-sentinel',
        'cred-sentinel',
        '://',
      ]) {
        expect(responseBody, isNot(contains(forbidden)));
      }

      final json = jsonDecode(responseBody!) as Map<String, dynamic>;
      expect(json['workspace'], {
        'activeTab': 'home',
        'homeLayoutMode': 'cinemaFocus',
        'minimalHideTopBar': false,
        'seriesDrawerOpen': true,
        'endpointCount': 1,
        'remoteEndpointCount': 1,
        'seriesCount': 1,
        'scanning': false,
      });
      expect(json['sourcePlayback'], {
        'hasActiveSession': false,
        'protocol': null,
        'candidateCount': 0,
        'failedSourceCount': 0,
        'watchedMs': 0,
        'eligible': false,
      });
    },
  );
}
