import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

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
import '../../media/recent_thumb_cache.dart';
import '../../media/remote/common/remote_credentials.dart';
import '../../storage/sqlite_library_repository.dart';
import '../../testing/vela_test_bridge.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_overlay_transition.dart';
import '../vela_toast.dart';
import '../workspace/workspace.dart';
import 'shell_command_palette_helper.dart';

typedef _CatalogProjectData = ({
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
  bool _applyingWorkspacePreferences = false;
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
  final Map<String, String> _resolvedThumbnailKeys = <String, String>{};
  final Set<String> _posterResolutionInFlight = <String>{};
  final Set<String> _frameResolutionInFlight = <String>{};
  final Set<String> _bangumiMatchAttempted = <String>{};
  final Queue<Future<void> Function()> _pendingRemoteCoverJobs =
      Queue<Future<void> Function()>();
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
  List<WorkspaceSeriesCardModel> get libraryItems => _libraryItems;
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
      await lib.loadWorkspacePreferences();
      if (_disposed) return;
      _applyWorkspacePreferences(lib.workspacePreferences);
    }
    if (_disposed) return;
    if (_controller.workspaceLibrary.currentRepository != null) {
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
    final nextFilter = filter ?? _libraryFilter;
    final nextSort = sort ?? _librarySort;
    final nextViewMode = viewMode ?? _libraryViewMode;
    if (_libraryFilter == nextFilter &&
        _librarySort == nextSort &&
        _libraryViewMode == nextViewMode) {
      return;
    }
    _applyingWorkspacePreferences = true;
    _libraryFilter = nextFilter;
    _librarySort = nextSort;
    _libraryViewMode = nextViewMode;
    _applyingWorkspacePreferences = false;
    notifyListeners();
  }

  void _persistWorkspacePreferences() {
    if (_applyingWorkspacePreferences) return;
    final lib = _controller.library;
    if (lib == null) return;
    final next = ProfileWorkspacePreferences(
      libraryFilter: _libraryFilter.name,
      librarySort: _librarySort.name,
      libraryViewMode: _libraryViewMode.name,
    );
    if (lib.workspacePreferences == next) return;
    unawaited(lib.saveWorkspacePreferences(next));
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
      _resolvedPosters.clear();
      _resolvedThumbnails.clear();
      _resolvedThumbnailKeys.clear();
      _posterResolutionInFlight.clear();
      _frameResolutionInFlight.clear();
      _bangumiMatchAttempted.clear();
      _pendingRemoteCoverJobs.clear();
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
    unawaited(refresh());
  }

  void _onEnhancementChanged() {
    if (_disposed) return;
    unawaited(refresh());
  }

  void _onPlaybackSessionChanged() {
    if (_disposed || !_drawerOpen || _drawerSeriesId == null) return;
    unawaited(_reloadDrawerModel(_drawerSeriesId!));
  }

  void selectTab(WorkspaceTab tab) {
    _userSelectedTab = true;
    if (_activeTab == tab) return;
    _activeTab = tab;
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
    _persistWorkspacePreferences();
  }

  void setLibraryViewMode(WorkspaceLibraryViewMode mode) {
    if (_libraryViewMode == mode) return;
    _libraryViewMode = mode;
    notifyListeners();
    _persistWorkspacePreferences();
  }

  void selectEndpoint(String endpointId) {
    if (_selectedEndpointId == endpointId) return;
    _selectedEndpointId = endpointId;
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
      await _reloadDrawerModel(seriesId);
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

    final scopeKey = await _resolveBangumiScopeKey(seriesCanonicalId);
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
          ..['bangumi'] = '${candidate.id}';
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: current.canonicalId,
            displayTitle: displayTitle,
            originalTitle: current.originalTitle ?? (orig.isEmpty ? null : orig),
            coverUri: coverUrl ?? current.coverUri,
            externalIds: nextExternal,
            createdAt: current.createdAt,
            updatedAt: now,
          ),
        );
      }
    });
    _bangumiMatchAttempted.remove(seriesCanonicalId);
    _posterResolutionInFlight.remove(seriesCanonicalId);
    _resolvedPosters.remove(seriesCanonicalId);
    _controller.displayInfoCoordinator.onManualBangumiBindingChanged();

    if (coverUrl != null && !_disposed) {
      final resolver = _controller.workspaceLibrary.getCoverResolver(
        libmpvPath: _controller.runtimeConfig.resolveLibmpvPath(),
      );
      final resolved = await resolver.resolvePoster(
        LibraryCoverRequest(
          seriesCanonicalId: seriesCanonicalId,
          seriesTitle: displayTitle,
          manualCoverUri: coverUrl,
          allowRemoteFetch: _effectiveAllowRemoteCoverFetch,
          allowFrameExtraction: false,
        ),
      );
      if (!_disposed && resolved.file != null) {
        _resolvedPosters[seriesCanonicalId] = resolved.file!;
      }
    }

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

  Future<void> _executeRefresh() async {
    final repo = await _controller.workspaceLibrary.ensureRepository();
    if (repo == null || _disposed) return;
    final rev = ++_refreshRevision;

    final data = await repo.readCatalogSnapshot((view) async {
      final endpoints = await view.endpoints();
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final allSeries = await view.series();
      final allSourceItems = await view.sourceItems();
      final facts = allSourceItems.isEmpty
          ? const <SourceItemKey, SourceItemFacts>{}
          : await view.factsForKeys(allSourceItems.map((s) => s.key));
      final manualBindings = await view.manualBangumiBindings();
      final seriesBindings = await view.seriesBindings();
      final episodeBindings = await view.episodeBindings();

      final membersByRoot = <String, Set<String>>{};
      for (final s in allSeries) {
        final root = engine.resolveSeries(s.canonicalId);
        membersByRoot.putIfAbsent(root, () => <String>{root}).add(s.canonicalId);
      }

      final prefsByRoot = <String, SeriesPreference?>{};
      for (final root in membersByRoot.keys) {
        prefsByRoot[root] = await view.resolvedPreference(root);
      }

      return (
        rootIds: membersByRoot.keys.toList(growable: false),
        endpoints: endpoints,
        overrides: overrides,
        allSeries: allSeries,
        allSourceItems: allSourceItems,
        facts: facts,
        manualBindings: manualBindings,
        seriesBindings: seriesBindings,
        episodeBindings: episodeBindings,
        preferencesByResolvedSeries: prefsByRoot,
      );
    });

    if (_disposed || rev != _refreshRevision) return;
    final episodesByRoot = <String, List<LibraryEpisodeRecord>>{};
    for (final root in data.rootIds) {
      if (_disposed || rev != _refreshRevision) return;
      episodesByRoot[root] = await _controller.workspaceLibrary
          .episodesForResolvedSeries(root);
    }

    if (_disposed || rev != _refreshRevision) return;
    _applyCatalogData((
      endpoints: data.endpoints,
      overrides: data.overrides,
      allSeries: data.allSeries,
      allSourceItems: data.allSourceItems,
      facts: data.facts,
      manualBindings: data.manualBindings,
      seriesBindings: data.seriesBindings,
      episodeBindings: data.episodeBindings,
      episodesByResolvedSeries: episodesByRoot,
      preferencesByResolvedSeries: data.preferencesByResolvedSeries,
    ));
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

    final rootRecords = <String, LibrarySeriesRecord>{};
    for (final s in data.allSeries) {
      final rootId = engine.resolveSeries(s.canonicalId);
      if (s.canonicalId == rootId || !rootRecords.containsKey(rootId)) {
        rootRecords[rootId] = s;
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

    for (final entry in rootRecords.entries) {
      final rootId = entry.key;
      final series = entry.value;
      final episodes =
          data.episodesByResolvedSeries[rootId] ?? const <LibraryEpisodeRecord>[];
      final sources = sourcesByRoot[rootId] ?? const <SourceItemRef>[];
      final isMovie =
          episodes.length == 1 &&
          episodes.single.episodeNumber == null &&
          episodes.single.episodeKey.startsWith('movie-');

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
      final posterFile = _resolvedPosters[rootId];
      final thumbnailFile = _resolvedThumbnails[rootId];
      final gradient = CoverGradientSpec.fromTitle(
        series.displayTitle,
        fallbackKey: rootId,
      );

      final card = WorkspaceSeriesCardModel(
        canonicalId: rootId,
        title: series.displayTitle,
        episodeCount: math.max(episodes.length, isMovie ? 1 : 0),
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

      final repEpisode = action.episode ?? episodes.firstOrNull;
      final repSource = _pickRepresentativeLocalSource(
        sources: sources,
        representativeEpisode: repEpisode,
        preferredCandidate: preferredCandidate,
      );
      final manualBinding = _findManualBinding(
        data.manualBindings,
        series: series,
        sources: sources,
      );
      _maybeScheduleCoverResolution(
        series: series,
        sources: sources,
        manualBinding: manualBinding,
        representativeEpisode: repEpisode,
        representativeLocalVideoPath: repSource?.locator,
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
    seriesList.sort((a, b) {
      final aTime = a.lastWatchedAt ?? a.addedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bTime = b.lastWatchedAt ?? b.addedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final cmp = bTime.compareTo(aTime);
      return cmp != 0 ? cmp : a.canonicalId.compareTo(b.canonicalId);
    });

    _continueItems = List<WorkspaceContinueCardModel>.unmodifiable(
      continueList.map((e) => e.card),
    );
    _libraryItems = List<WorkspaceSeriesCardModel>.unmodifiable(seriesList);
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

    _paletteSeries = List<WorkspaceCommandPaletteSeries>.unmodifiable([
      for (final s in _libraryItems)
        WorkspaceCommandPaletteSeries(
          canonicalId: s.canonicalId,
          title: s.title,
          subtitle: s.librarySubtitle,
          badge: s.protocols.isEmpty
              ? null
              : s.protocols.map((p) => p.shortLabel).join(' / '),
        ),
    ]);
    _paletteSources = List<WorkspaceCommandPaletteSource>.unmodifiable([
      for (final ep in _endpointModels)
        WorkspaceCommandPaletteSource(
          endpointId: ep.endpoint.endpointId,
          displayName: ep.endpoint.displayName,
          subtitle: '${ep.effectiveProtocol.displayLabel} · ${ep.seriesCount} 部',
          badge: ep.availability.displayLabel,
        ),
    ]);

    _publishBridgeState();
    notifyListeners();

    if (_drawerOpen && _drawerSeriesId != null) {
      unawaited(_reloadDrawerModel(_drawerSeriesId!));
    }
  }

  List<WorkspaceHeroItem> _buildHeroItems(
    List<WorkspaceContinueCardModel> continueCards,
    List<WorkspaceSeriesCardModel> libraryCards,
  ) {
    final seen = <String>{};
    final items = <WorkspaceHeroItem>[];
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
          landscapeBackdropFile: s.fallbackThumbnailFile,
          posterOrThumbFile: s.posterFile,
          switcherThumbFile: s.fallbackThumbnailFile ?? s.posterFile,
          gradientPlaceholder: s.gradientPlaceholder,
        ),
      );
    }

    for (final c in continueCards) {
      final s = byId[c.seriesCanonicalId];
      if (s != null) addFromSeries(s);
    }
    for (final s in libraryCards) {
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
    final repo = await _controller.workspaceLibrary.ensureRepository();
    if (repo == null || _disposed) return;

    final episodes = (await _controller.workspaceLibrary
        .episodesForResolvedSeries(seriesCanonicalId))
      ..sort((a, b) {
        final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
        return season != 0
            ? season
            : (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
      });
    if (_disposed || !_drawerOpen || _drawerSeriesId != seriesCanonicalId) {
      return;
    }

    final model = await repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      final allSeries = await view.series();
      final series = allSeries
          .where((s) => s.canonicalId == resolvedId)
          .firstOrNull;
      if (series == null) return null;

      final allSources = await view.sourceItems();
      final seriesSources = [
        for (final item in allSources)
          if (engine.resolve(item) == resolvedId) item,
      ];
      final facts = seriesSources.isEmpty
          ? const <SourceItemKey, SourceItemFacts>{}
          : await view.factsForKeys(seriesSources.map((s) => s.key));
      final endpoints = await view.endpoints();
      final endpointMap = {for (final ep in endpoints) ep.endpointId: ep};
      final disabledEndpoints = {
        for (final ep in endpoints)
          if (!ep.enabled) ep.endpointId,
      };

      final isMovie =
          episodes.length == 1 &&
          episodes.single.episodeNumber == null &&
          episodes.single.episodeKey.startsWith('movie-');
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
      final pref = await view.resolvedPreference(resolvedId) ??
          const SeriesPreference();
      final manualBindings = await view.manualBangumiBindings();
      final seriesBindings = await view.seriesBindings();
      final episodeBindings = await view.episodeBindings();

      final manualBinding = _findManualBinding(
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
                  summaryLabel: _formatSourceOptionSummary(
                    facts[s.key],
                    endpointMap[s.endpointId] != null
                        ? _effectiveProtocol(endpointMap[s.endpointId]!)
                        : MediaSourceProtocol.localDirectory,
                  ),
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
        SeriesPlaybackState.unwatched => '从第 1 集播放',
        SeriesPlaybackState.unavailable => '暂不可播',
      };

      final posterFile = _resolvedPosters[resolvedId];
      final thumbnailFile = _resolvedThumbnails[resolvedId];
      return WorkspaceDrawerModel(
        seriesCanonicalId: resolvedId,
        title: series.displayTitle,
        subtitle: isMovie
            ? '电影'
            : '共 ${episodes.length} 集',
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
    });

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
    if (direct != null) return direct;
    String? folderKey;
    String? fallbackLocator;
    for (final s in sources) {
      if (s.kind == MediaSourceKind.localFile && s.locator != null) {
        fallbackLocator ??= s.locator;
        folderKey ??= LocalWatchHistoryStore.seriesFolderKeyFor(s.locator!);
      }
    }
    final keys = ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: folderKey,
      normalizedSeriesTitle: series.displayTitle,
      fallbackLocatorKey: fallbackLocator,
    );
    for (final key in keys) {
      final hit = bindings[key];
      if (hit != null) return hit;
    }
    return null;
  }

  Future<String> _resolveBangumiScopeKey(String seriesCanonicalId) async {
    final sources = _sourcesBySeriesId[seriesCanonicalId] ?? const [];
    for (final s in sources) {
      if (s.kind == MediaSourceKind.localFile && s.locator != null) {
        final folder = LocalWatchHistoryStore.seriesFolderKeyFor(s.locator!);
        final built = ManualBangumiSeriesBinding.buildScopeKey(
          seriesFolderKey: folder,
          normalizedSeriesTitle: _seriesById[seriesCanonicalId]?.displayTitle,
          fallbackLocatorKey: s.locator,
        );
        if (built.isNotEmpty) return built;
      }
    }
    return 'series:$seriesCanonicalId';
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

  void _maybeScheduleCoverResolution({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    ManualBangumiSeriesBinding? manualBinding,
    LibraryEpisodeRecord? representativeEpisode,
    String? representativeLocalVideoPath,
  }) {
    if (_disposed) return;
    _schedulePosterResolution(
      series: series,
      sources: sources,
      manualBinding: manualBinding,
      localVideoPath: representativeLocalVideoPath,
    );
    _scheduleFrameResolution(
      series: series,
      sources: sources,
      representativeEpisode: representativeEpisode,
      representativeLocalVideoPath: representativeLocalVideoPath,
    );
  }

  void _schedulePosterResolution({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    ManualBangumiSeriesBinding? manualBinding,
    String? localVideoPath,
  }) {
    final rootId = series.canonicalId;
    if (_disposed ||
        _resolvedPosters.containsKey(rootId) ||
        !_posterResolutionInFlight.add(rootId)) {
      return;
    }
    final resolver = _controller.workspaceLibrary.getCoverResolver(
      libmpvPath: _controller.runtimeConfig.resolveLibmpvPath(),
    );
    final allowRemote = _effectiveAllowRemoteCoverFetch;
    final cachedHint = _findCachedBangumiHint(series: series, sources: sources);
    final historyManual = _findManualBinding(
      _controller.historyStore.manualBangumiBindings,
      series: series,
      sources: sources,
    );
    final effectiveManual = manualBinding ?? historyManual;
    final rawSeriesCover = series.coverUri?.trim();
    final manualCoverUri =
        (rawSeriesCover != null && rawSeriesCover.isNotEmpty)
            ? rawSeriesCover
            : effectiveManual?.bangumiCoverUrl;
    final knownBangumiId =
        effectiveManual?.bangumiSubjectId ??
        int.tryParse(series.externalIds['bangumi'] ?? '') ??
        cachedHint.bangumiId;

    unawaited(
      _resolveSeriesPoster(
        series: series,
        sources: sources,
        resolver: resolver,
        manualCoverUri: manualCoverUri,
        cachedPosterUrl: cachedHint.coverUrl,
        knownBangumiId: knownBangumiId,
        localVideoPath: localVideoPath,
        allowRemoteFetch: allowRemote,
      ).whenComplete(() {
        _posterResolutionInFlight.remove(rootId);
      }),
    );
  }

  Future<void> _resolveSeriesPoster({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    required LibraryCoverResolver resolver,
    required String? manualCoverUri,
    required String? cachedPosterUrl,
    required int? knownBangumiId,
    required String? localVideoPath,
    required bool allowRemoteFetch,
  }) async {
    if (_disposed) return;
    final rootId = series.canonicalId;

    // 1. Zero-network check: local file, persisted URL disk hit, or cached bgm_*
    //    from HomeShelfCoverCoordinator / DisplayInfoCoordinator / HistoryStore.
    final diskHit = await resolver.resolvePoster(
      LibraryCoverRequest(
        seriesCanonicalId: rootId,
        seriesTitle: series.displayTitle,
        manualCoverUri: manualCoverUri,
        remotePosterUrl: cachedPosterUrl,
        allowRemoteFetch: false,
        allowFrameExtraction: false,
      ),
    );
    if (_disposed) return;
    if (diskHit.file != null) {
      String? patchedUri;
      String? patchedBangumiId;
      if ((series.coverUri == null || series.coverUri!.trim().isEmpty) &&
          diskHit.uri != null &&
          MediaDisplayInfo.normalizeCoverUrl(diskHit.uri) != null) {
        patchedUri = diskHit.uri;
        patchedBangumiId = knownBangumiId?.toString();
        await _persistAllowlistedSeriesCover(
          seriesCanonicalId: rootId,
          coverUri: patchedUri,
          bangumiId: patchedBangumiId,
        );
      }
      if (_disposed) return;
      _resolvedPosters[rootId] = diskHit.file!;
      _applyResolvedSeriesMedia(
        rootId,
        patchedCoverUri: patchedUri,
        patchedBangumiId: patchedBangumiId,
      );
      return;
    }

    if (!allowRemoteFetch) return;
    final hasKnownCoverUrl =
        (manualCoverUri != null && manualCoverUri.isNotEmpty) ||
        (cachedPosterUrl != null && cachedPosterUrl.isNotEmpty);
    if (!hasKnownCoverUrl && _bangumiMatchAttempted.contains(rootId)) {
      return;
    }

    await _enqueueRemoteCoverJob(() async {
      if (_disposed || _resolvedPosters.containsKey(rootId)) return;

      // 2a. Download already-known manual/server/cached cover URL.
      if (hasKnownCoverUrl) {
        final fetched = await resolver.resolvePoster(
          LibraryCoverRequest(
            seriesCanonicalId: rootId,
            seriesTitle: series.displayTitle,
            manualCoverUri: manualCoverUri,
            remotePosterUrl: cachedPosterUrl,
            allowRemoteFetch: true,
            allowFrameExtraction: false,
          ),
        );
        if (_disposed) return;
        if (fetched.file != null) {
          String? patchedUri;
          String? patchedBangumiId;
          if ((series.coverUri == null || series.coverUri!.trim().isEmpty) &&
              fetched.uri != null &&
              MediaDisplayInfo.normalizeCoverUrl(fetched.uri) != null) {
            patchedUri = fetched.uri;
            patchedBangumiId = knownBangumiId?.toString();
            await _persistAllowlistedSeriesCover(
              seriesCanonicalId: rootId,
              coverUri: patchedUri,
              bangumiId: patchedBangumiId,
            );
          }
          if (_disposed) return;
          _resolvedPosters[rootId] = fetched.file!;
          _applyResolvedSeriesMedia(
            rootId,
            patchedCoverUri: patchedUri,
            patchedBangumiId: patchedBangumiId,
          );
          return;
        }
      }

      // 2b. Background Bangumi lookup/match (bounded <= 2, session negative dedup).
      if (_bangumiMatchAttempted.contains(rootId)) return;
      _bangumiMatchAttempted.add(rootId);
      if (!_controller.canInspectRecentBangumi) return;

      String? matchedCoverUrl;
      int? matchedSubjectId = knownBangumiId;

      if (knownBangumiId != null && knownBangumiId > 0) {
        final lookup = await _withCoverAbort(
          (abort) => _controller.lookupRecentBangumiSubject(
            knownBangumiId,
            abortTrigger: abort.future,
          ),
        );
        if (_disposed) return;
        final subject = lookup?.subject;
        if (subject != null) {
          final url = MediaDisplayInfo.normalizeCoverUrl(subject.coverUrl);
          if (url != null) {
            matchedCoverUrl = url;
            matchedSubjectId = subject.id;
          }
        }
      }

      if (matchedCoverUrl == null) {
        final matched = await _resolveBangumiPosterViaMatcher(
          series: series,
          sources: sources,
          localVideoPath: localVideoPath,
        );
        if (_disposed) return;
        if (matched != null) {
          matchedCoverUrl = matched.coverUrl;
          matchedSubjectId = matched.bangumiId ?? matchedSubjectId;
        }
      }

      if (matchedCoverUrl == null || _disposed) return;

      final downloaded = await resolver.resolvePoster(
        LibraryCoverRequest(
          seriesCanonicalId: rootId,
          seriesTitle: series.displayTitle,
          remotePosterUrl: matchedCoverUrl,
          allowRemoteFetch: true,
          allowFrameExtraction: false,
        ),
      );
      if (_disposed || downloaded.file == null) return;

      final bangumiIdStr = matchedSubjectId?.toString();
      await _persistAllowlistedSeriesCover(
        seriesCanonicalId: rootId,
        coverUri: matchedCoverUrl,
        bangumiId: bangumiIdStr,
      );
      if (_disposed) return;
      _resolvedPosters[rootId] = downloaded.file!;
      _applyResolvedSeriesMedia(
        rootId,
        patchedCoverUri: matchedCoverUrl,
        patchedBangumiId: bangumiIdStr,
      );
    });
  }

  void _scheduleFrameResolution({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    LibraryEpisodeRecord? representativeEpisode,
    String? representativeLocalVideoPath,
  }) {
    final rootId = series.canonicalId;
    final frameTargetKey =
        '${representativeEpisode?.episodeKey ?? ''}\n${representativeLocalVideoPath ?? ''}';
    if (_disposed ||
        (_resolvedThumbnails.containsKey(rootId) &&
            _resolvedThumbnailKeys[rootId] == frameTargetKey) ||
        !_frameResolutionInFlight.add(rootId)) {
      return;
    }

    final resolver = _controller.workspaceLibrary.getCoverResolver(
      libmpvPath: _controller.runtimeConfig.resolveLibmpvPath(),
    );
    final allowExtract = _effectiveAllowFrameExtraction;
    final mediaDuration =
        representativeEpisode != null && representativeEpisode.durationMs > 0
            ? Duration(milliseconds: representativeEpisode.durationMs)
            : null;

    unawaited(
      _resolveSeriesFrame(
        rootId: rootId,
        seriesTitle: series.displayTitle,
        sources: sources,
        resolver: resolver,
        representativeEpisodeKey: representativeEpisode?.episodeKey,
        representativeLocalVideoPath: representativeLocalVideoPath,
        mediaDuration: mediaDuration,
        frameTargetKey: frameTargetKey,
        allowFrameExtraction: allowExtract,
      ).whenComplete(() {
        _frameResolutionInFlight.remove(rootId);
      }),
    );
  }

  Future<void> _resolveSeriesFrame({
    required String rootId,
    required String seriesTitle,
    required List<SourceItemRef> sources,
    required LibraryCoverResolver resolver,
    required String? representativeEpisodeKey,
    required String? representativeLocalVideoPath,
    required Duration? mediaDuration,
    required String frameTargetKey,
    required bool allowFrameExtraction,
  }) async {
    if (_disposed) return;

    // 1. Reuse any existing 16:9 playback capture in RecentThumbCache.
    final cachedEntryThumb = await _lookupCachedHistoryFrame(
      thumbCache: resolver.thumbCache,
      rootId: rootId,
      sources: sources,
      representativeEpisodeKey: representativeEpisodeKey,
      representativeLocalVideoPath: representativeLocalVideoPath,
    );
    if (_disposed) return;
    if (cachedEntryThumb != null) {
      _resolvedThumbnails[rootId] = cachedEntryThumb;
      _resolvedThumbnailKeys[rootId] = frameTargetKey;
      _applyResolvedSeriesMedia(rootId);
      return;
    }

    if (representativeLocalVideoPath == null ||
        representativeLocalVideoPath.trim().isEmpty) {
      return;
    }

    // 2. Check frameKey on disk or extract non-black frame offscreen.
    final resolved = await resolver.resolveFrameThumbnail(
      LibraryCoverRequest(
        seriesCanonicalId: rootId,
        seriesTitle: seriesTitle,
        localVideoPath: representativeLocalVideoPath,
        mediaDuration: mediaDuration,
        allowRemoteFetch: false,
        allowFrameExtraction: allowFrameExtraction,
      ),
    );
    if (_disposed || resolved.file == null) return;
    _resolvedThumbnails[rootId] = resolved.file!;
    _resolvedThumbnailKeys[rootId] = frameTargetKey;
    _applyResolvedSeriesMedia(rootId);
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
          (representativeEpisodeKey != null &&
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
      if (file != null) return file;
    }
    return null;
  }

  ({String? coverUrl, int? bangumiId}) _findCachedBangumiHint({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
  }) {
    final displayMap = _controller.displayInfoListenable.value;
    final normalizedLocators = <String>{};
    final folderKeys = <String>{};
    final episodeKeys = <String>{};

    for (final s in sources) {
      if (s.episodeKey != null && s.episodeKey!.isNotEmpty) {
        episodeKeys.add(s.episodeKey!);
      }
      final loc = s.locator?.trim();
      if (loc != null && loc.isNotEmpty) {
        normalizedLocators.add(_normalizeTitleLocator(loc));
        if (s.kind == MediaSourceKind.localFile) {
          final folder = LocalWatchHistoryStore.seriesFolderKeyFor(loc);
          if (folder != null && folder.isNotEmpty) folderKeys.add(folder);
        }
        final dispKey = _controller.displayIdentityKeyFor(loc);
        final info = displayMap[dispKey] ?? displayMap[_normalizeTitleLocator(loc)];
        final url = MediaDisplayInfo.normalizeCoverUrl(info?.coverUrl);
        if (url != null) {
          return (coverUrl: url, bangumiId: info?.bangumiSubjectId);
        }
      }
    }
    for (final epKey in episodeKeys) {
      final info = displayMap[epKey];
      final url = MediaDisplayInfo.normalizeCoverUrl(info?.coverUrl);
      if (url != null) {
        return (coverUrl: url, bangumiId: info?.bangumiSubjectId);
      }
    }

    for (final entry in _controller.historyStore.entries) {
      final url = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
      if (url == null) continue;
      final entryLoc = _normalizeTitleLocator(entry.locator);
      final entryFolder = LocalWatchHistoryStore.seriesFolderKeyFor(entry.locator);
      if (entry.seriesKey == series.canonicalId ||
          normalizedLocators.contains(entryLoc) ||
          (entryFolder != null && folderKeys.contains(entryFolder)) ||
          episodeKeys.contains(entry.episodeKey)) {
        return (coverUrl: url, bangumiId: entry.bangumiSubjectId);
      }
    }
    return const (coverUrl: null, bangumiId: null);
  }

  Future<({String coverUrl, int? bangumiId})?> _resolveBangumiPosterViaMatcher({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    String? localVideoPath,
  }) async {
    final probes = <String>[];
    final seenQueries = <String>{};

    void addProbe(String raw, {required bool isPath}) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return;
      final claims = MediaTitleSanitizer.parseFilename(trimmed);
      if (isPath && claims.isSpecialOrExtra) return;
      final sanitized = MediaTitleSanitizer.sanitizeForNetworkQuery(
        claims.cleanSeriesTitle,
      );
      if (sanitized.runes.length < 2) return;
      if (seenQueries.add(sanitized.toLowerCase())) {
        probes.add(trimmed);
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

    for (final probe in probes) {
      if (_disposed) return null;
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
      if (_disposed || info == null) continue;
      if (info.source != DisplayTitleSource.bangumiMatched) continue;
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
      if (coverUrl != null) {
        return (coverUrl: coverUrl, bangumiId: info.bangumiSubjectId);
      }
    }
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

  Future<void> _enqueueRemoteCoverJob(Future<void> Function() job) {
    final completer = Completer<void>();
    Future<void> wrapped() async {
      try {
        if (!_disposed) await job();
      } catch (_) {
        // Cover backfill failures degrade silently to frame/gradient fallback.
      } finally {
        if (!completer.isCompleted) completer.complete();
      }
    }

    if (_activeRemoteCoverJobs < _maxConcurrentRemoteCoverJobs) {
      _startRemoteCoverJob(wrapped);
    } else {
      _pendingRemoteCoverJobs.add(wrapped);
    }
    return completer.future;
  }

  void _startRemoteCoverJob(Future<void> Function() job) {
    _activeRemoteCoverJobs++;
    unawaited(
      job().whenComplete(() {
        _activeRemoteCoverJobs--;
        while (!_disposed &&
            _activeRemoteCoverJobs < _maxConcurrentRemoteCoverJobs &&
            _pendingRemoteCoverJobs.isNotEmpty) {
          final next = _pendingRemoteCoverJobs.removeFirst();
          _startRemoteCoverJob(next);
        }
      }),
    );
  }

  Future<void> _persistAllowlistedSeriesCover({
    required String seriesCanonicalId,
    String? coverUri,
    String? bangumiId,
  }) async {
    if (_disposed) return;
    final repo = await _controller.workspaceLibrary.ensureRepository();
    if (repo == null || _disposed) return;
    if (repo is SqliteLibraryRepository) {
      await repo.patchSeriesCoverAndIdentity(
        canonicalId: seriesCanonicalId,
        coverUri: coverUri,
        bangumiId: bangumiId,
      );
      return;
    }
    await repo.catalogTransaction((tx) async {
      final all = await tx.series();
      final current =
          all.where((s) => s.canonicalId == seriesCanonicalId).firstOrNull;
      if (current == null) return;
      final currentCover = current.coverUri?.trim();
      final nextCover =
          (currentCover == null || currentCover.isEmpty)
              ? coverUri
              : current.coverUri;
      final nextExternal = Map<String, String>.of(current.externalIds);
      if (bangumiId != null &&
          bangumiId.isNotEmpty &&
          (nextExternal['bangumi']?.trim().isEmpty ?? true)) {
        nextExternal['bangumi'] = bangumiId;
      }
      if (nextCover == current.coverUri &&
          nextExternal['bangumi'] == current.externalIds['bangumi']) {
        return;
      }
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: current.canonicalId,
          displayTitle: current.displayTitle,
          originalTitle: current.originalTitle,
          coverUri: nextCover,
          externalIds: nextExternal,
          createdAt: current.createdAt,
          updatedAt: DateTime.now().toUtc(),
        ),
      );
    });
  }

  void _applyResolvedSeriesMedia(
    String rootId, {
    String? patchedCoverUri,
    String? patchedBangumiId,
  }) {
    if (_disposed) return;
    final existingSeries = _seriesById[rootId];
    if (existingSeries != null &&
        (patchedCoverUri != null || patchedBangumiId != null)) {
      final nextIds = Map<String, String>.of(existingSeries.externalIds);
      if (patchedBangumiId != null &&
          patchedBangumiId.isNotEmpty &&
          (nextIds['bangumi']?.trim().isEmpty ?? true)) {
        nextIds['bangumi'] = patchedBangumiId;
      }
      final currentCover = existingSeries.coverUri?.trim();
      final nextCover =
          (currentCover == null || currentCover.isEmpty)
              ? (patchedCoverUri ?? existingSeries.coverUri)
              : existingSeries.coverUri;
      _seriesById[rootId] = LibrarySeriesRecord(
        canonicalId: existingSeries.canonicalId,
        displayTitle: existingSeries.displayTitle,
        originalTitle: existingSeries.originalTitle,
        coverUri: nextCover,
        externalIds: nextIds,
        createdAt: existingSeries.createdAt,
        updatedAt: DateTime.now().toUtc(),
      );
    }

    final posterFile = _resolvedPosters[rootId];
    final thumbnailFile = _resolvedThumbnails[rootId];

    WorkspaceSeriesCardModel updateSeriesCard(WorkspaceSeriesCardModel card) =>
        card.canonicalId != rootId
            ? card
            : WorkspaceSeriesCardModel(
                canonicalId: card.canonicalId,
                title: card.title,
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
      _libraryItems = List<WorkspaceSeriesCardModel>.unmodifiable(nextLibrary);
    }

    var continueChanged = false;
    final nextContinue = <WorkspaceContinueCardModel>[];
    for (final card in _continueItems) {
      if (card.seriesCanonicalId == rootId) {
        continueChanged = true;
        nextContinue.add(
          WorkspaceContinueCardModel(
            seriesCanonicalId: card.seriesCanonicalId,
            title: card.title,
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

    if (_drawerOpen &&
        _drawerSeriesId == rootId &&
        _drawerModel != null &&
        _drawerModel!.seriesCanonicalId == rootId) {
      final dm = _drawerModel!;
      final nextStatus =
          (patchedBangumiId != null &&
                  dm.matchStatus == WorkspaceMatchStatus.unmatched)
              ? WorkspaceMatchStatus.matched
              : dm.matchStatus;
      final nextBangumiLabel =
          (patchedBangumiId != null &&
                  dm.matchStatus == WorkspaceMatchStatus.unmatched)
              ? '已匹配 Bangumi · #$patchedBangumiId'
              : dm.bangumiLabel;
      _drawerModel = WorkspaceDrawerModel(
        seriesCanonicalId: dm.seriesCanonicalId,
        title: dm.title,
        subtitle: dm.subtitle,
        primaryActionLabel: dm.primaryActionLabel,
        primaryAction: dm.primaryAction,
        posterFile: posterFile ?? dm.posterFile,
        fallbackThumbnailFile: thumbnailFile ?? dm.fallbackThumbnailFile,
        gradientPlaceholder: dm.gradientPlaceholder,
        matchStatus: nextStatus,
        bangumiLabel: nextBangumiLabel,
        danmakuSummary: dm.danmakuSummary,
        preference: dm.preference,
        availableQualitySlots: dm.availableQualitySlots,
        availableAudioLanguages: dm.availableAudioLanguages,
        availableSubtitleLanguages: dm.availableSubtitleLanguages,
        episodes: dm.episodes,
        availableSources: dm.availableSources,
        selectedSourceKey: dm.selectedSourceKey,
        canRevertMerge: dm.canRevertMerge,
      );
      changed = true;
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
