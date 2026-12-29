import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueListenable, ValueNotifier, visibleForTesting;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../config/index.dart' show AppearanceStore;
import '../../media/bangumi/index.dart';
import '../workspace/stream_rule_binding.dart';
import '../workspace/stream_source_snapshot_binding.dart';
import '../workspace/workspace.dart';
import 'shell_command_palette_helper.dart';
import 'workspace_shell/catalog_projection.dart';
import 'workspace_shell/drawer_and_endpoint_actions.dart';
import 'workspace_shell/hero_and_drawer_projection.dart';
import 'workspace_shell/media_jobs_and_backfill.dart';
import 'workspace_shell/workspace_history_and_labels.dart';
import 'workspace_shell/workspace_preferences_and_nav.dart';

/// Coordinates M2 workspace view models, async catalog projection, drawer/source
/// actions, and lightweight read-only QA telemetry for [VelaShellPage] &
/// [HomeLandingSlot].
///
/// Cold-start safe (M2-R10): construction never opens SQLite, scans disk, reads
/// credentials, or performs network I/O. Initial catalog projection runs only
/// after the first frame and `library.ready()`.
final class WorkspaceShellCoordinator extends ChangeNotifier {
  WorkspaceShellCoordinator({
    required VelaPlayerController controller, required AppearanceStore appearanceStore,
    this.localDirectoryPicker, this.onRequestCloseMediaForPalette,
    this.allowRemoteCoverFetch, this.allowFrameExtraction,
    this.onlineDiscoveryHeroLoader, this.discoveryCache, this.offlineData, this.clock,
  }) {
    _controller = controller;
    _appearanceStore = appearanceStore;
    _cards = WorkspaceCatalogProjection(_isDisposed, _onMediaChanged);
    _nav = WorkspaceNavigation(
      WorkspaceTab.fromStartTab(appearanceStore.preferences.defaultStartTab),
      controller: _currentController, isDisposed: _isDisposed, onChanged: notifyListeners,
      endpointCount: () => endpointCount, publish: _publishBridgeState,
      schedule: () => _jobs.scheduleLandingItems(),
      reloadDrawer: (id) => _presentation.reloadDrawerModel(id),
      onRequestCloseMediaForPalette: onRequestCloseMediaForPalette,
    );
    _history = WorkspaceHistory(
      controller: _currentController, isDisposed: _isDisposed, catalog: () => _catalog,
      sources: () => _cards.sourceEntries, libraryItems: () => _cards.libraryItems,
      endpoints: _cards.endpoint, refresh: refresh, onRecovered: _applyCatalogData,
      discoveryCache: discoveryCache, offlineData: offlineData,
    );
    _presentation = WorkspacePresentation(
      controller: _currentController, isDisposed: _isDisposed, onChanged: notifyListeners,
      cards: _cards, nav: _nav, catalog: () => _catalog, refresh: refresh,
      markSeriesVisible: markSeriesVisible, openSubject: (s) => onOpenDiscoverySubject?.call(s),
      allowRemote: () => _effectiveAllowRemoteCoverFetch, clock: clock,
      onlineDiscoveryHeroLoader: onlineDiscoveryHeroLoader, discoveryCache: discoveryCache,
    );
    _jobs = WorkspaceMediaJobs(
      controller: _currentController, isDisposed: _isDisposed, onChanged: _cards.scheduleArtwork,
      cards: _cards, nav: _nav, history: _history, refresh: refresh,
      allowRemote: () => _effectiveAllowRemoteCoverFetch,
      allowFrames: () => _effectiveAllowFrameExtraction,
      homeLayout: () => _appearanceStore.preferences.homeLayoutMode,
      heroItems: () => _presentation.heroItems, endpoints: () => endpointModels,
      rebuildHero: _cards.scheduleArtwork, invalidateRefresh: () => _refreshRevision++,
      resetWarning: () => _dismissedWarning = null,
    );
    _actions = WorkspaceActions(
      controller: _currentController, isDisposed: _isDisposed, onChanged: notifyListeners,
      cards: _cards, nav: _nav, jobs: _jobs, presentation: _presentation,
      refresh: refresh, publish: _publishBridgeState, localDirectoryPicker: localDirectoryPicker,
    );
  }

