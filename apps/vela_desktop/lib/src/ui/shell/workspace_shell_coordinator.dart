import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueListenable, ValueNotifier, visibleForTesting;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../app/appearance_store.dart';
import '../../app/vela_player_controller.dart';
import '../../media/local_file_media_source_provider.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../../media/local_library/local_media_classifier.dart';
import '../../media/recent_thumb_cache.dart';
import '../../media/remote/common/remote_credentials.dart';
import '../../app/workspace_library_coordinator.dart';
import '../../config/versioned_file_store.dart';
import '../../testing/vela_test_bridge.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_overlay_transition.dart';
import '../vela_toast.dart';
import '../workspace/workspace.dart';
import 'shell_command_palette_helper.dart';

typedef _CatalogProjectData = ({
  Map<String, List<String>> shared,
  List<MediaSourceEndpoint> endpoints,
  List<IdentityOverride> overrides,
  List<LibrarySeriesRecord> allSeries,
  List<SourceItemRef> allSourceItems,
  Map<SourceItemKey, SourceItemFacts> facts,
  Map<String, ManualBangumiSeriesBinding> manualBindings,
  List<DanmakuSeriesBinding> seriesBindings,
  List<DanmakuEpisodeBinding> episodeBindings,
  Map<String, List<LibraryEpisodeRecord>> episodesByResolvedSeries,
  Map<String, SeriesPreference?> preferencesByResolvedSeries,
});

/// Coordinates M2 workspace view models, async catalog projection, drawer/source
/// actions, and lightweight read-only QA telemetry for [VelaShellPage] &
/// [HomeLandingSlot].
///
/// Cold-start safe (M2-R10): construction never opens SQLite, scans disk, reads
/// credentials, or performs network I/O. Initial catalog projection runs only
/// after the first frame and `library.ready()`.
final class WorkspaceShellCoordinator extends ChangeNotifier {
  WorkspaceShellCoordinator({
    required VelaPlayerController controller,
    required AppearanceStore appearanceStore,
    this.localDirectoryPicker,
    this.onRequestCloseMediaForPalette,
    this.allowRemoteCoverFetch,
    this.allowFrameExtraction,
  }) {
    _controller = controller;
    _matchGeneration = controller.workspaceLibrary.matchGeneration;
    _appearanceStore = appearanceStore;
    _activeTab = WorkspaceTab.fromStartTab(
      appearanceStore.preferences.defaultStartTab,
    );
  }

  final Future<String?> Function()? localDirectoryPicker;
  final Future<void> Function()? onRequestCloseMediaForPalette;
  final bool? allowRemoteCoverFetch;
  final bool? allowFrameExtraction;

  bool get _effectiveAllowRemoteCoverFetch =>
      allowRemoteCoverFetch ??
      !Platform.environment.containsKey('FLUTTER_TEST');
  bool get _effectiveAllowFrameExtraction =>
      allowFrameExtraction ??
      !Platform.environment.containsKey('FLUTTER_TEST');

  static const int _maxConcurrentRemoteCoverJobs = 2;

  late VelaPlayerController _controller;
  late AppearanceStore _appearanceStore;

  late WorkspaceTab _activeTab;
  bool _userSelectedTab = false;
  WorkspaceSourceFilter _libraryFilter = WorkspaceSourceFilter.all;
  WorkspaceLibrarySort _librarySort = WorkspaceLibrarySort.lastWatched;
  WorkspaceLibraryViewMode _libraryViewMode = WorkspaceLibraryViewMode.grid;
  final _editedPreferences = <String>{};
  Future<void>? _pendingPreferences;
  Future<void>? _savingPreferences;
  Future<void>? _savingFilter;

  Future<void> flushWorkspacePreferences() async {
    await _pendingPreferences;
    await _savingPreferences;
    await _savingFilter;
  }
  WorkspaceLibraryFilter _practicalFilter = WorkspaceLibraryFilter.all;
  int _filterRevision = 0;
  String? _selectedEndpointId;
  int _selectedHeroIndex = 0;

  bool _drawerOpen = false;
  String? _drawerSeriesId;
  SourceItemKey? _drawerSelectedSourceKey;
  WorkspaceDrawerModel? _drawerModel;

  List<WorkspaceContinueCardModel> _continueItems =
      const <WorkspaceContinueCardModel>[];
  List<WorkspaceSeriesCardModel> _libraryItems =
      const <WorkspaceSeriesCardModel>[];
  List<WorkspaceHeroItem> _heroItems = const <WorkspaceHeroItem>[];
  List<WorkspaceSourceEndpointModel> _endpointModels =
      const <WorkspaceSourceEndpointModel>[];
  List<WorkspaceCommandPaletteSeries> _paletteSeries =
      const <WorkspaceCommandPaletteSeries>[];
  List<WorkspaceCommandPaletteSource> _paletteSources =
      const <WorkspaceCommandPaletteSource>[];

  final Map<String, MediaSourceEndpoint> _endpointsById =
      <String, MediaSourceEndpoint>{};
  final Map<String, LibrarySeriesRecord> _seriesById =
      <String, LibrarySeriesRecord>{};
  final Map<String, List<SourceItemRef>> _sourcesBySeriesId =
      <String, List<SourceItemRef>>{};
  final Map<String, File> _resolvedPosters = <String, File>{};
  final Map<String, File> _resolvedThumbnails = <String, File>{};
  final _targets = <String, ({
    ManualBangumiSeriesBinding? manual, LibraryEpisodeRecord? episode, String? path,
  })>{};
  final _landscapes = <String, File>{};
  final _heroPosters = <String, File>{};
  final _heroFrames = <String, File>{};
  final _matchedAliases = <String, List<String>>{};
  final _pendingRemoteCoverJobs = <String>{};
  final _running = <String, Object>{};
  final _attempted = <String>{};
  int _matchGeneration = 0;
  bool _resetting = false;
  bool _rematchLocal = false;
  bool _upgradeAfterPlayback = false;
  Iterator<String>? _backgroundMatches;
  final Set<Completer<void>> _activeCoverAborts = <Completer<void>>{};
  int _activeRemoteCoverJobs = 0;
  final Set<String> _scanningEndpointIds = <String>{};
  final Map<String, WorkspaceSourceScanProgress> _scanProgressByEndpoint =
      <String, WorkspaceSourceScanProgress>{};
  final Map<String, ConnectionReport> _connectionReportsByEndpoint =
      <String, ConnectionReport>{};

  int _seriesCount = 0;
  int _endpointCount = 0;
  int _remoteEndpointCount = 0;
  bool _attached = false;
  bool _disposed = false;
  int _refreshRevision = 0;
  Future<void>? _inFlightRefresh;
  bool _refreshQueued = false;

  final ValueNotifier<WorkspaceBridgeState> _bridgeState =
      ValueNotifier<WorkspaceBridgeState>(WorkspaceBridgeState.initial);

  VelaPlayerController get controller => _controller;
  AppearanceStore get appearanceStore => _appearanceStore;
  ValueListenable<WorkspaceBridgeState> get bridgeStateListenable =>
      _bridgeState;

  WorkspaceTab get activeTab => _activeTab;
  WorkspaceSourceFilter get libraryFilter => _libraryFilter;
  WorkspaceLibrarySort get librarySort => _librarySort;
  WorkspaceLibraryViewMode get libraryViewMode => _libraryViewMode;
  String? get selectedEndpointId => _selectedEndpointId;
  int get selectedHeroIndex => _selectedHeroIndex;

  bool get isDrawerOpen => _drawerOpen;
  WorkspaceDrawerModel? get drawerModel => _drawerModel;

  bool get isCatalogEmpty => _seriesCount == 0 && _endpointCount == 0;
  bool get hasNetworkSources => _remoteEndpointCount > 0;
  int get seriesCount => _seriesCount;
  int get endpointCount => _endpointCount;
  int get remoteEndpointCount => _remoteEndpointCount;
  bool get isScanning => _scanningEndpointIds.isNotEmpty;

  List<WorkspaceContinueCardModel> get continueItems => _continueItems;
  WorkspaceLibraryItems get libraryItems => WorkspaceLibraryItems(
    _libraryItems, markVisible: markSeriesVisible,
    reset: resetAutoMatchedMetadata, dismiss: dismissSharedBangumiWarning,
    showWarning: showSharedBangumiWarning,
    filter: _practicalFilter, onFilter: setPracticalFilter,
  );
  List<WorkspaceHeroItem> get heroItems => _heroItems;
  List<WorkspaceSourceEndpointModel> get endpointModels => _endpointModels;
  List<WorkspaceCommandPaletteSeries> get paletteSeries => _paletteSeries;
  List<WorkspaceCommandPaletteSource> get paletteSources => _paletteSources;

  /// Attaches listeners without touching SQLite, files, or network.
  void attach() {
    if (_disposed || _attached) return;
    _attached = true;
    _controller.workspaceLibrary.catalogRevisionListenable.addListener(
      _onCatalogRevisionChanged,
    );
    _controller.enhancementStatus.addListener(_onEnhancementChanged);
    _controller.multiSourcePlayback.activeSessionNotifier.addListener(
      _onPlaybackSessionChanged,
    );
    _controller.library?.workspacePreferencesListenable.addListener(
      _onWorkspacePreferencesChanged,
    );
    VelaTestBridge.attachWorkspaceProbe(
      _controller,
      workspaceState: _bridgeState,
      appearanceStore: _appearanceStore,
    );
    _publishBridgeState();
    unawaited(
      _appearanceStore.load().then((_) {
        if (_disposed || _userSelectedTab) return;
        final startTab = WorkspaceTab.fromStartTab(
          _appearanceStore.preferences.defaultStartTab,
        );
        if (_activeTab != startTab) {
          _activeTab = startTab;
          _scheduleLandingItems();
          _publishBridgeState();
          notifyListeners();
        }
      }),
    );
  }

  /// Schedules the deferred post-frame catalog sync (M2-R10).
  void scheduleInitialSync() {
    if (_disposed) return;
    unawaited(_deferredInitialRefresh());
  }