  final Future<String?> Function()? localDirectoryPicker;
  final Future<void> Function()? onRequestCloseMediaForPalette;
  final bool? allowRemoteCoverFetch, allowFrameExtraction;
  final Future<List<BangumiSubjectCandidate>> Function()?
      onlineDiscoveryHeroLoader;
  final BangumiDiscoveryCache? discoveryCache;
  final BangumiDataFallbackClient? offlineData;
  final DateTime Function()? clock;

  bool get _effectiveAllowRemoteCoverFetch =>
      allowRemoteCoverFetch ??
      !Platform.environment.containsKey('FLUTTER_TEST');
  bool get _effectiveAllowFrameExtraction =>
      allowFrameExtraction ??
      !Platform.environment.containsKey('FLUTTER_TEST');

  late VelaPlayerController _controller;
  late AppearanceStore _appearanceStore;
  late final WorkspaceCatalogProjection _cards;
  late final WorkspaceNavigation _nav;
  late final WorkspaceHistory _history;
  late final WorkspacePresentation _presentation;
  late final WorkspaceMediaJobs _jobs;
  late final WorkspaceActions _actions;
  VelaPlayerController _currentController() => _controller;
  bool _isDisposed() => _disposed;
  ValueChanged<BangumiSubjectCandidate>? onOpenDiscoverySubject;
  bool _upgradeAfterPlayback = false;
  bool _attached = false;
  bool _disposed = false;
  int _refreshRevision = 0;
  Future<void>? _inFlightRefresh;
  bool _refreshQueued = false;

  final ValueNotifier<WorkspaceBridgeState> _bridgeState =
      ValueNotifier<WorkspaceBridgeState>(WorkspaceBridgeState.initial);

  VelaPlayerController get controller => _controller;
  AppearanceStore get appearanceStore => _appearanceStore;
  ValueListenable<WorkspaceBridgeState> get bridgeStateListenable => _bridgeState;

  WorkspaceTab get activeTab => _nav.activeTab;
  WorkspaceSourcesSegment get activeSourcesSegment => _nav.activeSourcesSegment;
  WorkspaceSourceFilter get libraryFilter => _nav.libraryFilter;
  WorkspaceLibrarySort get librarySort => _nav.librarySort;
  WorkspaceLibraryViewMode get libraryViewMode => _nav.libraryViewMode;
  String? get selectedEndpointId => _nav.selectedEndpointId;
  int get selectedHeroIndex => _nav.selectedHeroIndex;
  bool get isDrawerOpen => _nav.isDrawerOpen;
  WorkspaceDrawerModel? get drawerModel => _presentation.drawerModel;
  bool get isCatalogEmpty => seriesCount == 0 && endpointCount == 0;
  bool get hasNetworkSources => remoteEndpointCount > 0;
  int get seriesCount => _cards.seriesCount;
  int get endpointCount => _cards.endpointCount;
  int get remoteEndpointCount => _cards.remoteEndpointCount;
  bool get isScanning => _actions.isScanning;
  bool get hasPendingMedia => _jobs.hasPendingMedia;

  // Headless consumers read snapshots without a frame pump.
  WorkspaceCatalogProjection get _snapshot {
    if (!hasListeners) _cards.flushArtwork();
    return _cards;
  }

  List<WorkspaceContinueCardModel> get continueItems => _snapshot.continueItems;
  WorkspaceLibraryItems get libraryItems {
    return WorkspaceLibraryItems(_snapshot.libraryItems, markVisible: markSeriesVisible,
      reset: resetAutoMatchedMetadata, dismiss: dismissSharedBangumiWarning,
      showWarning: showSharedBangumiWarning, filter: _nav.practicalFilter, onFilter: setPracticalFilter);
  }
  List<WorkspaceHeroItem> get heroItems {
    if (!hasListeners) _cards.flushArtwork();
    return _presentation.heroItems;
  }
  List<WorkspaceSourceEndpointModel> get endpointModels => _actions.endpointModels;
  List<WorkspaceCommandPaletteSeries> get paletteSeries => _presentation.paletteSeries;
  List<WorkspaceCommandPaletteSource> get paletteSources => _presentation.paletteSources;
  WorkspaceNavigation get navigation => _nav;
  Future<void> flushWorkspacePreferences() => _nav.flushWorkspacePreferences();
  void selectTab(WorkspaceTab tab) => _nav.selectTab(tab);
  void selectSourcesSegment(WorkspaceSourcesSegment segment) => _nav.selectSourcesSegment(segment);
  void setHasOnlineStreamRules(bool value) => _nav.setHasOnlineStreamRules(value);
  void setPracticalFilter(WorkspaceLibraryFilter filter) => _nav.setPracticalFilter(filter);
  void setLibraryFilter(WorkspaceSourceFilter filter) => _nav.setLibraryFilter(filter);
  void setLibrarySort(WorkspaceLibrarySort sort) => _nav.setLibrarySort(sort);
  void setLibraryViewMode(WorkspaceLibraryViewMode mode) => _nav.setLibraryViewMode(mode);
  void selectEndpoint(String endpointId) => _nav.selectEndpoint(endpointId);
  void selectHeroIndex(int index) => _nav.selectHeroIndex(index);
  void closeDrawer() => _nav.closeDrawer();
  Future<void> openSeriesDrawer(String seriesCanonicalId) => _nav.openSeriesDrawer(seriesCanonicalId);
  Future<void> openSeriesFromCommandPalette(String canonicalId) => _nav.openSeriesFromCommandPalette(canonicalId);
  Future<void> openSourceFromCommandPalette(String endpointId) => _nav.openSourceFromCommandPalette(endpointId);
  Future<void> openImportDialog(BuildContext context) => _nav.openImportDialog(context);
  void viewLibraryForEndpoint(String endpointId) => _nav.viewLibraryForEndpoint(_cards.endpoint(endpointId));
  Future<List<WorkspaceHistoryRow>> projectedRows() => _history.projectedRows();
  Future<List<({String title, String detail, DateTime at, VoidCallback open})>>
      historyRows() => _history.historyRows();
  Future<void> showHistory(BuildContext context) async {
    if (_controller.mediaVisible) return _history.showHistory(context);
    _nav.browse(WorkspacePage.history);
  }
  Future<void> playSeries(String seriesCanonicalId, {bool? isMovie}) =>
      _actions.playSeries(seriesCanonicalId, isMovie: isMovie);
  Future<void> retryUnavailableSeries(WorkspaceSeriesCardModel item) => _actions.retryUnavailableSeries(item);
  Future<void> playDrawerPrimary(WorkspaceDrawerModel model) => _actions.playDrawerPrimary(model);
  Future<void> playDrawerEpisode(WorkspaceDrawerEpisodeModel episode, {int? startPositionMs, SourceItemKey? version}) =>
      _actions.playDrawerEpisode(episode, startPositionMs: startPositionMs, version: version);
  Future<void> playDrawerFromFirst(WorkspaceDrawerModel model) => _actions.playDrawerFromFirst(model);
  Future<void> selectDrawerSource(SourceItemKey sourceKey) => _actions.selectDrawerSource(sourceKey);
  Future<void> saveSeriesPreference(SeriesPreference nextPref) => _actions.saveSeriesPreference(nextPref);
  Future<void> revertDrawerMerge(WorkspaceDrawerModel model) => _actions.revertDrawerMerge(model);
  Future<void> openMergeSeriesDialog(BuildContext context, WorkspaceDrawerModel model) =>
      _actions.openMergeSeriesDialog(context, model);
  Future<void> openRebindBangumiDialog(BuildContext context, WorkspaceDrawerModel model) =>
      _actions.openRebindBangumiDialog(context, model);
  @visibleForTesting
  Future<void> applyManualBangumiCandidate(
    String seriesCanonicalId,
    BangumiSubjectCandidate candidate, {
    String? currentTitleForDanmakuInvalidation,
  }) => _actions.applyManualBangumiCandidate(seriesCanonicalId, candidate,
      currentTitleForDanmakuInvalidation: currentTitleForDanmakuInvalidation);
  Future<void> refreshDrawerDanmaku(WorkspaceDrawerModel model) => _actions.refreshDrawerDanmaku(model);
  Future<String?> pickLocalDirectory() => _actions.pickLocalDirectory();
  Future<void> saveEndpointDraft(WorkspaceSourceDraft draft) => _actions.saveEndpointDraft(draft);
  Future<void> removeEndpoint(String endpointId) => _actions.removeEndpoint(endpointId);
  Future<void> toggleEndpointEnabled(String endpointId, bool enabled) =>
      _actions.toggleEndpointEnabled(endpointId, enabled);
  Future<void> testEndpointConnection(String endpointId) => _actions.testEndpointConnection(endpointId);
  Future<void> scanEndpoint(String endpointId) => _actions.scanEndpoint(endpointId);
  Future<void> cancelEndpointScan(String endpointId) => _actions.cancelEndpointScan(endpointId);
  Future<void> scanAllEndpoints() => _actions.scanAllEndpoints();
  Future<void> resetAutoMatchedMetadata() => _jobs.resetAutoMatchedMetadata();
  void resumeHomeMedia() => _jobs.resumeHomeMedia();
  void markSeriesVisible(Iterable<String> ids) => _jobs.markSeriesVisible(ids);