  Future<void> _deferredInitialRefresh() async {
    if (_disposed) return;
    final lib = _controller.library;
    if (lib != null) {
      await lib.ready();
      if (_disposed) return;
      final revision = _filterRevision;
      final extra = await _filterStore?.read();
      if (_disposed || lib != _controller.library) return;
      if (revision == _filterRevision && extra != null) {
        _practicalFilter = WorkspaceLibraryFilter.values
            .where((f) => f.name == extra['filter']).firstOrNull ??
            WorkspaceLibraryFilter.all;
      }
      await lib.loadWorkspacePreferences();
      if (_disposed || lib != _controller.library) return;
      _applyWorkspacePreferences(lib.workspacePreferences);
    }
    if (_disposed) return;
    await _upgradeAndRefresh();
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
      _syncMatchGeneration();
      await refresh();
    }
  }

  void _onWorkspacePreferencesChanged() {
    if (_disposed) return;
    final lib = _controller.library;
    if (lib == null) return;
    _applyWorkspacePreferences(lib.workspacePreferences);
  }

  void _applyWorkspacePreferences(ProfileWorkspacePreferences prefs) {
    final filter = WorkspaceSourceFilter.values
        .where((value) => value.name == prefs.libraryFilter)
        .firstOrNull;
    final sort = WorkspaceLibrarySort.values
        .where((value) => value.name == prefs.librarySort)
        .firstOrNull;
    final viewMode = WorkspaceLibraryViewMode.values
        .where((value) => value.name == prefs.libraryViewMode)
        .firstOrNull;
    if (filter == null && sort == null && viewMode == null) return;
    final nextFilter = _editedPreferences.contains('filter') ? _libraryFilter : filter ?? _libraryFilter;
    final nextSort = _editedPreferences.contains('sort') ? _librarySort : sort ?? _librarySort;
    final nextViewMode = _editedPreferences.contains('view') ? _libraryViewMode : viewMode ?? _libraryViewMode;
    if (_libraryFilter == nextFilter && _librarySort == nextSort &&
        _libraryViewMode == nextViewMode) {
      return;
    }
    _libraryFilter = nextFilter;
    _librarySort = nextSort;
    _libraryViewMode = nextViewMode;
    notifyListeners();
  }

  // Coalesce edits while the initial read is pending. VersionedFileStore
  // serializes the writes once the untouched fields have been restored.
  void _persistWorkspacePreferences([String field = 'filter']) {
    final lib = _controller.library;
    if (lib == null) return;
    _editedPreferences.add(field);
    _pendingPreferences ??= lib.loadWorkspacePreferences().then((_) async {
      if (lib != _controller.library) return;
      if (!_disposed) _applyWorkspacePreferences(lib.workspacePreferences);
      final old = lib.workspacePreferences;
      final next = ProfileWorkspacePreferences(
        libraryFilter: _editedPreferences.contains('filter') ? _libraryFilter.name : old.libraryFilter,
        librarySort: _editedPreferences.contains('sort') ? _librarySort.name : old.librarySort,
        libraryViewMode: _editedPreferences.contains('view') ? _libraryViewMode.name : old.libraryViewMode,
      );
      _editedPreferences.clear();
      _pendingPreferences = null;
      if (old != next) {
        _savingPreferences = lib.saveWorkspacePreferences(next).catchError((Object _) {
          if (!_disposed) _controller.pushToast('未能保存番剧库偏好');
        });
        await _savingPreferences;
      }
    });
  }

  VersionedFileStore? get _filterStore {
    final dir = _controller.library?.dataDir;
    return dir == null ? null : VersionedFileStore(
      directory: Directory(dir.rootPath),
      fileName: 'vela_library_filter.json', schemaVersion: 1,
    );
  }

  void setPracticalFilter(WorkspaceLibraryFilter filter) {
    _filterRevision++;
    _practicalFilter = filter;
    _savingFilter = _filterStore?.write({'filter': filter.name}).catchError((Object _) {
      if (!_disposed) _controller.pushToast('未能保存筛选条件');
    });
    notifyListeners();
  }

  void rebind({
    required VelaPlayerController controller,
    required AppearanceStore appearanceStore,
  }) {
    if (_disposed) return;
    if (!identical(_controller, controller)) {
      _controller.workspaceLibrary.catalogRevisionListenable.removeListener(
        _onCatalogRevisionChanged,
      );
      _controller.enhancementStatus.removeListener(_onEnhancementChanged);
      _controller.multiSourcePlayback.activeSessionNotifier.removeListener(
        _onPlaybackSessionChanged,
      );
      _controller.library?.workspacePreferencesListenable.removeListener(
        _onWorkspacePreferencesChanged,
      );
      VelaTestBridge.detachWorkspaceProbe(_controller, _bridgeState);
      _refreshRevision++;
      _editedPreferences.clear();
      _pendingPreferences = null;
      _practicalFilter = WorkspaceLibraryFilter.all;
      _controller = controller;
      _controller.workspaceLibrary.catalogRevisionListenable.addListener(
        _onCatalogRevisionChanged,
      );
      _controller.enhancementStatus.addListener(_onEnhancementChanged);
      _controller.multiSourcePlayback.activeSessionNotifier.addListener(
        _onPlaybackSessionChanged,
      );
      _controller.library?.workspacePreferencesListenable.addListener(
        _onWorkspacePreferencesChanged,
      );
      _catalog = null;
      _upgradeAfterPlayback = false;
      _dismissedWarning = null;
      _seriesById.clear();
      _matchGeneration = controller.workspaceLibrary.matchGeneration;
      _invalidateMedia();
      scheduleInitialSync();
    }
    _appearanceStore = appearanceStore;
    VelaTestBridge.attachWorkspaceProbe(
      _controller,
      workspaceState: _bridgeState,
      appearanceStore: _appearanceStore,
    );
    _publishBridgeState();
  }

  void _onCatalogRevisionChanged() {
    if (_resetting) return;
    _syncMatchGeneration();
    unawaited(refresh());
  }

  void _onEnhancementChanged() {
    if (_disposed) return;
    unawaited(refresh());
  }

  void _onPlaybackSessionChanged() {
    if (_disposed) return;
    if (_upgradeAfterPlayback && _controller.multiSourcePlayback.activeLogicalEpisode == null) {
      unawaited(_upgradeAndRefresh());
    }
    if (!_drawerOpen || _drawerSeriesId == null) return;
    unawaited(_reloadDrawerModel(_drawerSeriesId!));
  }

  void selectTab(WorkspaceTab tab) {
    _userSelectedTab = true;
    if (_activeTab == tab) return;
    _activeTab = tab;
    _scheduleLandingItems();
    _publishBridgeState();
    notifyListeners();
  }

  void setLibraryFilter(WorkspaceSourceFilter filter) {
    if (_libraryFilter == filter) return;
    _libraryFilter = filter;
    notifyListeners();
    _persistWorkspacePreferences();
  }

  void setLibrarySort(WorkspaceLibrarySort sort) {
    if (_librarySort == sort) return;
    _librarySort = sort;
    notifyListeners();
    _persistWorkspacePreferences('sort');
  }

  void setLibraryViewMode(WorkspaceLibraryViewMode mode) {
    if (_libraryViewMode == mode) return;
    _libraryViewMode = mode;
    notifyListeners();
    _persistWorkspacePreferences('view');
  }

  void selectEndpoint(String endpointId) {
    if (_selectedEndpointId == endpointId) return;
    _selectedEndpointId = endpointId;
    _scheduleLandingItems();
    notifyListeners();
  }

  void selectHeroIndex(int index) {
    if (_selectedHeroIndex == index) return;
    _selectedHeroIndex = index;
    notifyListeners();
  }

  void closeDrawer() {
    if (!_drawerOpen) return;
    _drawerOpen = false;
    _publishBridgeState();
    notifyListeners();
  }

  Future<void> openSeriesDrawer(String seriesCanonicalId) async {
    if (_disposed) return;
    _drawerSeriesId = seriesCanonicalId;
    _drawerOpen = true;
    _drawerSelectedSourceKey = null;
    _publishBridgeState();
    notifyListeners();
    await _reloadDrawerModel(seriesCanonicalId);
  }

  Future<void> openSeriesFromCommandPalette(String canonicalId) async {
    if (_disposed) return;
    if (_controller.mediaVisible) {
      await (onRequestCloseMediaForPalette?.call() ??
          _controller.closeCurrentMedia());
    }
    if (_disposed) return;
    if (_activeTab == WorkspaceTab.sources) {
      selectTab(WorkspaceTab.library);
    }
    await openSeriesDrawer(canonicalId);
  }

  Future<void> openSourceFromCommandPalette(String endpointId) async {
    if (_disposed) return;
    if (_controller.mediaVisible) {
      await (onRequestCloseMediaForPalette?.call() ??
          _controller.closeCurrentMedia());
    }
    if (_disposed) return;
    closeDrawer();
    _selectedEndpointId = endpointId;
    selectTab(WorkspaceTab.sources);
  }

  Future<void> playSeries(
    String seriesCanonicalId, {
    bool? isMovie,
  }) async {
    if (_disposed) return;
    final result = await _controller.openSeriesAction(
      seriesCanonicalId,
      isMovie: isMovie,
    );
    if (_disposed) return;
    switch (result.outcome) {
      case MultiSourcePlaybackOutcome.playing:
        closeDrawer();
      case MultiSourcePlaybackOutcome.openDrawer:
        await openSeriesDrawer(seriesCanonicalId);
      case MultiSourcePlaybackOutcome.unavailable:
      case MultiSourcePlaybackOutcome.failed:
        await refresh();
      case MultiSourcePlaybackOutcome.cancelled:
        break;
    }
  }

  Future<void> retryUnavailableSeries(WorkspaceSeriesCardModel item) async {
    if (_disposed) return;
    _controller.multiSourcePlayback.clearFailedSources();
    await refresh();
    if (_disposed) return;
    await playSeries(item.canonicalId, isMovie: item.isMovie);
  }

  Future<void> playDrawerPrimary(WorkspaceDrawerModel model) async {
    if (_disposed) return;
    final preferred = _resolvePreferredSourceRef(
      model.seriesCanonicalId,
      model.selectedSourceKey,
    );
    if (model.primaryAction.kind == SeriesPlaybackActionKind.play &&
        model.primaryAction.episode != null) {
      final ep = model.primaryAction.episode!;
      final res = await _controller.openLogicalEpisode(
        LogicalEpisodeKey(model.seriesCanonicalId, ep.episodeKey),
        startPositionMs: model.primaryAction.startPositionMs,
        preferredSource: preferred,
      );
      if (res.succeeded) closeDrawer();
      return;
    }
    if (model.episodes.isNotEmpty) {
      final first = model.episodes.first;
      final res = await _controller.openLogicalEpisode(
        LogicalEpisodeKey(model.seriesCanonicalId, first.episodeKey),
        startPositionMs: 0,
        preferredSource: preferred,
      );
      if (res.succeeded) closeDrawer();
    }
  }

  Future<void> playDrawerEpisode(
    WorkspaceDrawerEpisodeModel episode, {
    int? startPositionMs,
  }) async {
    final seriesId = _drawerSeriesId;
    if (_disposed || seriesId == null) return;
    SourceItemRef? preferred;
    final selectedKey = _drawerSelectedSourceKey;
    if (selectedKey != null) {
      final sources = _sourcesBySeriesId[seriesId] ?? const <SourceItemRef>[];
      for (final s in sources) {
        if (s.episodeKey == episode.episodeKey &&
            (s.key == selectedKey || s.endpointId == selectedKey.endpointId)) {
          preferred = s;
          break;
        }
      }
    }
    final res = await _controller.openLogicalEpisode(
      LogicalEpisodeKey(seriesId, episode.episodeKey),
      startPositionMs: startPositionMs,
      preferredSource: preferred,
    );
    if (res.succeeded) closeDrawer();
  }

  Future<void> playDrawerFromFirst(WorkspaceDrawerModel model) async {
    if (_disposed || model.episodes.isEmpty) return;
    await playDrawerEpisode(model.episodes.first, startPositionMs: 0);
  }

  Future<void> selectDrawerSource(SourceItemKey sourceKey) async {
    final seriesId = _drawerSeriesId;
    if (_disposed || seriesId == null) return;
    _drawerSelectedSourceKey = sourceKey;
    await _reloadDrawerModel(seriesId);
    final activeEp = _controller.multiSourcePlayback.activeLogicalEpisode;
    if (activeEp != null && activeEp.resolvedSeriesId == seriesId) {
      final ref = _resolvePreferredSourceRef(seriesId, sourceKey);
      if (ref != null) {
        await _controller.switchEpisodeSource(ref);
      }
    }
  }

  Future<void> saveSeriesPreference(SeriesPreference nextPref) async {
    final seriesId = _drawerSeriesId;
    if (_disposed || seriesId == null) return;
    await _controller.saveSeriesPreference(seriesId, nextPref);
    if (!_disposed && _drawerSeriesId == seriesId) {
      await refresh();
    }
  }

  Future<void> revertDrawerMerge(WorkspaceDrawerModel model) async {
    if (_disposed) return;
    final repo = await _controller.workspaceLibrary.ensureRepository();
    if (repo == null || _disposed) return;
    final targetOverrideId = await repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      for (final o in overrides.reversed) {
        if (o.revertedAt == null &&
            o.kind == IdentityOverrideKind.merge &&
            (o.toSeriesId == model.seriesCanonicalId ||
                o.fromSeriesId == model.seriesCanonicalId)) {
          return o.overrideId;
        }
      }
      return null;
    });
    if (targetOverrideId == null || _disposed) return;
    await _controller.revertIdentityOverride(targetOverrideId);
    await refresh();
    if (!_disposed && _drawerOpen && _drawerSeriesId != null) {
      await _reloadDrawerModel(_drawerSeriesId!);
    }
  }

  Future<void> openMergeSeriesDialog(
    BuildContext context,
    WorkspaceDrawerModel model,
  ) async {
    if (_disposed) return;
    final candidates = _libraryItems
        .where((item) => item.canonicalId != model.seriesCanonicalId)
        .toList(growable: false);
    if (candidates.isEmpty) {
      _controller.pushToast(
        '暂无可合并的目标番剧',
        kind: VelaToastKind.info,
      );
      return;
    }
    final targetId = await showControlCenterDialog<String>(
      context: context,
      builder: (dialogContext) {
        final tokens = VelaAppearanceScope.of(dialogContext);
        return AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            side: BorderSide(color: tokens.hairlineBorderColor),
          ),
          title: Text(
            '合并「${model.title}」到…',
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.display,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: SizedBox(
            width: 400,
            height: 280,
            child: ListView.separated(
              itemCount: candidates.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (ctx, idx) {
                final item = candidates[idx];
                return ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    side: BorderSide(color: tokens.hairlineBorderColor),
                  ),
                  tileColor: tokens.insetSurfaceColor,
                  title: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white),
                  ),
                  subtitle: Text(
                    item.librarySubtitle,
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                  onTap: () => Navigator.of(dialogContext).pop(item.canonicalId),
                );
              },
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );
    if (!context.mounted || targetId == null || _disposed) return;
    await _controller.mergeSeries(
      fromId: model.seriesCanonicalId,
      toId: targetId,
    );
    _drawerSeriesId = targetId;
    await refresh();
    if (!_disposed && _drawerOpen) {
      await _reloadDrawerModel(targetId);
    }
  }

  Future<void> openRebindBangumiDialog(
    BuildContext context,
    WorkspaceDrawerModel model,
  ) async {
    if (_disposed) return;
    final candidate = await showControlCenterDialog<BangumiSubjectCandidate>(
      context: context,
      builder: (dialogContext) => _WorkspaceBangumiSearchDialog(
        controller: _controller,
        initialKeyword: model.title,
      ),
    );
    if (!context.mounted || candidate == null || _disposed) return;
    await applyManualBangumiCandidate(
      model.seriesCanonicalId,
      candidate,
      currentTitleForDanmakuInvalidation: model.title,
    );
  }

  /// Applies a user-selected Bangumi candidate to [seriesCanonicalId], clears
  /// negative lookup dedup & old poster cache, immediately fetches/caches the
  /// new poster, and refreshes cards & drawer without altering watch progress.
  @visibleForTesting
  Future<void> applyManualBangumiCandidate(
    String seriesCanonicalId,
    BangumiSubjectCandidate candidate, {
    String? currentTitleForDanmakuInvalidation,
  }) async {
    if (_disposed) return;
    final repo = await _controller.workspaceLibrary.ensureRepository();
    if (repo == null || _disposed) return;
    final cn = candidate.nameCn.trim();
    final orig = candidate.name.trim();
    final displayTitle = cn.isNotEmpty ? cn : orig;
    if (displayTitle.isEmpty) return;

    // A single folder (especially the scan root) may hold unrelated shows.
    // A manual correction belongs to the chosen card only.
    final scopeKey = 'series:$seriesCanonicalId';
    final coverUrl = MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl);
    final binding = ManualBangumiSeriesBinding(
      seriesScopeKey: scopeKey,
      bangumiSubjectId: candidate.id,
      bangumiChineseTitle: cn,
      bangumiOriginalTitle: orig,
      bangumiCoverUrl: coverUrl,
      updatedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
    );

    final now = DateTime.now().toUtc();
    await repo.catalogTransaction((tx) async {
      await tx.setManualBangumiBinding(scopeKey, binding);
      final all = await tx.series();
      final current = all
          .where((s) => s.canonicalId == seriesCanonicalId)
          .firstOrNull;
      if (current != null) {
        final nextExternal = Map<String, String>.of(current.externalIds)
          ..remove('_vela_auto_bangumi_v1')
          ..removeWhere((key, _) => key.startsWith('alias_auto_'))
          ..['bangumi'] = '${candidate.id}';
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: current.canonicalId,
            displayTitle: displayTitle,
            originalTitle: orig.isEmpty ? null : orig,
            coverUri: coverUrl,
            externalIds: nextExternal,
            createdAt: current.createdAt,
            updatedAt: now,
          ),
        );
      }
    });
    _forgetMedia(seriesCanonicalId);
    _controller.displayInfoCoordinator.onManualBangumiBindingChanged();

    await _controller.danmakuSessionCoordinator.invalidateAutoBindingsForSeries(
      seriesKeys: <String>[
        seriesCanonicalId,
        ?currentTitleForDanmakuInvalidation,
        displayTitle,
      ],
    );
    if (_disposed) return;
    _controller.pushToast(
      '已修正番剧匹配',
      subtitle: displayTitle,
      kind: VelaToastKind.success,
    );
    await refresh();
    if (!_disposed && _drawerOpen && _drawerSeriesId == seriesCanonicalId) {
      await _reloadDrawerModel(seriesCanonicalId);
    }
  }

  Future<void> refreshDrawerDanmaku(WorkspaceDrawerModel model) async {
    if (_disposed) return;
    await _controller.danmakuSessionCoordinator.invalidateAutoBindingsForSeries(
      seriesKeys: <String>[model.seriesCanonicalId, model.title],
    );
    _controller.pushToast(
      '已重置自动弹幕匹配',
      subtitle: '下次播放时将重新聚合弹幕',
      kind: VelaToastKind.info,
    );
  }

  Future<String?> pickLocalDirectory() async {
    if (localDirectoryPicker != null) return localDirectoryPicker!();
    return getDirectoryPath();
  }

  Future<void> openImportDialog(BuildContext context) async {
    if (_disposed) return;
    final choice = await showControlCenterDialog<String>(
      context: context,
      builder: (dialogContext) {
        final tokens = VelaAppearanceScope.of(dialogContext);
        return AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            side: BorderSide(color: tokens.hairlineBorderColor),
          ),
          title: const Text(
            '导入媒体',
            style: TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.display,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: const Text(
            '选择直接打开本地视频文件，或前往片源管理添加本地目录与网络媒体库。',
            style: TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.body,
              height: 1.45,
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: tokens.hairlineBorderColor),
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('sources'),
              icon: const Icon(Icons.folder_copy_outlined, size: 16),
              label: const Text('管理片源'),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: tokens.accentColor,
                foregroundColor: tokens.onAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('file'),
              icon: const Icon(Icons.video_file_outlined, size: 16),
              label: const Text('打开本地视频'),
            ),
          ],
        );
      },
    );
    if (!context.mounted || choice == null || _disposed) return;
    if (choice == 'file') {
      await _controller.pickAndOpenLocalVideo();
    } else if (choice == 'sources') {
      selectTab(WorkspaceTab.sources);
    }
  }

  Future<void> saveEndpointDraft(WorkspaceSourceDraft draft) async {
    if (_disposed) return;
    final endpointId =
        draft.endpointId ??
        '${draft.protocol.name}-${DateTime.now().microsecondsSinceEpoch}';
    final isLocal = draft.protocol == MediaSourceProtocol.localDirectory;
    final baseUri = isLocal
        ? Uri.directory(draft.location)
        : Uri.parse(draft.location);
    final existing = _endpointsById[endpointId];
    final hasCredInput =
        (draft.username?.trim().isNotEmpty ?? false) ||
        (draft.secret?.isNotEmpty ?? false);
    final credentialRef = isLocal
        ? null
        : (existing?.credentialRef ?? (hasCredInput ? 'cred-$endpointId' : null));

    final endpoint = MediaSourceEndpoint(
      endpointId: endpointId,
      kind: isLocal ? MediaSourceKind.localFile : MediaSourceKind.privateCloud,
      protocol: draft.protocol,
      displayName: draft.displayName.trim(),
      baseUri: baseUri,
      credentialRef: credentialRef,
      enabled: draft.enabled,
      lastScannedAt: existing?.lastScannedAt,
    );

    RemoteCredentialPayload? credential;
    if (!isLocal && hasCredInput) {
      final user = draft.username?.trim();
      final secret = draft.secret;
      if ((draft.protocol == MediaSourceProtocol.emby ||
              draft.protocol == MediaSourceProtocol.jellyfin) &&
          (user == null || user.isEmpty) &&
          secret != null &&
          secret.isNotEmpty) {
        credential = RemoteCredentialPayload(accessToken: secret);
      } else {
        credential = RemoteCredentialPayload(
          username: user,
          password: secret,
        );
      }
    }

    await _controller.workspaceLibrary.saveEndpoint(
      endpoint,
      credential: credential,
    );
    _selectedEndpointId = endpoint.endpointId;
    await refresh();
  }

  Future<void> removeEndpoint(String endpointId) async {
    if (_disposed) return;
    await _controller.workspaceLibrary.removeEndpoint(endpointId);
    _connectionReportsByEndpoint.remove(endpointId);
    _scanProgressByEndpoint.remove(endpointId);
    _scanningEndpointIds.remove(endpointId);
    if (_selectedEndpointId == endpointId) {
      _selectedEndpointId = null;
    }
    await refresh();
  }

  Future<void> toggleEndpointEnabled(String endpointId, bool enabled) async {
    if (_disposed) return;
    await _controller.workspaceLibrary.setEndpointEnabled(endpointId, enabled);
    await refresh();
  }

  Future<void> testEndpointConnection(String endpointId) async {
    if (_disposed) return;
    final endpoint = _endpointsById[endpointId];
    if (endpoint == null) return;
    final report = await _controller.workspaceLibrary.testEndpointConnection(
      endpoint,
    );
    if (_disposed) return;
    _connectionReportsByEndpoint[endpointId] = report;
    await refresh();
  }

  Future<void> scanEndpoint(String endpointId) async {
    if (_disposed || _scanningEndpointIds.contains(endpointId)) return;
    _scanningEndpointIds.add(endpointId);
    _scanProgressByEndpoint[endpointId] = const WorkspaceSourceScanProgress(
      statusLabel: '正在扫描片源…',
    );
    _publishBridgeState();
    _rebuildEndpointModelsFromCache();
    notifyListeners();
    try {
      final summary = await _controller.workspaceLibrary.scanEndpoint(
        endpointId,
      );
      if (!_disposed && !summary.succeeded && summary.message != null) {
        _controller.pushToast(
          summary.cancelled ? '已取消扫描' : '扫描失败',
          subtitle: summary.message,
          kind: summary.cancelled ? VelaToastKind.info : VelaToastKind.warning,
        );
      }
    } finally {
      _scanningEndpointIds.remove(endpointId);
      _scanProgressByEndpoint.remove(endpointId);
      if (!_disposed) {
        _syncMatchGeneration();
        _publishBridgeState();
        await refresh();
      }
    }
  }

  Future<void> cancelEndpointScan(String endpointId) async {
    if (_disposed) return;
    await _controller.workspaceLibrary.cancelEndpointScan(endpointId);
  }

  Future<void> scanAllEndpoints() async {
    if (_disposed) return;
    final enabledIds = _endpointsById.values
        .where((ep) => ep.enabled)
        .map((ep) => ep.endpointId)
        .toList(growable: false);
    for (final id in enabledIds) {
      if (_disposed) break;
      await scanEndpoint(id);
    }
  }

  void viewLibraryForEndpoint(String endpointId) {
    final ep = _endpointsById[endpointId];
    if (ep != null) {
      final proto = _effectiveProtocol(ep);
      _libraryFilter = switch (proto) {
        MediaSourceProtocol.localDirectory => WorkspaceSourceFilter.local,
        MediaSourceProtocol.webdav => WorkspaceSourceFilter.webdav,
        MediaSourceProtocol.emby => WorkspaceSourceFilter.emby,
        MediaSourceProtocol.jellyfin => WorkspaceSourceFilter.jellyfin,
      };
    }
    selectTab(WorkspaceTab.library);
    _persistWorkspacePreferences();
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
  _CatalogProjectData? _catalog;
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
    if (repo == null || _disposed || rev != _refreshRevision) return;
    var snapshots = 0;
    Future<_CatalogProjectData> project(LibraryCatalogSnapshot view) async {
      snapshots++;
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final sources = await view.sourceItems();
      final rows = <String, List<LibraryEpisodeRecord>>{};
      final series = await view.series();
      // Legacy, non-SQLite catalog adapters only expose single-series reads.
      final episodes = view is LibraryM4Snapshot
          ? await view.allEpisodes()
          : (await Future.wait(series.map((row) => view.episodes(row.canonicalId)))).expand((v) => v);
      for (final ep in episodes) {
        final root = engine.resolveSeries(ep.seriesCanonicalId);
        (rows[root] ??= []).add(ep);
      }
      final prefs = view is LibraryM3Snapshot ? await view.allPreferences() : {
        for (final row in series)
          row.canonicalId: ?await view.preference(row.canonicalId),
      };
      final inherited = <String, List<SeriesPreference>>{};
      final seen = <String>{};
      for (final o in overrides.toList()..sort((a, b) => b.sequence.compareTo(a.sequence))) {
        if (o.revertedAt != null || o.kind != IdentityOverrideKind.merge ||
            !seen.add(o.fromSeriesId)) {
          continue;
        }
        final source = prefs[o.fromSeriesId];
        if (source != null) {
          (inherited[engine.resolveSeries(o.fromSeriesId)] ??= []).add(source);
        }
      }
      return (
        endpoints: await view.endpoints(),
        overrides: overrides,
        allSeries: series,
        allSourceItems: sources,
        facts: await view.factsForKeys(sources.map((s) => s.key)),
        manualBindings: await view.manualBangumiBindings(),
        seriesBindings: await view.seriesBindings(),
        episodeBindings: await view.episodeBindings(),
        episodesByResolvedSeries: rows.map((root, raw) => MapEntry(
          root, WorkspaceLibraryCoordinator.projectMergedEpisodes(root, raw),
        )),
        preferencesByResolvedSeries: {
          ...prefs,
          for (final entry in inherited.entries)
            entry.key: resolveMergedSeriesPreference(
              target: prefs[entry.key], sources: entry.value,
            ),
        },
        shared: view is LibraryM4Snapshot
            ? await view.findSharedAutoBangumiIds(minSeriesCount: 3) : const <String, List<String>>{},
      );
    }
    final data = repo is LibraryM4Repository
        ? await repo.readM4Snapshot(project)
        : await repo.readCatalogSnapshot(project);
    if (_disposed || rev != _refreshRevision) return;
    _catalog = data;
    _lastRefreshSnapshotCount = snapshots;
    _applyCatalogData(data);
    _lastRefreshElapsed = timer.elapsed;
  }

  void _applyCatalogData(_CatalogProjectData data) {
    final engine = IdentityResolutionEngine(data.overrides);
    _endpointsById
      ..clear()
      ..addEntries(data.endpoints.map((ep) => MapEntry(ep.endpointId, ep)));
    final disabledEndpoints = <String>{
      for (final ep in data.endpoints)
        if (!ep.enabled) ep.endpointId,
    };

    final aliases = <String, Set<String>>{};
    final rootRecords = <String, LibrarySeriesRecord>{};
    for (final s in data.allSeries) {
      final rootId = engine.resolveSeries(s.canonicalId);
      (aliases[rootId] ??= {}).addAll([
        s.displayTitle, ?s.originalTitle,
        for (final entry in s.externalIds.entries)
          if (entry.key.toLowerCase().startsWith('alias')) entry.value,
      ]);
      if (s.canonicalId == rootId || !rootRecords.containsKey(rootId)) {
        rootRecords[rootId] = s;
      }
    }
    for (final old in _seriesById.entries) {
      final next = rootRecords[old.key];
      if (next == null || next.coverUri != old.value.coverUri ||
          next.externalIds['bangumi'] != old.value.externalIds['bangumi'] ||
          next.displayTitle != old.value.displayTitle) {
        _forgetMedia(old.key);
      }
    }
    _seriesById
      ..clear()
      ..addAll(rootRecords);

    final sourcesByRoot = <String, List<SourceItemRef>>{};
    for (final item in data.allSourceItems) {
      final resolvedId = engine.resolve(item);
      if (resolvedId == null) continue;
      sourcesByRoot
          .putIfAbsent(resolvedId, () => <SourceItemRef>[])
          .add(item);
    }
    _sourcesBySeriesId
      ..clear()
      ..addAll(sourcesByRoot);

    final continueList = <({WorkspaceContinueCardModel card, DateTime? watchedAt})>[];
    final seriesList = <WorkspaceSeriesCardModel>[];
    final seriesByEndpoint = <String, List<WorkspaceSeriesCardModel>>{};
    final episodesByEndpoint = <String, int>{};

    final historyBindings = _controller.historyStore.manualBangumiBindings;
    final previous = Map.of(_targets);
    _targets.clear();
    _attempted.clear();
    for (final entry in rootRecords.entries) {
      final rootId = entry.key;
      final series = entry.value;
      final episodes =
          data.episodesByResolvedSeries[rootId] ?? const <LibraryEpisodeRecord>[];
      final sources = sourcesByRoot[rootId] ?? const <SourceItemRef>[];
      final isMovie = SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series.displayTitle,
      );

      final action = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: rootId,
        episodes: episodes,
        sources: sources,
        isMovie: isMovie,
        selection: SourceSelectionPolicy(
          identity: engine,
          facts: data.facts,
          disabledEndpoints: disabledEndpoints,
        ),
      );

      final protocols = <MediaSourceProtocol>{};
      final endpointIds = <String>{};
      for (final s in sources) {
        endpointIds.add(s.endpointId);
        final ep = _endpointsById[s.endpointId];
        if (ep != null) {
          protocols.add(_effectiveProtocol(ep));
        } else if (s.kind == MediaSourceKind.localFile) {
          protocols.add(MediaSourceProtocol.localDirectory);
        }
      }

      DateTime? lastWatchedAt;
      for (final ep in episodes) {
        final t = ep.lastWatchedAt;
        if (t != null && (lastWatchedAt == null || t.isAfter(lastWatchedAt))) {
          lastWatchedAt = t;
        }
      }

      final preferredCandidate = action.candidates.isNotEmpty
          ? action.candidates.first
          : (sources.isNotEmpty ? sources.first : null);
      final preferredFacts = preferredCandidate != null
          ? data.facts[preferredCandidate.key]
          : null;
      final originalRes = _formatResolutionLabel(preferredFacts);
      final pref = data.preferencesByResolvedSeries[rootId];
      final enhLabel = _formatEnhancementLabel(pref);
      final repEpisode = action.episode ?? episodes.firstOrNull;
      final repSource = _pickRepresentativeLocalSource(
        sources: sources,
        representativeEpisode: repEpisode,
        preferredCandidate: preferredCandidate,
      );
      final manualBinding = _findManualBinding(
        data.manualBindings, series: series, sources: sources,
      ) ?? _findManualBinding(
        historyBindings, series: series, sources: sources,
      );
      final old = previous[rootId];
      if (old != null &&
          (old.episode?.episodeKey != repEpisode?.episodeKey ||
           old.path != repSource?.locator ||
           old.manual?.bangumiSubjectId != manualBinding?.bangumiSubjectId)) {
        _forgetMedia(rootId);
      }
      final posterFile = _resolvedPosters[rootId];
      final thumbnailFile = _resolvedThumbnails[rootId];
      final gradient = CoverGradientSpec.fromTitle(
        series.displayTitle,
        fallbackKey: rootId,
      );

      final names = aliases[rootId]!
        ..addAll(_matchedAliases[rootId] ?? const [])
        ..addAll([
          for (final ref in sources)
            if (ref.kind == MediaSourceKind.localFile && ref.locator != null)
              MediaTitleSanitizer.stripDirectory(ref.locator!),
        ])
        ..remove(series.displayTitle)
        ..remove(series.originalTitle);
      final featureCount = episodes.where((e) =>
          !e.episodeKey.startsWith('sp_') && !e.episodeKey.startsWith('sp-')).length;
      final card = WorkspaceSeriesCardModel(
        originalTitle: series.originalTitle,
        alternateTitles: names,
        isPureSpecialOnly: episodes.isNotEmpty && featureCount == 0,
        matchStatus: manualBinding != null ? WorkspaceMatchStatus.manual :
            (series.externalIds['bangumi']?.isNotEmpty == true
                ? WorkspaceMatchStatus.matched : WorkspaceMatchStatus.unmatched),
        hasCover: (manualBinding?.bangumiCoverUrl ?? series.coverUri)?.trim().isNotEmpty == true,
        canonicalId: rootId,
        title: series.displayTitle,
        episodeCount: featureCount == 0 ? episodes.length : featureCount,
        isMovie: isMovie,
        action: action,
        protocols: protocols,
        posterFile: posterFile,
        fallbackThumbnailFile: thumbnailFile,
        gradientPlaceholder: gradient,
        originalResolutionLabel: originalRes,
        enhancementStatusLabel: enhLabel,
        lastWatchedAt: lastWatchedAt,
        addedAt: series.createdAt,
      );
      seriesList.add(card);
      for (final epId in endpointIds) {
        seriesByEndpoint
            .putIfAbsent(epId, () => <WorkspaceSeriesCardModel>[])
            .add(card);
      }

      if (action.showInContinueWatching) {
        final ep = preferredCandidate != null
            ? _endpointsById[preferredCandidate.endpointId]
            : null;
        continueList.add((
          card: WorkspaceContinueCardModel(
            seriesCanonicalId: rootId,
            title: series.displayTitle,
            action: action,
            thumbnailFile: thumbnailFile,
            posterFile: posterFile,
            gradientPlaceholder: gradient,
            originalResolutionLabel: originalRes,
            enhancementStatusLabel: enhLabel,
            sourceLabel: ep?.displayName,
          ),
          watchedAt: lastWatchedAt ?? series.updatedAt,
        ));
      }

      _targets[rootId] = (
        manual: manualBinding, episode: repEpisode, path: repSource?.locator,
      );
    }

    for (final item in data.allSourceItems) {
      episodesByEndpoint[item.endpointId] =
          (episodesByEndpoint[item.endpointId] ?? 0) + 1;
    }

    continueList.sort(
      (a, b) => (b.watchedAt ?? DateTime.fromMillisecondsSinceEpoch(0))
          .compareTo(a.watchedAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
    );
    seriesList.sort(WorkspaceSeriesCardModel.compareActivity);

    _continueItems = List<WorkspaceContinueCardModel>.unmodifiable(
      continueList.map((e) => e.card),
    );
    _libraryItems = List.unmodifiable({
      for (final item in seriesList) item.canonicalId: item,
    }.values);
    _heroItems = _buildHeroItems(_continueItems, _libraryItems);

    _buildEndpointModels(
      endpoints: data.endpoints,
      seriesByEndpoint: seriesByEndpoint,
      episodesByEndpoint: episodesByEndpoint,
    );

    _seriesCount = seriesList.length;
    _endpointCount = data.endpoints.length;
    _remoteEndpointCount = data.endpoints
        .where((ep) => _effectiveProtocol(ep).isNetwork)
        .length;
    if (_remoteEndpointCount == 0 && _libraryFilter.isNetwork) {
      _libraryFilter = WorkspaceSourceFilter.all;
      _persistWorkspacePreferences();
    }
    if (_selectedEndpointId == null ||
        !_endpointsById.containsKey(_selectedEndpointId)) {
      _selectedEndpointId = data.endpoints.firstOrNull?.endpointId;
    }

    _updatePaletteSeries();
    _paletteSources = List<WorkspaceCommandPaletteSource>.unmodifiable([
      for (final ep in _endpointModels)
        WorkspaceCommandPaletteSource(
          endpointId: ep.endpoint.endpointId,
          displayName: ep.endpoint.displayName,
          subtitle: '${ep.effectiveProtocol.displayLabel} · ${ep.seriesCount} 部',
          badge: ep.availability.displayLabel,
        ),
    ]);
    _scheduleLandingItems();
    if (_rematchLocal && _effectiveAllowRemoteCoverFetch && _controller.canInspectRecentBangumi) {
      _rematchLocal = false;
      // Visible cards always take priority. Backfill only metadata for the
      // rest so a reset never starts frame extraction for the whole library.
      _backgroundMatches = [
        for (final card in _libraryItems)
          if (card.protocols.contains(MediaSourceProtocol.localDirectory) &&
              !card.isPureSpecialOnly && card.matchStatus == WorkspaceMatchStatus.unmatched)
            card.canonicalId,
      ].iterator;
      _drainMediaJobs();
    }
    _publishBridgeState();
    notifyListeners();
    if (_drawerOpen && _drawerSeriesId != null) {
      unawaited(_reloadDrawerModel(_drawerSeriesId!));
    }
  }

  void _updatePaletteSeries() {
    _paletteSeries = List<WorkspaceCommandPaletteSeries>.unmodifiable([
      for (final s in _libraryItems)
        WorkspaceCommandPaletteSeries(
          canonicalId: s.canonicalId,
          title: s.title,
          subtitle: s.librarySubtitle,
          keywords: s.searchTitles,
          badge: s.protocols.isEmpty ? null : s.protocols.map((p) => p.shortLabel).join(' / '),
        ),
    ]);
  }

  List<WorkspaceHeroItem> _buildHeroItems(
    List<WorkspaceContinueCardModel> continueCards,
    List<WorkspaceSeriesCardModel> libraryCards,
  ) {
    final seen = <String>{};
    final items = <WorkspaceHeroItem>[];
    final previews = <String>{};
    int rank(String id) => _landscapes.containsKey(id) ? 3 :
        _heroPosters.containsKey(id) ? 2 : _heroFrames.containsKey(id) ? 1 : 0;
    final byId = {for (final s in libraryCards) s.canonicalId: s};

    void addFromSeries(WorkspaceSeriesCardModel s) {
      if (!seen.add(s.canonicalId) || items.length >= 4) return;
      final buttonLabel = switch (s.action.state) {
        SeriesPlaybackState.watching => '继续播放',
        SeriesPlaybackState.upNext => '播放下一集',
        SeriesPlaybackState.completed => '查看详情',
        _ => '立即播放',
      };
      items.add(
        WorkspaceHeroItem(
          seriesCanonicalId: s.canonicalId,
          title: s.title,
          statusText: s.action.label ?? s.librarySubtitle,
          primaryButtonLabel: buttonLabel,
          action: s.action,
          officialLandscapeBackdropFile: _landscapes[s.canonicalId],
          highResPosterFile: _heroPosters[s.canonicalId],
          qualifiedVideoFrameFile: _heroFrames[s.canonicalId],
          switcherThumbFile: [
            _landscapes[s.canonicalId], _heroPosters[s.canonicalId],
            _heroFrames[s.canonicalId], s.posterFile, s.fallbackThumbnailFile,
          ].whereType<File>().where((f) => previews.add(f.path)).firstOrNull,
          gradientPlaceholder: s.gradientPlaceholder,
        ),
      );
    }

    final first = byId[continueCards.firstOrNull?.seriesCanonicalId];
    if (first != null) addFromSeries(first);
    final epoch = DateTime.fromMillisecondsSinceEpoch(0);
    final ranked = byId.values.toList()..sort((a, b) {
      final cmp = rank(b.canonicalId).compareTo(rank(a.canonicalId));
      if (cmp != 0) return cmp;
      final time = (b.lastWatchedAt ?? b.addedAt ?? epoch)
          .compareTo(a.lastWatchedAt ?? a.addedAt ?? epoch);
      return time != 0 ? time : a.canonicalId.compareTo(b.canonicalId);
    });
    for (final s in ranked) {
      if (items.length == 4) break;
      addFromSeries(s);
    }
    return List<WorkspaceHeroItem>.unmodifiable(items);
  }

  void _buildEndpointModels({
    required List<MediaSourceEndpoint> endpoints,
    required Map<String, List<WorkspaceSeriesCardModel>> seriesByEndpoint,
    required Map<String, int> episodesByEndpoint,
  }) {
    _endpointModels = List<WorkspaceSourceEndpointModel>.unmodifiable([
      for (final ep in endpoints)
        WorkspaceSourceEndpointModel(
          endpoint: ep,
          availability: _deriveEndpointAvailability(ep),
          seriesCount: seriesByEndpoint[ep.endpointId]?.length ?? 0,
          episodeCount: episodesByEndpoint[ep.endpointId] ?? 0,
          connectionReport: _connectionReportsByEndpoint[ep.endpointId],
          scanProgress: _scanProgressByEndpoint[ep.endpointId],
          previewSeries:
              seriesByEndpoint[ep.endpointId] ??
              const <WorkspaceSeriesCardModel>[],
          credentialProtected: _effectiveProtocol(ep).isNetwork &&
              ep.credentialRef != null,
        ),
    ]);
  }

  void _rebuildEndpointModelsFromCache() {
    final existingById = {
      for (final m in _endpointModels) m.endpoint.endpointId: m,
    };
    _endpointModels = List<WorkspaceSourceEndpointModel>.unmodifiable([
      for (final ep in _endpointsById.values)
        WorkspaceSourceEndpointModel(
          endpoint: ep,
          availability: _deriveEndpointAvailability(ep),
          seriesCount: existingById[ep.endpointId]?.seriesCount ?? 0,
          episodeCount: existingById[ep.endpointId]?.episodeCount ?? 0,
          connectionReport: _connectionReportsByEndpoint[ep.endpointId],
          scanProgress: _scanProgressByEndpoint[ep.endpointId],
          previewSeries:
              existingById[ep.endpointId]?.previewSeries ??
              const <WorkspaceSeriesCardModel>[],
          credentialProtected: _effectiveProtocol(ep).isNetwork &&
              ep.credentialRef != null,
        ),
    ]);
  }

  SourceItemAvailability _deriveEndpointAvailability(MediaSourceEndpoint ep) {
    if (!ep.enabled) return SourceItemAvailability.disabled;
    final report = _connectionReportsByEndpoint[ep.endpointId];
    if (report != null) {
      return switch (report.status) {
        ConnectionStatus.ok => SourceItemAvailability.available,
        ConnectionStatus.authFailed =>
          SourceItemAvailability.authenticationRequired,
        ConnectionStatus.notFound => SourceItemAvailability.missing,
        ConnectionStatus.unreachable ||
        ConnectionStatus.timeout ||
        ConnectionStatus.protocolError ||
        ConnectionStatus.tlsError => SourceItemAvailability.offline,
        _ => SourceItemAvailability.unknown,
      };
    }
    return ep.lastScannedAt != null
        ? SourceItemAvailability.available
        : SourceItemAvailability.unknown;
  }

  Future<void> _reloadDrawerModel(String seriesCanonicalId) async {
    if (_catalog == null) await refresh();
    final data = _catalog;
    if (data == null || _disposed || !_drawerOpen || _drawerSeriesId != seriesCanonicalId) return;
    markSeriesVisible([seriesCanonicalId]);

    WorkspaceDrawerModel? project() {
      final overrides = data.overrides;
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      final series = _seriesById[resolvedId];
      if (series == null) return null;
      final episodes = [...?data.episodesByResolvedSeries[resolvedId]]
        ..sort((a, b) {
          final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
          return season != 0 ? season :
              (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
        });
      final seriesSources = _sourcesBySeriesId[resolvedId] ?? const <SourceItemRef>[];
      final facts = data.facts;
      final endpoints = data.endpoints;
      final endpointMap = {for (final ep in endpoints) ep.endpointId: ep};
      final disabledEndpoints = {
        for (final ep in endpoints)
          if (!ep.enabled) ep.endpointId,
      };

      final isMovie = SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series.displayTitle,
      );
      final primaryAction = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: resolvedId,
        episodes: episodes,
        sources: seriesSources,
        isMovie: isMovie,
        selection: SourceSelectionPolicy(
          identity: engine,
          facts: facts,
          disabledEndpoints: disabledEndpoints,
        ),
      );
      final pref = data.preferencesByResolvedSeries[resolvedId] ?? const SeriesPreference();
      final manualBindings = data.manualBindings;
      final seriesBindings = data.seriesBindings;
      final episodeBindings = data.episodeBindings;

      final manualBinding = _targets[resolvedId]?.manual ?? _findManualBinding(
        manualBindings,
        series: series,
        sources: seriesSources,
      );
      final bangumiId =
          manualBinding?.bangumiSubjectId.toString() ??
          series.externalIds['bangumi'];
      final matchStatus = manualBinding != null
          ? WorkspaceMatchStatus.manual
          : (bangumiId != null && bangumiId.isNotEmpty
                ? WorkspaceMatchStatus.matched
                : WorkspaceMatchStatus.unmatched);
      final bangumiLabel = switch (matchStatus) {
        WorkspaceMatchStatus.manual =>
          '已人工修正 · #${manualBinding!.bangumiSubjectId}',
        WorkspaceMatchStatus.matched => '已匹配 Bangumi · #$bangumiId',
        WorkspaceMatchStatus.unmatched => '未匹配 Bangumi',
      };

      final danmakuSourcesCount = _countMatchedDanmaku(
        resolvedId: resolvedId,
        episodes: episodes,
        seriesBindings: seriesBindings,
        episodeBindings: episodeBindings,
      );
      final danmakuSummary = danmakuSourcesCount > 0
          ? '已关联 $danmakuSourcesCount 组弹幕匹配缓存'
          : '暂无已缓存弹幕，将在播放时自动聚合匹配';

      final canRevertMerge = overrides.any(
        (o) =>
            o.revertedAt == null &&
            o.kind == IdentityOverrideKind.merge &&
            (o.toSeriesId == resolvedId || o.fromSeriesId == resolvedId),
      );

      final activeEpKey = _controller.multiSourcePlayback.activeLogicalEpisode;
      final availableSources = <WorkspaceDrawerSourceOption>[];
      final seenEndpointIds = <String>{};
      for (final s in seriesSources) {
        if (!seenEndpointIds.add(s.endpointId)) continue;
        final ep = endpointMap[s.endpointId];
        final fact = facts[s.key];
        final proto = ep != null
            ? _effectiveProtocol(ep)
            : MediaSourceProtocol.localDirectory;
        final summary = _formatSourceOptionSummary(fact, proto);
        availableSources.add(
          WorkspaceDrawerSourceOption(
            sourceKey: s.key,
            endpointName: ep?.displayName ?? s.endpointId,
            protocol: proto,
            availability: ep != null && !ep.enabled
                ? SourceItemAvailability.disabled
                : (fact?.availability ?? SourceItemAvailability.available),
            summaryLabel: summary,
            isSelected: _drawerSelectedSourceKey == s.key,
          ),
        );
      }

      final drawerEpisodes = <WorkspaceDrawerEpisodeModel>[
        for (final ep in episodes)
          WorkspaceDrawerEpisodeModel(
            episodeKey: ep.episodeKey,
            episodeNumber: ep.episodeNumber,
            seasonNumber: ep.seasonNumber,
            title: ep.title.trim().isNotEmpty
                ? ep.title
                : (ep.episodeNumber != null ? '第 ${ep.episodeNumber} 集' : '正片'),
            originalFileName: _firstOriginalFileName(
              seriesSources.where((s) => s.episodeKey == ep.episodeKey),
            ),
            durationLabel: ep.durationMs > 0
                ? _formatDurationClock(Duration(milliseconds: ep.durationMs))
                : null,
            progress: ep.durationMs > 0 && ep.lastPositionMs > 0
                ? ep.lastPositionMs / ep.durationMs
                : null,
            completed: ep.completed,
            isCurrent:
                activeEpKey?.resolvedSeriesId == resolvedId &&
                activeEpKey?.episodeKey == ep.episodeKey,
            sources: [
              for (final s in seriesSources.where(
                (src) => src.episodeKey == ep.episodeKey,
              ))
                WorkspaceDrawerSourceOption(
                  sourceKey: s.key,
                  endpointName:
                      endpointMap[s.endpointId]?.displayName ?? s.endpointId,
                  protocol: endpointMap[s.endpointId] != null
                      ? _effectiveProtocol(endpointMap[s.endpointId]!)
                      : MediaSourceProtocol.localDirectory,
                  availability: facts[s.key]?.availability ??
                      SourceItemAvailability.available,
                  summaryLabel: _versionLabel(s, _formatSourceOptionSummary(
                    facts[s.key],
                    endpointMap[s.endpointId] != null
                        ? _effectiveProtocol(endpointMap[s.endpointId]!)
                        : MediaSourceProtocol.localDirectory,
                  )),
                ),
            ],
          ),
      ];

      final primaryButtonLabel = switch (primaryAction.state) {
        SeriesPlaybackState.watching =>
          '继续播放 ${primaryAction.episode?.episodeNumber != null ? '第 ${primaryAction.episode!.episodeNumber} 集' : ''}',
        SeriesPlaybackState.upNext =>
          '播放第 ${primaryAction.episode?.episodeNumber ?? 1} 集',
        SeriesPlaybackState.completed => '重温第 1 集',
        SeriesPlaybackState.movie => '播放电影',
        SeriesPlaybackState.unwatched => primaryAction.episode?.episodeNumber == null
            ? '开始播放' : '从第 ${primaryAction.episode!.episodeNumber} 集播放',
        SeriesPlaybackState.unavailable => '暂不可播',
      };

      final posterFile = _resolvedPosters[resolvedId];
      final thumbnailFile = _resolvedThumbnails[resolvedId];
      return WorkspaceDrawerModel(
        seriesCanonicalId: resolvedId,
        title: series.displayTitle,
        subtitle: _libraryItems.where((s) => s.canonicalId == resolvedId)
            .first.librarySubtitle,
        primaryActionLabel: primaryButtonLabel.trim(),
        primaryAction: primaryAction,
        posterFile: posterFile,
        fallbackThumbnailFile: thumbnailFile,
        gradientPlaceholder: CoverGradientSpec.fromTitle(
          series.displayTitle,
          fallbackKey: resolvedId,
        ),
        matchStatus: matchStatus,
        bangumiLabel: bangumiLabel,
        danmakuSummary: danmakuSummary,
        preference: pref,
        availableQualitySlots: [
          for (final slot in _controller.qualitySlots)
            WorkspaceQualitySlotOption(
              slotRef: slot.customSlotId ?? '${slot.slotIndex}',
              label: slot.name,
            ),
        ],
        availableAudioLanguages: const <String>['jpn', 'chi', 'eng'],
        availableSubtitleLanguages: const <String>['chi', 'jpn', 'eng'],
        episodes: drawerEpisodes,
        availableSources: availableSources,
        selectedSourceKey:
            _drawerSelectedSourceKey ??
            (availableSources.isNotEmpty
                ? availableSources.first.sourceKey
                : null),
        canRevertMerge: canRevertMerge,
      );
    }
    final model = project();

    if (_disposed || !_drawerOpen || _drawerSeriesId != seriesCanonicalId) {
      return;
    }
    _drawerModel = model;
    notifyListeners();
  }

  ManualBangumiSeriesBinding? _findManualBinding(
    Map<String, ManualBangumiSeriesBinding> bindings, {
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
  }) {
    final direct =
        bindings['series:${series.canonicalId}'] ?? bindings[series.canonicalId];
    if (direct != null || bindings.isEmpty) return direct;
    final keys = <String>{
      for (final s in sources)
        if (s.kind == MediaSourceKind.localFile && s.locator != null)
          ...ManualBangumiSeriesBinding.candidateScopeKeys(
            seriesFolderKey: LocalWatchHistoryStore.seriesFolderKeyFor(s.locator!),
            fallbackLocatorKey: s.locator,
          ),
      ManualBangumiSeriesBinding.buildScopeKey(normalizedSeriesTitle: series.displayTitle),
    };
    for (final key in keys) {
      final hit = bindings[key];
      if (hit != null) return hit;
    }
    return null;
  }

  int _countMatchedDanmaku({
    required String resolvedId,
    required List<LibraryEpisodeRecord> episodes,
    required List<DanmakuSeriesBinding> seriesBindings,
    required List<DanmakuEpisodeBinding> episodeBindings,
  }) {
    final epKeys = {for (final e in episodes) e.episodeKey};
    var count = 0;
    for (final b in seriesBindings) {
      if (b.seriesKey == resolvedId) count++;
    }
    for (final b in episodeBindings) {
      if (epKeys.contains(b.key.episodeKey) ||
          b.key.mediaCanonicalId == resolvedId) {
        count++;
      }
    }
    return count;
  }

  SourceItemRef? _resolvePreferredSourceRef(
    String seriesCanonicalId,
    SourceItemKey? selectedKey,
  ) {
    if (selectedKey == null) return null;
    final sources = _sourcesBySeriesId[seriesCanonicalId] ?? const [];
    for (final s in sources) {
      if (s.key == selectedKey || s.endpointId == selectedKey.endpointId) {
        return s;
      }
    }
    return null;
  }

  static SourceItemRef? _pickRepresentativeLocalSource({
    required List<SourceItemRef> sources,
    LibraryEpisodeRecord? representativeEpisode,
    SourceItemRef? preferredCandidate,
  }) {
    if (representativeEpisode != null) {
      for (final s in sources) {
        if (s.episodeKey == representativeEpisode.episodeKey &&
            s.kind == MediaSourceKind.localFile &&
            s.locator != null) {
          return s;
        }
      }
    }
    if (preferredCandidate != null &&
        preferredCandidate.kind == MediaSourceKind.localFile &&
        preferredCandidate.locator != null) {
      return preferredCandidate;
    }
    for (final s in sources) {
      if (s.kind == MediaSourceKind.localFile && s.locator != null) {
        return s;
      }
    }
    return null;
  }

  void _forgetMedia(String id) {
    _running.remove(id);
    _pendingRemoteCoverJobs.remove(id);
    _attempted.remove(id);
    _resolvedPosters.remove(id);
    _resolvedThumbnails.remove(id);
    _heroFrames.remove(id);
    _heroPosters.remove(id);
    _landscapes.remove(id);
    _matchedAliases.remove(id);
  }

  void _invalidateMedia() {
    for (final abort in _activeCoverAborts.toList()) {
      if (!abort.isCompleted) abort.complete();
    }
    _pendingRemoteCoverJobs.clear();
    _backgroundMatches = null;
    _running.clear();
    _attempted.clear();
    _targets.clear();
    _resolvedPosters.clear();
    _resolvedThumbnails.clear();
    _heroFrames.clear();
    _heroPosters.clear();
    _landscapes.clear();
    _matchedAliases.clear();
  }

  Future<void> resetAutoMatchedMetadata() async {
    if (_disposed || _resetting) return;
    _resetting = true;
    _refreshRevision++;
    _invalidateMedia();
    try {
      await _controller.workspaceLibrary.resetAutoMatchedMetadata();
    } catch (_) {
      if (!_disposed) _controller.pushToast('自动匹配未能完全重置，请重试');
    } finally {
      _resetting = false;
      if (!_disposed) {
        _syncMatchGeneration();
        await refresh();
      }
    }
  }

  void _syncMatchGeneration() {
    final generation = _controller.workspaceLibrary.matchGeneration;
    if (generation == _matchGeneration) return;
    _matchGeneration = generation;
    _invalidateMedia();
    _rematchLocal = true;
    _dismissedWarning = null;
    _controller.displayInfoCoordinator.onManualBangumiBindingChanged();
  }

  void _scheduleLandingItems() {
    if (_activeTab == WorkspaceTab.home) {
      markSeriesVisible([
        for (final h in _heroItems) h.seriesCanonicalId,
        for (final c in _continueItems.take(4)) c.seriesCanonicalId,
        for (final s in _libraryItems.take(14)) s.canonicalId,
      ]);
    } else if (_activeTab == WorkspaceTab.sources) {
      markSeriesVisible([
        for (final ep in _endpointModels)
          if (ep.endpoint.endpointId == _selectedEndpointId)
            for (final s in ep.previewSeries.take(8)) s.canonicalId,
      ]);
    }
  }

  bool get hasPendingMedia =>
      _activeRemoteCoverJobs > 0 || _pendingRemoteCoverJobs.isNotEmpty ||
      _backgroundMatches != null;

  void markSeriesVisible(Iterable<String> ids) {
    if (_disposed || _resetting) return;
    final visible = <String>{
      for (final id in ids)
        if (_targets.containsKey(id) && !_attempted.contains(id)) id,
    };
    if (visible.isEmpty) return;
    final pending = {...visible, ..._pendingRemoteCoverJobs};
    // Leave room for a full desktop viewport and a small prefetch band.
    // Fast scrolling must not enqueue the entire catalog.
    _pendingRemoteCoverJobs
      ..clear()
      ..addAll(pending.take(48));
    _drainMediaJobs();
  }

  void _drainMediaJobs() {
    while (!_disposed && !_resetting &&
        _activeRemoteCoverJobs < _maxConcurrentRemoteCoverJobs) {
      final background = _pendingRemoteCoverJobs.isEmpty;
      final String id;
      if (background) {
        final remaining = _backgroundMatches;
        if (remaining == null || !remaining.moveNext()) {
          _backgroundMatches = null;
          break;
        }
        id = remaining.current;
        if (_attempted.contains(id)) continue;
      } else {
        id = _pendingRemoteCoverJobs.first;
        _pendingRemoteCoverJobs.remove(id);
        if (_running.containsKey(id)) {
          // A background lookup became visible. Finish it before requesting
          // its artwork; starting a second lookup would race its metadata.
          _pendingRemoteCoverJobs.add(id);
          break;
        }
        if (!_attempted.add(id)) continue;
      }
      if (!_targets.containsKey(id) || _running.containsKey(id)) continue;
      final token = Object();
      _running[id] = token;
      _activeRemoteCoverJobs++;
      unawaited(_resolveMedia(id, token, background: background).catchError((Object _) {
        // A missing image or offline provider leaves the gradient in place.
      }).whenComplete(() {
        if (_running[id] == token) _running.remove(id);
        _activeRemoteCoverJobs--;
        _drainMediaJobs();
      }));
    }
  }

  Future<void> _resolveMedia(String id, Object token, {required bool background}) async {
    final target = _targets[id]!;
    final series = _seriesById[id]!;
    final sources = _sourcesBySeriesId[id] ?? const <SourceItemRef>[];
    final library = _controller.workspaceLibrary;
    bool valid() => !_disposed && _running[id] == token &&
        library.matchGeneration == _matchGeneration;
    final resolver = library.getCoverResolver(
      libmpvPath: _controller.runtimeConfig.resolveLibmpvPath(),
    );
    final path = target.path;
    final episode = target.episode;
    final ms = episode?.durationMs ?? 0;
    final request = LibraryCoverRequest(
      seriesCanonicalId: id, seriesTitle: series.displayTitle,
      localVideoPath: path, mediaDuration: ms > 0 ? Duration(milliseconds: ms) : null,
      allowRemoteFetch: false, allowFrameExtraction: _effectiveAllowFrameExtraction,
    );
    final negative = library.negativeCache;
    Future<File?> frame(bool hero) async {
      final key = (seriesCanonicalId: id,
          queryFingerprint: 'frame-v2:$hero:$path:$ms:${episode?.episodeKey}');
      if (await negative.isMiss(key) || !valid()) return null;
      final result = hero ? await resolver.resolveHeroBackdropFrame(request)
          : await resolver.resolveFrameThumbnail(request);
      if (valid() && result.file == null && _effectiveAllowFrameExtraction) {
        await negative.recordMiss(key);
      }
      return result.file;
    }

    if (background) {
      await _resolvePoster(series, sources, target.manual, path, resolver, valid,
          metadataOnly: true);
      return;
    }

    if (!_resolvedThumbnails.containsKey(id)) {
      final cached = await _lookupCachedHistoryFrame(
        thumbCache: resolver.thumbCache, rootId: id, sources: sources,
        representativeEpisodeKey: episode?.episodeKey,
        representativeLocalVideoPath: path,
      );
      if (!valid()) return;
      if (cached != null) {
        _resolvedThumbnails[id] = cached;
        _applyResolvedSeriesMedia(id);
      }
    }

    if (!_resolvedPosters.containsKey(id)) {
      final file = await _resolvePoster(series, sources, target.manual, path, resolver, valid);
      if (!valid()) return;
      if (file != null) {
        final type = await LibraryCoverResolver.classifyHeroArtwork(file);
        if (!valid()) return;
        _resolvedPosters[id] = file;
        if (type.landscape) _landscapes[id] = file;
        if (type.poster) _heroPosters[id] = file;
        if (type.landscape || type.poster) _heroFrames.remove(id);
        _applyResolvedSeriesMedia(id);
      }
    }
    if (path == null || !valid()) return;
    if (!_landscapes.containsKey(id) && !_heroPosters.containsKey(id) &&
        !_heroFrames.containsKey(id) &&
        _heroItems.any((h) => h.seriesCanonicalId == id)) {
      final hd = await frame(true);
      if (!valid()) return;
      if (hd != null) {
        _heroFrames[id] = hd;
        _applyResolvedSeriesMedia(id);
      }
    }
    if (!_resolvedThumbnails.containsKey(id) &&
        (!_resolvedPosters.containsKey(id) || episode?.lastWatchedAt != null)) {
      final thumb = await frame(false);
      if (!valid() || thumb == null) return;
      _resolvedThumbnails[id] = thumb;
      _applyResolvedSeriesMedia(id);
    }
  }

  Future<File?> _lookupCachedHistoryFrame({
    required RecentThumbCache thumbCache,
    required String rootId,
    required List<SourceItemRef> sources,
    required String? representativeEpisodeKey,
    required String? representativeLocalVideoPath,
  }) async {
    final normalizedRep = representativeLocalVideoPath == null
        ? null
        : _normalizeTitleLocator(representativeLocalVideoPath);
    final sourceLocators = <String>{
      for (final s in sources)
        if (s.locator != null) _normalizeTitleLocator(s.locator!),
    };
    final keysToTry = <String>[];
    for (final entry in _controller.historyStore.entries) {
      final thumbKey = entry.thumbnailKey;
      if (thumbKey == null) continue;
      final entryLoc = _normalizeTitleLocator(entry.locator);
      final matchesRep =
          (normalizedRep != null && entryLoc == normalizedRep) ||
          (entry.seriesKey == rootId && representativeEpisodeKey != null &&
              entry.episodeKey == representativeEpisodeKey);
      if (matchesRep) {
        keysToTry.insert(0, thumbKey);
      } else if (entry.seriesKey == rootId ||
          sourceLocators.contains(entryLoc)) {
        keysToTry.add(thumbKey);
      }
    }
    for (final key in keysToTry) {
      final file = await thumbCache.lookupUsableCover(key);
      if (file != null && await LibraryCoverResolver.isUsableHistoryFrame(file)) {
        return file;
      }
    }
    return null;
  }

  ({String? coverUrl, int? bangumiId}) _findCachedBangumiHint({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
  }) {
    final displayMap = _controller.displayInfoListenable.value;
    final normalizedLocators = <String>{
      for (final s in sources)
        if (s.locator?.trim().isNotEmpty == true) _normalizeTitleLocator(s.locator!),
    };
    // displayIdentityKeyFor may itself return a bare episode key. Never
    // consult it here. Prefer exact scopes over an inferred folder match.
    for (final key in ['series:${series.canonicalId}', ...normalizedLocators]) {
      final info = displayMap[key];
      final url = MediaDisplayInfo.normalizeCoverUrl(info?.coverUrl);
      if (url != null) return (coverUrl: url, bangumiId: info?.bangumiSubjectId);
    }

    for (final entry in _controller.historyStore.entries) {
      final url = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
      if (url == null) continue;
      final entryLoc = _normalizeTitleLocator(entry.locator);
      if (entry.seriesKey == series.canonicalId || normalizedLocators.contains(entryLoc)) {
        return (coverUrl: url, bangumiId: entry.bangumiSubjectId);
      }
    }
    // A shared scan root is never a series folder. Require the scanner to
    // independently assign the historical file to this very same series.
    final roots = <String, String>{};
    for (final source in sources) {
      final locator = source.locator;
      final uri = _endpointsById[source.endpointId]?.baseUri;
      if (source.kind != MediaSourceKind.localFile || locator == null ||
          uri == null || !uri.isScheme('file')) {
        continue;
      }
      final root = p.normalize(uri.toFilePath());
      final folder = p.dirname(p.normalize(locator));
      if (p.isWithin(root, folder)) roots[_normalizeTitleLocator(folder)] = root;
    }
    if (roots.isNotEmpty) {
      for (final entry in _controller.historyStore.entries) {
        final root = roots[_normalizeTitleLocator(p.dirname(p.normalize(entry.locator)))];
        final url = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
        if (root == null || url == null ||
            (entry.seriesKey != null && entry.seriesKey != series.canonicalId)) {
          continue;
        }
        final inferred = LocalMediaClassifier.classify(filePath: entry.locator, rootPath: root);
        if (inferred.seriesCanonicalId == series.canonicalId) {
          return (coverUrl: url, bangumiId: entry.bangumiSubjectId);
        }
      }
    }
    return const (coverUrl: null, bangumiId: null);
  }

  Future<File?> _resolvePoster(
    LibrarySeriesRecord series, List<SourceItemRef> sources,
    ManualBangumiSeriesBinding? manual, String? path,
    LibraryCoverResolver resolver, bool Function() valid, {bool metadataOnly = false}
  ) async {
    final id = series.canonicalId;
    final canFetch = _effectiveAllowRemoteCoverFetch;
    final claims = path == null ? null : MediaTitleSanitizer.parseFilename(path);
    final season = claims?.seasonNumber ?? _targets[id]?.episode?.seasonNumber;
    final previousSeason = MediaTitleSanitizer.extractSeasonHint(series.displayTitle) ??
        MediaTitleSanitizer.extractSeasonHint(series.originalTitle ?? '');
    final staleSeason = path != null && manual == null && season != null &&
        (previousSeason ?? 1) != season && series.externalIds.containsKey('bangumi');
    final hasStem = BangumiTitleMatcher.canAutoMatch(series.displayTitle) ||
        (claims != null && BangumiTitleMatcher.canAutoMatch(claims.cleanSeriesTitle));
    // Old watch entries can outlive a reset and even a restart. Never
    // resurrect their unverified poster on a classifier-owned card.
    final hint = !id.startsWith('local_series_') && hasStem &&
        manual == null && _matchGeneration == 0 && (season ?? 1) == 1 &&
        !staleSeason
        ? _findCachedBangumiHint(series: series, sources: sources)
        : (coverUrl: null, bangumiId: null);
    final known = staleSeason ? null : int.tryParse(series.externalIds['bangumi'] ?? '');
    final cached = known == null || hint.bangumiId == known ? hint.coverUrl : null;
    Future<File?> fetch(String? uri, String? poster) async {
      final result = await resolver.resolvePoster(LibraryCoverRequest(
        seriesCanonicalId: id, seriesTitle: series.displayTitle,
        manualCoverUri: uri, remotePosterUrl: poster,
        allowRemoteFetch: canFetch, allowFrameExtraction: false,
      ));
      return result.file;
    }

    final uri = manual?.bangumiCoverUrl ?? (staleSeason ? null : series.coverUri);
    File? file;
    if (!metadataOnly && (uri != null || cached != null)) file = await fetch(uri, cached);
    if (!valid() || manual != null || !canFetch || !_controller.canInspectRecentBangumi) {
      return file;
    }
    if (file != null && (series.originalTitle != null ||
        (known == null && hint.bangumiId == null))) {
      return file;
    }

    if (!hasStem) return file;
    final negative = _controller.workspaceLibrary.negativeCache;
    final key = (seriesCanonicalId: id,
        queryFingerprint: 'match-v3:$season:${series.displayTitle}:${series.originalTitle}:$path:$known');
    if (await negative.isMiss(key) || !valid()) return file;
    // A legacy history hint may provide a cached image but isn't evidence
    // for persisting an ID. Resolve the actual release via the matcher.
    final subjectId = known;
    BangumiSubjectCandidate? candidate;
    if (subjectId != null && subjectId > 0) {
      final lookup = await _withCoverAbort((abort) =>
          _controller.lookupRecentBangumiSubject(subjectId, abortTrigger: abort.future));
      if (!valid()) return null;
      candidate = lookup?.subject;
      if (candidate == null && file != null) return file;
    }
    candidate ??= await _resolveBangumiPosterViaMatcher(
      series: series, sources: sources, localVideoPath: path, valid: valid,
      season: season,
      onMiss: () => negative.recordMiss(key),
    );
    if (candidate == null || !valid()) return file;
    final matchedId = candidate.id;
    final cn = candidate.nameCn.trim();
    final original = candidate.name.trim();
    final title = cn.isEmpty ? original : cn;
    final url = MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl);
    final repo = _controller.workspaceLibrary.currentRepository;
    if (repo is! LibraryM4Repository || title.isEmpty) return file;
    final now = DateTime.now().toUtc();
    final changed = await repo.m4Transaction((tx) async {
      if (!valid()) return false;
      return tx.patchAutoMatchedSeriesMetadata(
        seriesCanonicalId: id, displayTitle: title, originalTitle: original,
        coverUri: url, bangumiId: matchedId, updatedAt: now,
        aliases: [series.displayTitle, ...candidate!.aliases],
      );
    });
    if (!valid()) return null;
    if (changed) {
      _seriesById[id] = LibrarySeriesRecord(
        canonicalId: id, displayTitle: title,
        originalTitle: original.isEmpty ? series.originalTitle : original,
        coverUri: url ?? series.coverUri,
        externalIds: {...series.externalIds, 'bangumi': '${candidate.id}'},
        createdAt: series.createdAt, updatedAt: now,
      );
      _matchedAliases[id] = [series.displayTitle, ...candidate.aliases];
      _applyResolvedSeriesMedia(id, metadataChanged: true);
    } else if (known != candidate.id) {
      return file;
    }
    if (metadataOnly || url == null || (file != null && (url == uri || url == cached))) return file;
    return await fetch(null, url) ?? file;
  }

  Future<BangumiSubjectCandidate?> _resolveBangumiPosterViaMatcher({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    required bool Function() valid,
    required Future<void> Function() onMiss,
    required int? season,
    String? localVideoPath,
  }) async {
    final probes = <String>[];
    final seenQueries = <String>{};
    final folder = localVideoPath == null ? '' : p.basename(p.dirname(localVideoPath));
    final part = RegExp(r'^(?:第([一二三四五六七八九\d]+)部分|(?:part|cour)[ ._-]*(\d+))$',
        caseSensitive: false).firstMatch(folder);
    final partToken = part?[1] ?? part?[2];
    final partNumber = partToken == null ? null : int.tryParse(partToken) ??
        MediaTitleSanitizer.extractSeasonHint('第$partToken季');
    // A later block with no part number could be the second or third cour.
    // Don't cache a first-part poster as the identity for that block.
    if (folder == '下半部分') return null;

    void addProbe(String raw, {required bool isPath}) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return;
      final claims = MediaTitleSanitizer.parseFilename(trimmed);
      if (isPath && claims.isSpecialOrExtra) return;
      final sanitized = MediaTitleSanitizer.sanitizeForNetworkQuery(
        claims.cleanSeriesTitle,
      );
      if (!BangumiTitleMatcher.canAutoMatch(sanitized)) return;
      if (seenQueries.add(sanitized.toLowerCase())) {
        if (partNumber != null && partNumber > 1) {
          final title = RegExp(r'\b(?:part|cour)\s*\d+\b', caseSensitive: false)
              .hasMatch(sanitized) ? sanitized : '$sanitized Part $partNumber';
          probes.add('$title S${season ?? 1}E01.mkv');
          return;
        }
        // The controller accepts a locator only. Carry the representative
        // season through title-only probes using the existing SxxEyy parser.
        if (season != null && season > 1 && claims.seasonNumber == null) {
          probes.add('$sanitized S${season}E01.mkv');
        } else if (isPath || claims.seasonNumber == null || season == null ||
            claims.seasonNumber == season) {
          probes.add(trimmed);
        }
      }
    }

    if (localVideoPath != null) {
      addProbe(localVideoPath, isPath: true);
    } else {
      for (final s in sources) {
        if (s.kind == MediaSourceKind.localFile && s.locator != null) {
          addProbe(s.locator!, isPath: true);
          if (probes.isNotEmpty) break;
        }
      }
    }
    addProbe(series.displayTitle, isPath: false);
    if (series.originalTitle != null) {
      addProbe(series.originalTitle!, isPath: false);
    }

    var definitive = probes.isNotEmpty;
    for (final probe in probes) {
      if (!valid()) return null;
      final entry = RecentWatchEntry(
        locator: probe,
        displayTitle: series.displayTitle,
        episodeKey: 'series:${series.canonicalId}',
        lastPosition: Duration.zero,
        duration: Duration.zero,
        lastOpenedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        seriesKey: series.canonicalId,
      );
      final info = await _withCoverAbort(
        (abort) => _controller.resolveRecentDisplayInfo(
          entry,
          coverInspection: abort,
        ),
      );
      if (!valid() || info == null) return null;
      if (info.source != DisplayTitleSource.bangumiMatched || info.bangumiSubjectId == null) {
        if (info.failureReason != 'no_confident_bangumi_match') definitive = false;
        continue;
      }
      var coverUrl = MediaDisplayInfo.normalizeCoverUrl(info.coverUrl);
      if (coverUrl == null &&
          info.bangumiSubjectId != null &&
          info.bangumiSubjectId! > 0) {
        final lookup = await _withCoverAbort(
          (abort) => _controller.lookupRecentBangumiSubject(
            info.bangumiSubjectId!,
            abortTrigger: abort.future,
          ),
        );
        coverUrl = MediaDisplayInfo.normalizeCoverUrl(lookup?.subject?.coverUrl);
      }
      return BangumiSubjectCandidate(
        id: info.bangumiSubjectId!, name: info.originalTitle ?? info.primaryTitle,
        nameCn: info.primaryTitle, aliases: info.alternateTitles, coverUrl: coverUrl,
      );
    }
    if (definitive && valid()) await onMiss();
    return null;
  }

  Future<T?> _withCoverAbort<T>(
    Future<T> Function(Completer<void> abort) run,
  ) async {
    if (_disposed) return null;
    final abort = Completer<void>();
    _activeCoverAborts.add(abort);
    try {
      return await run(abort);
    } finally {
      _activeCoverAborts.remove(abort);
      if (!abort.isCompleted) abort.complete();
    }
  }

  void _applyResolvedSeriesMedia(String rootId, {bool metadataChanged = false}) {
    if (_disposed) return;
    final series = _seriesById[rootId];
    if (series == null) return;
    final posterFile = _resolvedPosters[rootId];
    final thumbnailFile = _resolvedThumbnails[rootId];

    WorkspaceSeriesCardModel updateSeriesCard(WorkspaceSeriesCardModel card) =>
        card.canonicalId != rootId
            ? card
            : WorkspaceSeriesCardModel(
                canonicalId: card.canonicalId,
                title: series.displayTitle,
                originalTitle: series.originalTitle,
                alternateTitles: {...card.alternateTitles, ...?_matchedAliases[rootId]},
                isPureSpecialOnly: card.isPureSpecialOnly,
                hasCover: card.hasCover || series.coverUri != null,
                matchStatus: metadataChanged ? WorkspaceMatchStatus.matched : card.matchStatus,
                episodeCount: card.episodeCount,
                isMovie: card.isMovie,
                movieYearOrDuration: card.movieYearOrDuration,
                action: card.action,
                protocols: card.protocols,
                posterFile: posterFile ?? card.posterFile,
                fallbackThumbnailFile:
                    thumbnailFile ?? card.fallbackThumbnailFile,
                gradientPlaceholder: card.gradientPlaceholder,
                originalResolutionLabel: card.originalResolutionLabel,
                enhancementStatusLabel: card.enhancementStatusLabel,
                lastWatchedAt: card.lastWatchedAt,
                addedAt: card.addedAt,
              );

    var changed = false;
    final nextLibrary = <WorkspaceSeriesCardModel>[];
    for (final card in _libraryItems) {
      if (card.canonicalId == rootId) {
        changed = true;
        nextLibrary.add(updateSeriesCard(card));
      } else {
        nextLibrary.add(card);
      }
    }
    if (changed) {
      if (metadataChanged) nextLibrary.sort(WorkspaceSeriesCardModel.compareActivity);
      _libraryItems = List<WorkspaceSeriesCardModel>.unmodifiable(nextLibrary);
      if (metadataChanged) _updatePaletteSeries();
    }

    var continueChanged = false;
    final nextContinue = <WorkspaceContinueCardModel>[];
    for (final card in _continueItems) {
      if (card.seriesCanonicalId == rootId) {
        continueChanged = true;
        nextContinue.add(
          WorkspaceContinueCardModel(
            seriesCanonicalId: card.seriesCanonicalId,
            title: series.displayTitle,
            action: card.action,
            thumbnailFile: thumbnailFile ?? card.thumbnailFile,
            posterFile: posterFile ?? card.posterFile,
            gradientPlaceholder: card.gradientPlaceholder,
            originalResolutionLabel: card.originalResolutionLabel,
            enhancementStatusLabel: card.enhancementStatusLabel,
            sourceLabel: card.sourceLabel,
          ),
        );
      } else {
        nextContinue.add(card);
      }
    }
    if (continueChanged) {
      _continueItems = List<WorkspaceContinueCardModel>.unmodifiable(
        nextContinue,
      );
    }

    if (changed || continueChanged) {
      _heroItems = _buildHeroItems(_continueItems, _libraryItems);
      _endpointModels = List<WorkspaceSourceEndpointModel>.unmodifiable([
        for (final ep in _endpointModels)
          if (ep.previewSeries.any((s) => s.canonicalId == rootId))
            WorkspaceSourceEndpointModel(
              endpoint: ep.endpoint,
              availability: ep.availability,
              seriesCount: ep.seriesCount,
              episodeCount: ep.episodeCount,
              connectionReport: ep.connectionReport,
              scanProgress: ep.scanProgress,
              views: ep.views,
              previewSeries: [
                for (final s in ep.previewSeries) updateSeriesCard(s),
              ],
              directPlaySupported: ep.directPlaySupported,
              credentialProtected: ep.credentialProtected,
            )
          else
            ep,
      ]);
    }

    if (_drawerOpen && _drawerSeriesId == rootId) {
      unawaited(_reloadDrawerModel(rootId));
    }
    if (changed || continueChanged) {
      notifyListeners();
    }
  }

  static String _normalizeTitleLocator(String locator) =>
      locator.trim().replaceAll('\\', '/').toLowerCase();

  void _publishBridgeState() {
    if (_disposed) return;
    _bridgeState.value = WorkspaceBridgeState(
      activeTab: _activeTab.name,
      seriesDrawerOpen: _drawerOpen,
      endpointCount: _endpointCount,
      remoteEndpointCount: _remoteEndpointCount,
      seriesCount: _seriesCount,
      scanning: _scanningEndpointIds.isNotEmpty,
      endpointProtocols: Map<String, MediaSourceProtocol>.unmodifiable({
        for (final ep in _endpointsById.values)
          ep.endpointId: _effectiveProtocol(ep),
      }),
    );
  }

  static MediaSourceProtocol _effectiveProtocol(MediaSourceEndpoint ep) =>
      ep.protocol ??
      (ep.kind == MediaSourceKind.localFile
          ? MediaSourceProtocol.localDirectory
          : MediaSourceProtocol.webdav);

  static String? _formatResolutionLabel(SourceItemFacts? facts) {
    if (facts == null) return null;
    final hint = facts.resolutionHint?.trim();
    if (hint != null && hint.isNotEmpty) return hint;
    final height = facts.videoHeight;
    if (height == null || height <= 0) return null;
    if (height >= 2160) return '4K';
    if (height >= 1080) return '1080p';
    if (height >= 720) return '720p';
    return '${height}p';
  }

  String? _formatEnhancementLabel(SeriesPreference? pref) {
    final slotRef = pref?.slotRef;
    if (slotRef == '0') return null;
    if (slotRef != null && slotRef.isNotEmpty) return '超分';
    if (_controller.enhancementStatus.value.enabled &&
        _controller.activeSlot > 0) {
      return '超分';
    }
    return null;
  }

  static String _versionLabel(SourceItemRef source, String summary) {
    final path = source.locator;
    if (source.kind != MediaSourceKind.localFile || path == null || path.contains('://')) {
      return summary;
    }
    final file = p.basename(path);
    final parent = p.basename(p.dirname(path));
    final root = p.rootPrefix(path);
    return [
      summary,
      if (parent.isNotEmpty && parent != '.' && !root.contains(parent) &&
          parent.toLowerCase() != Platform.environment['USERNAME']?.toLowerCase()) parent,
      file,
    ].join(' · ');
  }

  static String _formatSourceOptionSummary(
    SourceItemFacts? facts,
    MediaSourceProtocol protocol,
  ) {
    final parts = <String>[
      if (facts != null && _formatResolutionLabel(facts) != null)
        _formatResolutionLabel(facts)!,
      if (facts?.container != null && facts!.container!.isNotEmpty)
        facts.container!.toUpperCase(),
      if (facts?.fileSizeBytes != null && facts!.fileSizeBytes! > 0)
        '${(facts.fileSizeBytes! / (1024 * 1024)).round()} MB',
      if (protocol == MediaSourceProtocol.emby ||
          protocol == MediaSourceProtocol.jellyfin)
        (facts?.directPlay ?? true) ? 'Direct Play' : '转码回退',
    ];
    return parts.isEmpty ? protocol.displayLabel : parts.join(' · ');
  }

  static String? _firstOriginalFileName(Iterable<SourceItemRef> refs) {
    for (final r in refs) {
      final loc = r.locator?.trim();
      if (loc != null && loc.isNotEmpty) {
        return p.basename(loc);
      }
    }
    return null;
  }

  static String _formatDurationClock(Duration d) {
    final total = d.inSeconds;
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pendingRemoteCoverJobs.clear();
    _backgroundMatches = null;
    for (final abort in _activeCoverAborts.toList(growable: false)) {
      if (!abort.isCompleted) abort.complete();
    }
    _activeCoverAborts.clear();
    if (_attached) {
      _controller.workspaceLibrary.catalogRevisionListenable.removeListener(
        _onCatalogRevisionChanged,
      );
      _controller.enhancementStatus.removeListener(_onEnhancementChanged);
      _controller.multiSourcePlayback.activeSessionNotifier.removeListener(
        _onPlaybackSessionChanged,
      );
      _controller.library?.workspacePreferencesListenable.removeListener(
        _onWorkspacePreferencesChanged,
      );
      VelaTestBridge.detachWorkspaceProbe(_controller, _bridgeState);
    }
    _bridgeState.dispose();
    super.dispose();
  }
}