  void _listen() {
    _controller.workspaceLibrary.activityListenable.addListener(_onActivity);
    _controller.workspaceLibrary.catalogRevisionListenable.addListener(_onCatalogRevisionChanged);
    _controller.enhancementStatus.addListener(_onEnhancementChanged);
    _controller.multiSourcePlayback.activeSessionNotifier.addListener(
      _onPlaybackSessionChanged,
    );
    _controller.library?.workspacePreferencesListenable.addListener(_nav.preferencesChanged);
  }

  void _unlisten() {
    _controller.workspaceLibrary.activityListenable.removeListener(_onActivity);
    _controller.workspaceLibrary.catalogRevisionListenable.removeListener(_onCatalogRevisionChanged);
    _controller.enhancementStatus.removeListener(_onEnhancementChanged);
    _controller.multiSourcePlayback.activeSessionNotifier.removeListener(
      _onPlaybackSessionChanged,
    );
    _controller.library?.workspacePreferencesListenable.removeListener(_nav.preferencesChanged);
    detachWorkspaceProbe(_controller, _bridgeState);
  }

  void _attachBridge() {
    attachWorkspaceProbe(
      _controller,
      workspaceState: _bridgeState,
      appearanceStore: _appearanceStore,
    );
    _publishBridgeState();
  }

  void attach() {
    if (_disposed || _attached) return;
    _attached = true;
    _appearanceStore.preferencesListenable.addListener(_jobs.scheduleScenes);
    _listen();
    _attachBridge();
    unawaited(
      _appearanceStore.load().then((_) {
        if (_disposed) return;
        _nav.applyDefaultTab(WorkspaceTab.fromStartTab(_appearanceStore.preferences.defaultStartTab));
      }),
    );
  }

  void scheduleInitialSync() {
    if (_disposed) return;
    unawaited(_deferredInitialRefresh());
  }

  Future<void> _deferredInitialRefresh() async {
    if (_disposed) return;
    if (_controller.library != null && !await _nav.loadPreferences()) return;
    if (_disposed) return;
    await _upgradeAndRefresh();
    if (_disposed) return;
    unawaited(_refreshOnlineStreamRulesPresence());
    unawaited(_presentation.loadOnlineHeroFallback());
  }

  Future<void> _refreshOnlineStreamRulesPresence() async {
    if (_disposed) return;
    try {
      final raw = await readWorkspaceRules(_controller, (resolve) =>
          StreamSourceSnapshotBinding(repositoryResolver: resolve, clock: clock).readRuleSnapshot());
      if (_disposed || raw == null || raw.trim().isEmpty) return;
      final parsed = StreamRuleBindingSnapshot.parseSnapshot(raw);
      var hasRules = parsed.rules.isNotEmpty;
      if (!hasRules) {
        final aggregate = StreamSourceSnapshotCodec.decode(raw);
        hasRules = aggregate.collection.repositories.isNotEmpty ||
            aggregate.collection.directItems.isNotEmpty;
      }
      setHasOnlineStreamRules(hasRules);
    } catch (_) {
      // Fail-open: default segment logic remains valid without blocking startup.
    }
  }

  Future<void> _upgradeAndRefresh() async {
    final library = _controller.workspaceLibrary;
    if (library.currentRepository != null) {
      // A restored queue can already own logical keys when the shell mounts.
      // Replacing them mid-session invalidates progress writes and auto-next.
      _upgradeAfterPlayback = _controller.multiSourcePlayback.activeLogicalEpisode != null;
      if (_upgradeAfterPlayback) {
        await refresh();
        return;
      }
      try {
        await library.upgradeLocalLibrary();
      } catch (_) {
        if (!_disposed) _controller.pushToast('整理番剧库失败，请重新扫描片源');
      }
      if (_disposed || library != _controller.workspaceLibrary) return;
      _jobs.syncMatchGeneration();
      await refresh();
    }
  }

  void rebind({
    required VelaPlayerController controller,
    required AppearanceStore appearanceStore,
  }) {
    if (_disposed) return;
    if (!identical(_controller, controller)) {
      _unlisten();
      _refreshRevision++;
      _nav.resetPreferences();
      _history.reset();
      _controller = controller;
      _listen();
      _catalog = null;
      _upgradeAfterPlayback = false;
      _dismissedWarning = null;
      _cards.clearSeries();
      _jobs.rebind();
      scheduleInitialSync();
    }
    if (!identical(_appearanceStore, appearanceStore)) {
      _appearanceStore.preferencesListenable.removeListener(_jobs.scheduleScenes);
      _appearanceStore = appearanceStore;
      if (_attached) _appearanceStore.preferencesListenable.addListener(_jobs.scheduleScenes);
    }
    _attachBridge();
  }

  void _onCatalogRevisionChanged() {
    if (_jobs.resetting) return;
    _jobs.syncMatchGeneration();
    unawaited(refresh());
  }

  void _onEnhancementChanged() {
    if (_disposed) return;
    unawaited(refresh());
  }

  final _progressReads = <String, Object>{};

  void _onActivity() {
    final library = _controller.workspaceLibrary;
    final id = library.activityListenable.value?.episode.resolvedSeriesId;
    final repo = library.currentRepository;
    final data = _catalog;
    if (id == null || repo == null || data == null || _disposed) return;
    final token = Object();
    _progressReads[id] = token;
    unawaited(() async {
      try {
        final engine = IdentityResolutionEngine(data.overrides);
        final root = engine.resolveSeries(id);
        final ids = {root, for (final s in data.allSeries)
          if (engine.resolveSeries(s.canonicalId) == root) s.canonicalId};
        final rows = await repo.readCatalogSnapshot((view) async => [
          for (final key in ids) ...await view.episodes(key),
        ]);
        if (_disposed || _progressReads[id] != token || !identical(library, _controller.workspaceLibrary)) return;
        if (!identical(_catalog, data)) { await refresh(); return; }
        final merged = WorkspaceLibraryCoordinator.projectMergedEpisodes(root, rows);
        final episodes = library.resumeProjection(merged);
        final sources = _cards.sources(root);
        final card = _cards.libraryItems.where((s) => s.canonicalId == root).firstOrNull;
        if (card == null) return;
        data.episodesByResolvedSeries[root] = merged;
        final next = SeriesPlaybackActionResolver.resolve(
          resolvedSeriesId: root, episodes: episodes, sources: sources, isMovie: card.isMovie,
          selection: SourceSelectionPolicy(identity: engine, facts: data.facts,
            disabledEndpoints: {for (final e in data.endpoints) if (!e.enabled) e.endpointId}));
        final dates = episodes.map((e) => e.lastWatchedAt).whereType<DateTime>().toList()..sort();
        final rep = pickRepresentativeLocalSource(sources: sources,
            representativeEpisode: next.episode, preferredCandidate: next.candidates.firstOrNull);
        final target = _cards.target(root);
        if (target != null && rep?.locator != target.path) {
          _jobs.changeEpisode(root, (manual: target.manual, episode: next.episode, path: rep?.locator));
        }
        _nav.resetHero();
        _cards.applyResolvedSeriesMedia(root, activity: next, watched: dates.lastOrNull);
      } catch (_) {
        if (!_disposed && _progressReads[id] == token) await refresh();
      } finally {
        if (_progressReads[id] == token) _progressReads.remove(id);
      }
    }());
  }

  void _onPlaybackSessionChanged() {
    if (_disposed) return;
    if (_upgradeAfterPlayback && _controller.multiSourcePlayback.activeLogicalEpisode == null) {
      unawaited(_upgradeAndRefresh());
    }
    if (!isDrawerOpen || _nav.drawerSeriesId == null) return;
    unawaited(_presentation.reloadDrawerModel(_nav.drawerSeriesId!));
  }