class _WorkspaceBangumiSearchDialog extends StatefulWidget {
  const _WorkspaceBangumiSearchDialog({
    required this.controller,
    required this.initialKeyword,
  });

  final VelaPlayerController controller;
  final String initialKeyword;

  @override
  State<_WorkspaceBangumiSearchDialog> createState() =>
      _WorkspaceBangumiSearchDialogState();
}

class _WorkspaceBangumiSearchDialogState
    extends State<_WorkspaceBangumiSearchDialog> {
  late final TextEditingController _keywordCtrl = TextEditingController(
    text: widget.initialKeyword,
  );
  bool _searching = false;
  String? _error;
  List<BangumiSubjectCandidate> _candidates = const <BangumiSubjectCandidate>[];
  Completer<void>? _abort;

  @override
  void initState() {
    super.initState();
    if (_keywordCtrl.text.trim().isNotEmpty) {
      unawaited(_search());
    }
  }

  @override
  void dispose() {
    if (_abort != null && !_abort!.isCompleted) _abort!.complete();
    _keywordCtrl.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _keywordCtrl.text.trim();
    if (kw.isEmpty) return;
    if (_abort != null && !_abort!.isCompleted) _abort!.complete();
    final abort = _abort = Completer<void>();
    setState(() {
      _searching = true;
      _error = null;
    });
    try {
      final results = await widget.controller.searchBangumiAnime(
        kw,
        abortTrigger: abort.future,
      );
      if (!mounted || !identical(_abort, abort)) return;
      setState(() {
        _searching = false;
        _candidates = results;
        if (results.isEmpty) {
          _error = '未搜到相关 Bangumi 条目，可尝试日文原名或别名';
        }
      });
    } catch (e) {
      if (!mounted || !identical(_abort, abort)) return;
      setState(() {
        _searching = false;
        _error = '搜索失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return FocusScope(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: VelaOverlayTransition(
        child: Dialog(
          backgroundColor: Colors.transparent,
          child: Container(
            width: 520,
            constraints: const BoxConstraints(maxHeight: 540),
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: tokens.overlaySurfaceColor,
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              border: tokens.overlayBorder,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.auto_fix_high_rounded,
                      color: tokens.accentColor,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '修正 Bangumi 匹配',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, color: Colors.white60),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _keywordCtrl,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        onSubmitted: (_) => unawaited(_search()),
                        decoration: InputDecoration(
                          isDense: true,
                          filled: true,
                          fillColor: tokens.insetSurfaceColor,
                          hintText: '输入番剧名称…',
                          hintStyle: const TextStyle(color: Colors.white38),
                          border: OutlineInputBorder(
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            borderSide: BorderSide(
                              color: tokens.hairlineBorderColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.accentColor,
                        foregroundColor: tokens.onAccentColor,
                      ),
                      onPressed: () => unawaited(_search()),
                      child: const Text('搜索'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      _error!,
                      style: const TextStyle(
                        color: kControlCenterWarning,
                        fontSize: 12,
                      ),
                    ),
                  ),
                Flexible(
                  child: _searching
                      ? Center(
                          child: CircularProgressIndicator(
                            color: tokens.accentColor,
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          itemCount: _candidates.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 6),
                          itemBuilder: (_, idx) {
                            final item = _candidates[idx];
                            final title = item.nameCn.trim().isNotEmpty
                                ? item.nameCn.trim()
                                : item.name.trim();
                            return ListTile(
                              tileColor: tokens.insetSurfaceColor,
                              shape: RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                                side: BorderSide(
                                  color: tokens.hairlineBorderColor,
                                ),
                              ),
                              title: Text(
                                title,
                                style: const TextStyle(color: Colors.white),
                              ),
                              subtitle: item.name.trim() != title
                                  ? Text(
                                      item.name,
                                      style: const TextStyle(
                                        color: Colors.white54,
                                        fontSize: 12,
                                      ),
                                    )
                                  : null,
                              trailing: Text(
                                '#${item.id}',
                                style: const TextStyle(color: Colors.white38),
                              ),
                              onTap: () => Navigator.of(context).pop(item),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