  /// Refreshes cached catalog projections asynchronously.
  Future<void> refresh() async {
    if (_disposed) return;
    if (_inFlightRefresh != null) {
      _refreshQueued = true;
      return _inFlightRefresh;
    }
    final completer = Completer<void>();
    _inFlightRefresh = completer.future;
    try {
      do {
        _refreshQueued = false;
        await _executeRefresh();
      } while (_refreshQueued && !_disposed);
    } finally {
      _inFlightRefresh = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  int _lastRefreshSnapshotCount = 0;
  Duration _lastRefreshElapsed = Duration.zero;
  int get lastRefreshSnapshotCount => _lastRefreshSnapshotCount;
  Duration get lastRefreshElapsed => _lastRefreshElapsed;
  WorkspaceCatalogData? _catalog;
  String? _dismissedWarning;

  String get _warningKey {
    final ids = _catalog?.shared.keys.toList() ?? [];
    return (ids..sort()).join(',');
  }
  bool get showSharedBangumiWarning =>
      _warningKey.isNotEmpty && _warningKey != _dismissedWarning;

  void dismissSharedBangumiWarning() {
    _dismissedWarning = _warningKey;
    notifyListeners();
  }

  Future<void> _executeRefresh() async {
    final timer = Stopwatch()..start();
    final rev = ++_refreshRevision;
    final repo = await _controller.workspaceLibrary.ensureRepository();
    await _controller.workspaceLibrary.loadRecentOpens();
    if (repo == null || _disposed || rev != _refreshRevision) return;
    final result = await readWorkspaceCatalog(repo);
    if (_disposed || rev != _refreshRevision) return;
    _catalog = result.data;
    await _history.restoreTitles(result.favorites);
    if (_disposed || rev != _refreshRevision) return;
    _lastRefreshSnapshotCount = result.snapshots;
    _applyCatalogData(result.data);
    _lastRefreshElapsed = timer.elapsed;
  }

  void _applyCatalogData(WorkspaceCatalogData data) {
    final projected = _cards.apply(data, controller: _controller, history: _history,
      forgetMedia: _jobs.forgetMedia, resetAttempts: _jobs.resetAttempts,
      backfilledCover: _jobs.backfilledCover);
    _presentation.rebuildHero();
    _actions.buildEndpointModels(data.endpoints, projected);
    _nav.reconcileEndpoints(data, remoteEndpointCount);
    _presentation.updatePalette(endpointModels);
    _jobs.scheduleCatalog(data);
    _publishBridgeState();
    notifyListeners();
    if (isDrawerOpen && _nav.drawerSeriesId != null) {
      unawaited(_presentation.reloadDrawerModel(_nav.drawerSeriesId!));
    }
  }

  void _onMediaChanged(Map<String, WorkspaceSeriesCardModel> updates, bool metadata, bool activity) {
    if (metadata) _presentation.updatePaletteSeries();
    _presentation.rebuildHero();
    for (final id in updates.keys) {
      _actions.updatePreview(id, (card) => updates[card.canonicalId] ?? card);
    }
    final drawer = _nav.drawerSeriesId;
    if (isDrawerOpen && drawer != null && updates.containsKey(drawer)) {
      unawaited(_presentation.reloadDrawerModel(drawer, notify: false));
    }
    if (activity) _jobs.scheduleLandingItems();
    notifyListeners();
  }

  void _publishBridgeState() {
    if (_disposed) return;
    _bridgeState.value = WorkspaceBridgeState(
      activeTab: activeTab.name,
      seriesDrawerOpen: isDrawerOpen,
      endpointCount: endpointCount,
      remoteEndpointCount: remoteEndpointCount,
      seriesCount: seriesCount,
      scanning: isScanning,
      endpointProtocols: Map<String, MediaSourceProtocol>.unmodifiable({
        for (final ep in _cards.endpoints)
          ep.endpointId: effectiveProtocol(ep),
      }),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _history.reset();
    onOpenDiscoverySubject = null;
    _appearanceStore.preferencesListenable.removeListener(_jobs.scheduleScenes);
    _cards.cancelArtwork();
    _jobs.dispose();
    if (_attached) _unlisten();
    _bridgeState.dispose();
    super.dispose();
  }
}
