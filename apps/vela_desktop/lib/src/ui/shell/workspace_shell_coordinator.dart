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
import '../../app/stream_discovery/history_titles.dart';
import '../../quality/network_settings.dart';
import '../../media/bangumi_data_fallback_client.dart';
import '../../app/stream_session_binding.dart';
import '../../app/vela_player_controller.dart';
import '../../media/bangumi_discovery_cache.dart';
import '../../media/bangumi_search_client.dart';
import '../../media/local_file_media_source_provider.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../../media/local_library/local_media_classifier.dart';
import '../../media/recent_thumb_cache.dart';
import '../../media/remote/common/remote_credentials.dart';
import '../../app/workspace_library_coordinator.dart';
import '../../config/versioned_file_store.dart';
import '../../storage/sqlite_library_repository.dart';
import '../../testing/vela_test_bridge.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_overlay_transition.dart';
import '../vela_toast.dart';
import '../workspace/stream_rule_binding.dart';
import '../workspace/stream_source_snapshot_binding.dart';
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
    this.onlineDiscoveryHeroLoader,
    this.discoveryCache,
    this.offlineData,
    this.clock,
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
  final Future<List<BangumiSubjectCandidate>> Function()?
      onlineDiscoveryHeroLoader;
  final BangumiDiscoveryCache? discoveryCache;
  final BangumiDataFallbackClient? offlineData;
  StreamHistoryTitles? _historyTitles;
  Map<int, BangumiSubjectCandidate> _onlineSubjects = const {};

  Future<void> _restoreTitles() async {
    final resolver = _historyTitles ??= StreamHistoryTitles(
      _controller.historyStore,
      discovery: discoveryCache ?? BangumiDiscoveryCache.instance,
      offline: offlineData ?? BangumiDataFallbackClient.shared,
      client: _controller.streamPlaybackSession.streamSubjectClient,
    );
    final result = await resolver.restore(
      favorites: _streamFavorites,
      library: _catalog?.allSeries ?? const [],
      onRecovered: (subject) {
        final data = _catalog;
        if (!_disposed && data != null && identical(_historyTitles, resolver)) {
          _onlineSubjects = Map.unmodifiable({..._onlineSubjects, subject.id: subject});
          _applyCatalogData(data);
        }
      },
    );
    if (!_disposed && identical(_historyTitles, resolver)) {
      _onlineSubjects = result;
    }
  }

  String? _entryTitle(RecentWatchEntry entry) {
    final store = _controller.historyStore;
    return streamWorkTitle(store.getManualTitle(entry.episodeKey)) ??
        streamWorkTitle(store.findManualBangumiBindingForEntry(entry)?.displayTitle) ??
        entry.seriesTitle;
  }

  final DateTime Function()? clock;

  bool get _effectiveAllowRemoteCoverFetch =>
      allowRemoteCoverFetch ??
      !Platform.environment.containsKey('FLUTTER_TEST');
  bool get _effectiveAllowFrameExtraction =>
      allowFrameExtraction ??
      !Platform.environment.containsKey('FLUTTER_TEST');

  static const int _maxConcurrentRemoteCoverJobs = 4;
  final _lastMissKeys = <String, ({String seriesCanonicalId, String queryFingerprint})>{};
  final _retryCounts = <String, int>{};
  final _retryTimers = <String, Timer>{};

  void _retryLater(String id) {
    if (_disposed || _retryTimers.containsKey(id) || (_retryCounts[id] ?? 0) >= 2) return;
    final count = _retryCounts[id] = (_retryCounts[id] ?? 0) + 1;
    _retryTimers[id] = Timer(Duration(seconds: 25 * count), () {
      _retryTimers.remove(id);
      if (_disposed || !_targets.containsKey(id)) return;
      _attempted.remove(id);
      markSeriesVisible([id]);
    });
  }

  late VelaPlayerController _controller;
  late AppearanceStore _appearanceStore;

  late WorkspaceTab _activeTab;
  bool _userSelectedTab = false;
  WorkspaceSourcesSegment? _userSelectedSourcesSegment;
  bool _hasOnlineStreamRules = false;
  List<StreamFavorite> _streamFavorites = const <StreamFavorite>[];
  List<WorkspaceHeroItem> _onlineHeroItems = const <WorkspaceHeroItem>[];
  bool _onlineHeroLoadStarted = false;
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
  ValueChanged<BangumiSubjectCandidate>? onOpenDiscoverySubject;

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
  final _episodePreviews = <String>{};
  final Map<String, File> _resolvedPosters = <String, File>{};
  final Map<String, File> _resolvedThumbnails = <String, File>{};
  final _targets = <String, ({
    ManualBangumiSeriesBinding? manual, LibraryEpisodeRecord? episode, String? path,
  })>{};
  final _landscapes = <String, File>{};
  final _heroPosters = <String, File>{};
  final _heroFrames = <String, File>{};
  final _matchedAliases = <String, List<String>>{};
  final Map<String, String> _backfilledLocalCoverUrls = <String, String>{};
  final Set<String> _localCoverBackfillAttempted = <String>{};
  final List<({String canonicalId, String title})> _localCoverBackfillQueue =
      <({String canonicalId, String title})>[];
  int _activeLocalCoverBackfills = 0;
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
  WorkspaceSourcesSegment get activeSourcesSegment {
    final selected = _userSelectedSourcesSegment;
    if (selected != null) return selected;
    if (_endpointCount > 0 && !_hasOnlineStreamRules) {
      return WorkspaceSourcesSegment.local;
    }
    return WorkspaceSourcesSegment.online;
  }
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
    _appearanceStore.preferencesListenable.addListener(_scheduleScenes);
    _controller.workspaceLibrary.activityListenable.addListener(_onActivity);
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
    if (_disposed) return;
    unawaited(_refreshOnlineStreamRulesPresence());
    unawaited(_loadOnlineHeroFallback());
  }

  Future<void> _refreshOnlineStreamRulesPresence() async {
    if (_disposed) return;
    final lib = _controller.library;
    if (lib == null) return;
    try {
      final binding = StreamSourceSnapshotBinding(
        repositoryResolver: lib.resolveRepository,
        clock: clock,
      );
      final raw = await binding.readRuleSnapshot();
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

  Future<void> _loadOnlineHeroFallback() async {
    if (_disposed || _onlineHeroLoadStarted) return;
    _onlineHeroLoadStarted = true;
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (_disposed || !network.canRequestBangumi) return;
    final revision = network.revision;
    final policy = BangumiDiscoveryCache.sourcePolicyHash();
    final now = (clock ?? DateTime.now)();
    final injected = onlineDiscoveryHeroLoader;
    if (injected != null) {
      try {
        final subjects = await injected();
        if (!_disposed && network.revision == revision && subjects.isNotEmpty) {
          _applyOnlineHeroSubjects(subjects, now);
        }
      } catch (_) {}
      return;
    }
    final cache = discoveryCache ?? BangumiDiscoveryCache.instance;
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final key = 'season:${now.year}-$quarter:20:0';
    try {
      final cached = await cache.readSubjectPage(key, policy: policy);
      if (_disposed || revision != network.revision) return;
      if (cached != null && cached.value.items.isNotEmpty) {
        _applyOnlineHeroSubjects(cached.value.items, now);
        if (!cached.isExpiredAt(now)) return;
      }
    } catch (_) {}
    if (!_effectiveAllowRemoteCoverFetch) return;
    final client = HttpBangumiSearchClient();
    try {
      final store = BangumiDiscoveryStore(
        client: client,
        diskCache: cache,
        clock: clock,
      );
      final refresh = await store.refreshCurrentSeason(
        limit: 20,
        offset: 0,
        now: now,
      );
      if (_disposed || revision != network.revision) return;
      final items =
          (refresh.attemptedValue ?? refresh.snapshot?.value)?.items ??
          const <BangumiSubjectCandidate>[];
      if (items.isNotEmpty) {
        _applyOnlineHeroSubjects(items, now);
      }
    } catch (_) {
      // Online hero fallback is always fail-open; empty state remains intact.
    } finally {
      client.close();
    }
  }

  void _applyOnlineHeroSubjects(
    List<BangumiSubjectCandidate> subjects,
    DateTime now,
  ) {
    (discoveryCache ?? BangumiDiscoveryCache.instance).rememberSubjects(subjects);
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final seasonName = switch (quarter) {
      1 => '冬',
      2 => '春',
      3 => '夏',
      _ => '秋',
    };
    final seasonLabel = '${now.year} 年 $seasonName季新番';
    final built = <WorkspaceHeroItem>[];
    final seenIds = <int>{};
    for (final subject in subjects) {
      if (subject.id <= 0 || !seenIds.add(subject.id)) continue;
      final title = streamSubjectTitle(subject);
      if (title == null) continue;
      final statusParts = <String>[
        seasonLabel,
        if (subject.episodeCount != null && subject.episodeCount! > 0)
          '共 ${subject.episodeCount} 集'
        else
          '当季热播',
      ];
      built.add(
        WorkspaceHeroItem(
          seriesCanonicalId: 'bangumi:${subject.id}',
          title: title,
          statusText: statusParts.join(' · '),
          primaryButtonLabel: '查看与播放',
          remoteCoverUrl: subject.coverUrl,
          discoverySubject: subject,
          isOnlineOnly: true,
          gradientPlaceholder: CoverGradientSpec.fromTitle(
            title,
            fallbackKey: 'bangumi:${subject.id}',
          ),
        ),
      );
      if (built.length >= 4) break;
    }
    _onlineHeroItems = List<WorkspaceHeroItem>.unmodifiable(built);
    final nextHero = _buildHeroItems(_continueItems, _libraryItems);
    if (!identical(nextHero, _heroItems)) {
      _heroItems = nextHero;
      if (_selectedHeroIndex >= _heroItems.length) {
        _selectedHeroIndex = 0;
      }
      notifyListeners();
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
      _controller.workspaceLibrary.activityListenable.removeListener(_onActivity);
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
      _historyTitles?.dispose();
      _historyTitles = null;
      _onlineSubjects = const {};
      _controller = controller;
      _controller.workspaceLibrary.activityListenable.addListener(_onActivity);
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
    if (!identical(_appearanceStore, appearanceStore)) {
      _appearanceStore.preferencesListenable.removeListener(_scheduleScenes);
      _appearanceStore = appearanceStore;
      if (_attached) _appearanceStore.preferencesListenable.addListener(_scheduleScenes);
    }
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
        final sources = _sourcesBySeriesId[root] ?? const <SourceItemRef>[];
        final card = _libraryItems.where((s) => s.canonicalId == root).firstOrNull;
        if (card == null) return;
        data.episodesByResolvedSeries[root] = merged;
        final next = SeriesPlaybackActionResolver.resolve(
          resolvedSeriesId: root, episodes: episodes, sources: sources, isMovie: card.isMovie,
          selection: SourceSelectionPolicy(identity: engine, facts: data.facts,
            disabledEndpoints: {for (final e in data.endpoints) if (!e.enabled) e.endpointId}));
        final dates = episodes.map((e) => e.lastWatchedAt).whereType<DateTime>().toList()..sort();
        final rep = _pickRepresentativeLocalSource(sources: sources,
            representativeEpisode: next.episode, preferredCandidate: next.candidates.firstOrNull);
        final target = _targets[root];
        if (target != null && rep?.locator != target.path) {
          if (_episodePreviews.contains(root)) {
            _forgetMedia(root);
          } else {
            _running.remove(root);
            _attempted.remove(root);
          }
          _targets[root] = (manual: target.manual, episode: next.episode, path: rep?.locator);
          _heroFrames.remove(root);
          _sceneAttempts.remove(root);
        }
        _selectedHeroIndex = 0;
        _applyResolvedSeriesMedia(root, activity: next, watched: dates.lastOrNull);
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

  void selectSourcesSegment(WorkspaceSourcesSegment segment) {
    if (_userSelectedSourcesSegment == segment && activeSourcesSegment == segment) {
      return;
    }
    _userSelectedSourcesSegment = segment;
    notifyListeners();
  }

  void setHasOnlineStreamRules(bool value) {
    if (_hasOnlineStreamRules == value) return;
    _hasOnlineStreamRules = value;
    if (_userSelectedSourcesSegment == null) {
      notifyListeners();
    }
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
    _userSelectedSourcesSegment = WorkspaceSourcesSegment.local;
    selectTab(WorkspaceTab.sources);
  }

  /// Legacy local entries are joined by exact path only. Ambiguous paths
  /// remain independent. No guesses by title, no mutation of resume state.
  Future<List<({String title, String detail, DateTime at, VoidCallback open})>>
      historyRows() async {
    final result = <String, ({String title, String detail, DateTime at, VoidCallback open})>{};
    final library = _controller.workspaceLibrary;
    final openedAt = await library.openedSnapshot();
    final paths = <String, Set<LogicalEpisodeKey>>{};
    if (_catalog == null) await refresh();
    if (_controller.recentWatch.any((e) => e.streamSubjectId != null && e.seriesTitle == null)) {
      await _restoreTitles();
    }
    final data = _catalog;
    final legacy = _controller.recentWatch;
    final exact = <LogicalEpisodeKey, RecentWatchEntry>{};
    final names = {for (final card in _libraryItems) card.canonicalId: card.title};
    for (final entry in _sourcesBySeriesId.entries) {
      for (final source in entry.value) {
        if (source.kind != MediaSourceKind.localFile || source.locator == null ||
            source.episodeKey == null || !LogicalEpisodeKey.isValid(entry.key, source.episodeKey!)) {
          continue;
        }
        (paths[_normalizeTitleLocator(source.locator!)] ??= {}).add(
            LogicalEpisodeKey(entry.key, source.episodeKey!));
      }
    }
    for (final item in legacy) {
      if (isStreamRecentLocator(item.locator)) {
        final parsed = parseStreamRecentLocator(item.locator);
        if (parsed == null || parsed.episodeKey != item.episodeKey) continue;
        final id = item.streamSubjectId;
        final subject = _onlineSubjects[id];
        final title = _entryTitle(item) ?? (subject == null ? null : streamSubjectTitle(subject)) ??
            (id != null ? 'Bangumi #$id' : parsed.seriesId);
        final number = item.episodeNumber;
        final detail = [
          if (number != null && number > 0 && (number != 1 || subject?.episodeCount != 1))
            '第 $number 集',
          if (item.episodeTitle.isNotEmpty && item.episodeTitle != title) item.episodeTitle,
          if (item.duration > Duration.zero) '${(item.progress * 100).round()}%',
        ].join(' · ');
        result[item.locator] = (title: title, detail: detail, at: item.lastOpenedAt,
          open: () => unawaited(_controller.openRecentEntry(item)));
        continue;
      }
      final path = _normalizeTitleLocator(item.locator);
      final key = paths[path]?.singleOrNull;
      if (key != null) {
        exact.putIfAbsent(key, () => item);
      } else if (p.isAbsolute(item.locator)) {
        result[path] = (title: item.bangumiChineseTitle ?? item.displayTitle,
          detail: '本地视频', at: item.lastOpenedAt,
          open: () => unawaited(_controller.openRecentEntry(item)));
      }
    }
    if (data != null) {
      for (final entry in data.episodesByResolvedSeries.entries) {
        for (final ep in entry.value) {
          if (!LogicalEpisodeKey.isValid(entry.key, ep.episodeKey)) continue;
          final key = LogicalEpisodeKey(entry.key, ep.episodeKey);
          final old = exact[key];
          final dates = [ep.lastWatchedAt, old?.lastOpenedAt, openedAt(key)]
              .whereType<DateTime>().toList()..sort();
          if (dates.isEmpty) continue;
          final n = ep.episodeNumber;
          final season = ep.seasonNumber;
          final detail = n == null ? ep.title :
              '${season == null ? '' : '第 $season 季 · '}第 $n 集';
          result['${entry.key.length}:${entry.key}${ep.episodeKey}'] = (
            title: names[entry.key] ?? ep.title, detail: detail, at: dates.last,
            open: () => unawaited(_controller.openLogicalEpisode(key,
              legacyBookmark: ep.lastWatchedAt == null && old != null && old.lastPosition > Duration.zero
                ? (positionMs: old.lastPosition.inMilliseconds, at: old.lastOpenedAt) : null)));
        }
      }
    }
    return result.values.toList()..sort((a,b) => b.at.compareTo(a.at));
  }

  Future<void> showHistory(BuildContext context) async {
    final rows = await historyRows();
    if (_disposed || !context.mounted) return;
    final play = await showDialog<VoidCallback>(context: context, builder: (ctx) {
      final tokens = VelaAppearanceScope.of(context);
      return Dialog(backgroundColor: tokens.surfaceColor, child: SizedBox(
        width: 510, height: 550, child: Column(children: [
          ListTile(leading: Icon(Icons.history_rounded, color: tokens.accentColor),
            title: const Text('观看历史', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
            trailing: IconButton(tooltip: '关闭', onPressed: () => Navigator.pop(ctx),
              icon: const Icon(Icons.close, color: Colors.white70))),
          Divider(height: 1, color: tokens.hairlineBorderColor),
          Expanded(child: rows.isEmpty
              ? const Center(child: Text('暂无观看历史', style: controlCenterSecondaryText))
              : ListView.builder(itemCount: rows.length, itemBuilder: (_, i) {
                  final row = rows[i];
                  final t = row.at.toLocal();
                  String pad(int n) => n.toString().padLeft(2, '0');
                  return ListTile(
                    leading: const Icon(Icons.play_circle_outline, color: Colors.white60),
                    title: Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: controlCenterSettingLabel),
                    subtitle: Text(row.detail, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: controlCenterSecondaryText),
                    trailing: Text('${t.year}-${pad(t.month)}-${pad(t.day)}  ${pad(t.hour)}:${pad(t.minute)}',
                        style: controlCenterSecondaryText),
                    onTap: () => Navigator.pop(ctx, row.open));
                })),
        ])));
    });
    if (!_disposed && context.mounted) play?.call();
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
      _drawerSelectedSourceKey,
      episodeKey: model.primaryAction.episode?.episodeKey,
    );
    if (model.primaryAction.kind == SeriesPlaybackActionKind.play &&
        model.primaryAction.episode != null) {
      final ep = model.primaryAction.episode!;
      final res = await _controller.openLogicalEpisode(
        LogicalEpisodeKey(model.seriesCanonicalId, ep.episodeKey),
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
    SourceItemKey? version,
  }) async {
    final seriesId = _drawerSeriesId;
    if (_disposed || seriesId == null) return;
    final preferred = _resolvePreferredSourceRef(
      seriesId, version ?? _drawerSelectedSourceKey, episodeKey: episode.episodeKey,
    );
    if (version != null && preferred?.key != version) {
      _controller.pushToast('该版本已不可用，请重新选择');
      return;
    }
    if (version != null && preferred != null &&
        _controller.multiSourcePlayback.activeLogicalEpisode ==
            LogicalEpisodeKey(seriesId, episode.episodeKey)) {
      final result = await _controller.switchEpisodeSource(preferred);
      if (result.succeeded) closeDrawer();
      return;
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
      final ref = _resolvePreferredSourceRef(seriesId, sourceKey, episodeKey: activeEp.episodeKey);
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
    final oldKey = _lastMissKeys.remove(seriesCanonicalId);
    if (oldKey != null) await _controller.workspaceLibrary.negativeCache.forget(oldKey);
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
    final credentialRef = existing != null && !isLocal && !hasCredInput &&
        matchesCredentialScope(existing, draft.protocol, baseUri)
        ? existing.credentialRef : null;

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
      if (!_disposed && summary.succeeded && (summary.relinked > 0 || summary.review > 0)) {
        _controller.pushToast(
          '扫描完成，已恢复 ${summary.relinked} 个文件的关联',
          subtitle: summary.review > 0
              ? '${summary.review} 个文件需核对剧集和时间轴，请在选集中确认版本'
              : null,
        );
      }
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
    await _controller.workspaceLibrary.loadRecentOpens();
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
    var streamFavorites = const <StreamFavorite>[];
    if (repo is SqliteLibraryRepository) {
      try {
        streamFavorites = await repo.listStreamFavorites(limit: 500);
      } catch (_) {
        streamFavorites = const <StreamFavorite>[];
      }
    }
    if (_disposed || rev != _refreshRevision) return;
    _streamFavorites = streamFavorites;
    _catalog = data;
    await _restoreTitles();
    if (_disposed || rev != _refreshRevision) return;
    _lastRefreshSnapshotCount = snapshots;
    _applyCatalogData(data);
    _lastRefreshElapsed = timer.elapsed;
  }

  final _serialFolders = <String>{};
  bool _isMediaRoot(String dir) => p.dirname(dir) == dir ||
      RegExp(r'^(?:动漫|番剧|电影|动画|动画电影|anime|movies|tv shows|videos)$', caseSensitive: false)
        .hasMatch(p.basename(dir)) ||
      _endpointsById.values.any((e) => e.baseUri.scheme == 'file' &&
          p.equals(e.baseUri.toFilePath(), dir));

  WorkspaceMediaType _category(LibrarySeriesRecord series, bool film, bool extras) {
    final sources = _sourcesBySeriesId[series.canonicalId] ?? [];
    final paths = sources.where((s) => s.kind == MediaSourceKind.localFile &&
        !(s.episodeKey ?? '').startsWith('sp')).map((s) => s.locator).whereType<String>();
    var related = false;
    if (film && paths.isNotEmpty) {
      var dir = p.dirname(paths.first);
      for (var i = 0; i < 4 && !_isMediaRoot(dir); i++) {
        if (_serialFolders.contains(p.normalize(dir).toLowerCase()) &&
            p.basename(dir) != series.displayTitle) {
          related = true;
          break;
        }
        dir = p.dirname(dir);
      }
    }
    return WorkspaceMediaType.classify(series.displayTitle, paths,
      film: film, onlyExtras: extras, related: related,
      animationMatch: series.externalIds.containsKey('bangumi'),
      filmSet: !film && paths.length > 1 && series.coverUri != null &&
          !series.externalIds.containsKey('bangumi') &&
          series.externalIds.containsKey('_vela_auto_bangumi_v1'));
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

    // An animation film under an existing TV series folder has a franchise
    // link. The same broad media root alone is never evidence of a link.
    _serialFolders.clear();
    for (final entry in sourcesByRoot.entries) {
      if ((data.episodesByResolvedSeries[entry.key] ?? []).where((e) =>
          (e.episodeNumber ?? 0) > 0).take(2).length < 2) { continue; }
      for (final source in entry.value) {
        if (source.kind != MediaSourceKind.localFile || source.locator == null) continue;
        var dir = p.dirname(source.locator!);
        for (var depth = 0; depth < 4; depth++) {
          if (_isMediaRoot(dir)) break;
          _serialFolders.add(p.normalize(dir).toLowerCase());
          dir = p.dirname(dir);
        }
      }
    }
    final historyBindings = _controller.historyStore.manualBangumiBindings;
    final selection = SourceSelectionPolicy(
      identity: engine,
      facts: data.facts,
      disabledEndpoints: disabledEndpoints,
    );
    final previous = Map.of(_targets);
    _targets.clear();
    _attempted.clear();
    for (final entry in rootRecords.entries) {
      final rootId = entry.key;
      final series = entry.value;
      final sources = sourcesByRoot[rootId] ?? const <SourceItemRef>[];
      if (sources.isEmpty &&
          series.externalIds[WorkspaceLibraryCoordinator.splitTargetKey] == '1') {
        continue;
      }
      final episodes = _controller.workspaceLibrary.resumeProjection(
          data.episodesByResolvedSeries[rootId] ?? const <LibraryEpisodeRecord>[]);
      final isMovie = SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series.displayTitle,
      );

      final action = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: rootId,
        episodes: episodes,
        sources: sources,
        isMovie: isMovie,
        selection: selection,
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
      final seasons = episodes.where((e) => !e.episodeKey.startsWith('sp'))
          .map((e) => e.seasonNumber).whereType<int>().where((n) => n > 0).toSet();
      final shelfName = manualBinding == null
          ? WorkspaceMediaType.seriesName(series.displayTitle, seasons.length) : series.displayTitle;
      final bgmSubjectId =
          manualBinding?.bangumiSubjectId ??
          int.tryParse(series.externalIds['bangumi']?.trim() ?? '');
      final resolvedRemoteCoverUrl = _resolveLocalRemoteCoverUrl(
        canonicalId: rootId,
        bgmSubjectId: bgmSubjectId,
        manualCoverUrl: manualBinding?.bangumiCoverUrl,
        seriesCoverUri: series.coverUri,
      );
      final localDiscoverySubject =
          bgmSubjectId != null && bgmSubjectId > 0
          ? BangumiSubjectCandidate(
              id: bgmSubjectId,
              name: (manualBinding?.bangumiOriginalTitle ?? series.originalTitle ?? shelfName).trim(),
              nameCn: (manualBinding?.bangumiChineseTitle ?? shelfName).trim(),
              coverUrl: resolvedRemoteCoverUrl ??
                  manualBinding?.bangumiCoverUrl ??
                  series.coverUri,
              episodeCount: featureCount == 0 ? episodes.length : featureCount,
            )
          : null;
      final card = WorkspaceSeriesCardModel(
        seasonCount: seasons.length,
        mediaType: _category(series, isMovie, episodes.isNotEmpty && featureCount == 0),
        originalTitle: series.originalTitle,
        alternateTitles: names,
        isPureSpecialOnly: episodes.isNotEmpty && featureCount == 0,
        matchStatus: manualBinding != null ? WorkspaceMatchStatus.manual :
            (series.externalIds['bangumi']?.isNotEmpty == true
                ? WorkspaceMatchStatus.matched : WorkspaceMatchStatus.unmatched),
        hasCover: resolvedRemoteCoverUrl != null ||
            (manualBinding?.bangumiCoverUrl ?? series.coverUri)?.trim().isNotEmpty == true,
        canonicalId: rootId,
        title: shelfName,
        episodeCount: featureCount == 0 ? episodes.length : featureCount,
        isMovie: isMovie,
        action: action,
        protocols: protocols,
        posterFile: posterFile,
        remoteCoverUrl: resolvedRemoteCoverUrl,
        discoverySubject: localDiscoverySubject,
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
            title: shelfName,
            action: action,
            posterFile: posterFile,
            remoteCoverUrl: resolvedRemoteCoverUrl,
            discoverySubject: localDiscoverySubject,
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

    _mergeOnlineEntries(
      rootRecords: rootRecords,
      manualBindings: data.manualBindings,
      historyBindings: historyBindings,
      seriesList: seriesList,
      continueList: continueList,
    );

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
    _scheduleChapterGroups(data.allSourceItems);
    _scheduleLandingItems();
    _scheduleLocalCoverBackfill(_libraryItems);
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

  static String _bangumiSubjectLargeCoverUrl(int subjectId) =>
      '${VelaNetworkSettingsStore.instance.value.effectiveBangumiBaseUrl}/v0/subjects/$subjectId/image?type=large';

  static bool _isHttpCoverUrl(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    return uri != null && (uri.scheme == 'https' || uri.scheme == 'http') && uri.host.isNotEmpty;
  }

  String? _resolveLocalRemoteCoverUrl({
    required String canonicalId,
    required int? bgmSubjectId,
    required String? manualCoverUrl,
    required String? seriesCoverUri,
  }) {
    for (final candidate in <String?>[
      manualCoverUrl,
      seriesCoverUri,
      _backfilledLocalCoverUrls[canonicalId],
    ]) {
      if (_isHttpCoverUrl(candidate)) return candidate!.trim();
    }
    if (bgmSubjectId != null && bgmSubjectId > 0) {
      return _bangumiSubjectLargeCoverUrl(bgmSubjectId);
    }
    return null;
  }

  void _scheduleLocalCoverBackfill(List<WorkspaceSeriesCardModel> cards) {
    if (_disposed || !_effectiveAllowRemoteCoverFetch) return;
    for (final card in cards) {
      if (card.isOnlineOnly ||
          card.posterFile != null ||
          (card.remoteCoverUrl?.trim().isNotEmpty ?? false)) {
        continue;
      }
      final title = card.title.trim();
      if (title.isEmpty) continue;
      if (!_localCoverBackfillAttempted.add(card.canonicalId)) continue;
      _localCoverBackfillQueue.add((canonicalId: card.canonicalId, title: title));
    }
    _pumpLocalCoverBackfillQueue();
  }

  void _pumpLocalCoverBackfillQueue() {
    if (_disposed || !_effectiveAllowRemoteCoverFetch) return;
    while (_activeLocalCoverBackfills < 2 && _localCoverBackfillQueue.isNotEmpty) {
      final job = _localCoverBackfillQueue.removeAt(0);
      _activeLocalCoverBackfills++;
      unawaited(_runLocalCoverBackfillJob(job));
    }
  }

  Future<void> _runLocalCoverBackfillJob(
    ({String canonicalId, String title}) job,
  ) async {
    final abort = Completer<void>();
    _activeCoverAborts.add(abort);
    final client = HttpBangumiSearchClient();
    try {
      final results = await client.searchAnime(
        job.title,
        abortTrigger: abort.future,
      );
      if (_disposed || results.isEmpty) return;
      String? coverUrl;
      for (final candidate in results) {
        if (_isHttpCoverUrl(candidate.coverUrl)) {
          coverUrl = candidate.coverUrl!.trim();
          break;
        }
        if (candidate.id > 0) {
          coverUrl = _bangumiSubjectLargeCoverUrl(candidate.id);
          break;
        }
      }
      if (coverUrl == null) return;
      _backfilledLocalCoverUrls[job.canonicalId] = coverUrl;
      // Search results are artwork hints only. Only a confirmed binding
      // may change where clicking the card navigates.
      _applyBackfilledLocalCover(job.canonicalId, coverUrl);
    } catch (_) {
      // Fail-open: keep gradient placeholder when offline or unmatched.
    } finally {
      client.close();
      _activeCoverAborts.remove(abort);
      _activeLocalCoverBackfills = (_activeLocalCoverBackfills - 1).clamp(0, 2);
      if (!_disposed) {
        _pumpLocalCoverBackfillQueue();
      }
    }
  }

  void _applyBackfilledLocalCover(
    String canonicalId,
    String coverUrl,
  ) {
    if (_disposed) return;
    var changed = false;
    final updatedLibrary = <WorkspaceSeriesCardModel>[];
    for (final card in _libraryItems) {
      if (card.canonicalId == canonicalId &&
          card.posterFile == null &&
          (card.remoteCoverUrl?.trim().isEmpty ?? true)) {
        changed = true;
        updatedLibrary.add(
          WorkspaceSeriesCardModel(
            canonicalId: card.canonicalId,
            title: card.title,
            episodeCount: card.episodeCount,
            action: card.action,
            originalTitle: card.originalTitle,
            alternateTitles: card.alternateTitles,
            isPureSpecialOnly: card.isPureSpecialOnly,
            matchStatus: card.matchStatus,
            hasCover: true,
            isMovie: card.isMovie,
            seasonCount: card.seasonCount,
            mediaType: card.mediaType,
            movieYearOrDuration: card.movieYearOrDuration,
            protocols: card.protocols,
            posterFile: card.posterFile,
            remoteCoverUrl: coverUrl,
            discoverySubject: card.discoverySubject,
            isOnlineOnly: card.isOnlineOnly,
            fallbackThumbnailFile: card.fallbackThumbnailFile,
            gradientPlaceholder: card.gradientPlaceholder,
            originalResolutionLabel: card.originalResolutionLabel,
            enhancementStatusLabel: card.enhancementStatusLabel,
            lastWatchedAt: card.lastWatchedAt,
            addedAt: card.addedAt,
          ),
        );
      } else {
        updatedLibrary.add(card);
      }
    }
    final updatedContinue = <WorkspaceContinueCardModel>[];
    for (final card in _continueItems) {
      if (card.seriesCanonicalId == canonicalId &&
          card.posterFile == null &&
          (card.remoteCoverUrl?.trim().isEmpty ?? true)) {
        changed = true;
        updatedContinue.add(
          WorkspaceContinueCardModel(
            seriesCanonicalId: card.seriesCanonicalId,
            title: card.title,
            action: card.action,
            thumbnailFile: card.thumbnailFile,
            posterFile: card.posterFile,
            remoteCoverUrl: coverUrl,
            discoverySubject: card.discoverySubject,
            isOnlineOnly: card.isOnlineOnly,
            gradientPlaceholder: card.gradientPlaceholder,
            originalResolutionLabel: card.originalResolutionLabel,
            enhancementStatusLabel: card.enhancementStatusLabel,
            sourceLabel: card.sourceLabel,
          ),
        );
      } else {
        updatedContinue.add(card);
      }
    }
    if (!changed) return;
    _libraryItems = List<WorkspaceSeriesCardModel>.unmodifiable(updatedLibrary);
    _continueItems = List<WorkspaceContinueCardModel>.unmodifiable(updatedContinue);
    _heroItems = _buildHeroItems(_continueItems, _libraryItems);
    notifyListeners();
  }

  static String _normalizeOnlineTitleKey(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-_·:：!！?？,，.。/\\()（）\[\]【】「」『』]+'), '');

  void _mergeOnlineEntries({
    required Map<String, LibrarySeriesRecord> rootRecords,
    required Map<String, ManualBangumiSeriesBinding> manualBindings,
    required Map<String, ManualBangumiSeriesBinding> historyBindings,
    required List<WorkspaceSeriesCardModel> seriesList,
    required List<({WorkspaceContinueCardModel card, DateTime? watchedAt})>
    continueList,
  }) {
    if (_streamFavorites.isEmpty &&
        !_controller.recentWatch.any(
          (e) => e.locator.startsWith(kStreamRecentLocatorPrefix),
        )) {
      return;
    }

    // Build local deduplication indices (prefer local when local files exist).
    final localBangumiIds = <int>{};
    final localTitleKeys = <String>{};
    for (final series in rootRecords.values) {
      final bgmRaw = series.externalIds['bangumi'];
      final bgmId = bgmRaw != null ? int.tryParse(bgmRaw.trim()) : null;
      if (bgmId != null && bgmId > 0) {
        localBangumiIds.add(bgmId);
        continue;
      }
      final titleKey = _normalizeOnlineTitleKey(series.displayTitle);
      if (titleKey.isNotEmpty) localTitleKeys.add(titleKey);
      final origKey = _normalizeOnlineTitleKey(series.originalTitle ?? '');
      if (origKey.isNotEmpty) localTitleKeys.add(origKey);
    }
    for (final binding in <ManualBangumiSeriesBinding>[
      ...manualBindings.values,
      ...historyBindings.values,
    ]) {
      if (binding.bangumiSubjectId > 0) {
        localBangumiIds.add(binding.bangumiSubjectId);
      }
    }
    for (final card in seriesList) {
      if (card.discoverySubject != null) continue;
      for (final title in card.searchTitles) {
        final key = _normalizeOnlineTitleKey(title);
        if (key.isNotEmpty) localTitleKeys.add(key);
      }
    }

    // 1. Index online favorites by canonical key (`bangumi:<id>`).
    final favByKey = <String, ({StreamFavorite fav, BangumiSubjectCandidate subject})>{};
    for (final fav in _streamFavorites) {
      final subject = streamFavoriteSubject(fav);
      if (subject == null) continue;
      favByKey['bangumi:${subject.id}'] = (fav: fav, subject: subject);
    }

    // 2. Index latest online watch progress (`vela-stream://...`) by canonical key.
    final recentByKey = <String, RecentWatchEntry>{};
    for (final entry in _controller.recentWatch) {
      if (!entry.locator.startsWith(kStreamRecentLocatorPrefix)) continue;
      final parsed = parseStreamRecentLocator(entry.locator);
      if (parsed == null || parsed.episodeKey != entry.episodeKey) continue;
      // Legacy opaque chapters can display their own stored name, but
      // cannot donate a title or authorize automatic repairs.
      final legacyId = streamWorkSubjectId(parsed.seriesId);
      final id = entry.streamSubjectId ??
          (!parsed.episodeKey.startsWith('bangumi:') && entry.bangumiSubjectId == legacyId
              ? legacyId : null);
      final key = id == null ? 'stream:${parsed.seriesId}' : 'bangumi:$id';
      final prev = recentByKey[key];
      if (prev == null || entry.lastOpenedAt.isAfter(prev.lastOpenedAt)) {
        recentByKey[key] = entry;
      }
    }

    final allKeys = <String>{...favByKey.keys, ...recentByKey.keys};
    for (final key in allKeys) {
      final favPair = favByKey[key];
      final recent = recentByKey[key];
      final subjectId = streamWorkSubjectId(key);
      final resolved = _onlineSubjects[subjectId] ?? favPair?.subject;
      final title = (recent == null ? null : _entryTitle(recent)) ??
          (resolved == null ? null : streamSubjectTitle(resolved));
      final rawTitle = title ?? (subjectId == null ? key : 'Bangumi #$subjectId');

      // Deduplicate against local library (local always wins).
      if (subjectId != null && localBangumiIds.contains(subjectId)) continue;
      final normTitle = _normalizeOnlineTitleKey(rawTitle);
      if (recent == null && normTitle.isNotEmpty && localTitleKeys.contains(normTitle)) continue;
      if (recent == null && favPair != null) {
        final origNorm = _normalizeOnlineTitleKey(favPair.subject.name);
        if (origNorm.isNotEmpty && localTitleKeys.contains(origNorm)) continue;
      }

      final rawCoverUrl =
          resolved?.coverUrl?.trim() ??
          recent?.bangumiCoverUrl?.trim();
      final coverUrl = VelaNetworkSettingsStore.instance.allowedCover((rawCoverUrl != null && rawCoverUrl.isNotEmpty)
          ? rawCoverUrl
          : (subjectId != null && subjectId > 0 ? _bangumiSubjectLargeCoverUrl(subjectId) : null));
      final candidate = BangumiSubjectCandidate(
        id: subjectId ?? 0,
        name: streamWorkTitle(resolved?.name) ?? title ?? '',
        nameCn: title ?? '',
        coverUrl: coverUrl,
        aliases: resolved?.aliases.map(streamWorkTitle).whereType<String>().toList() ?? const [],
        episodeCount: resolved?.episodeCount,
        score: resolved?.score, rank: resolved?.rank,
      );

      double? progress;
      String? actionLabel;
      if (recent != null) {
        if (recent.duration.inMilliseconds > 0 &&
            recent.lastPosition.inMilliseconds > 0) {
          progress = (recent.lastPosition.inMilliseconds /
                  recent.duration.inMilliseconds)
              .clamp(0.0, 1.0);
        }
        final epNum = recent.episodeNumber;
        actionLabel = epNum != null && epNum > 0
            ? '继续观看 第 $epNum 集'
            : '继续观看';
      }

      final action = SeriesPlaybackAction.online(
        state: recent != null
            ? SeriesPlaybackState.watching
            : SeriesPlaybackState.unwatched,
        label: actionLabel,
        progress: progress,
        startPositionMs: recent?.lastPosition.inMilliseconds ?? 0,
      );
      final gradient = CoverGradientSpec.fromTitle(
        rawTitle,
        fallbackKey: key,
      );

      seriesList.add(
        WorkspaceSeriesCardModel(
          canonicalId: key,
          title: rawTitle,
          originalTitle: candidate.name,
          alternateTitles: candidate.aliases,
          episodeCount: candidate.episodeCount ?? 0,
          action: action,
          remoteCoverUrl: coverUrl,
          discoverySubject: candidate,
          isOnlineOnly: true,
          matchStatus: subjectId != null && subjectId > 0
              ? WorkspaceMatchStatus.matched
              : WorkspaceMatchStatus.unmatched,
          gradientPlaceholder: gradient,
          lastWatchedAt: recent?.lastOpenedAt,
          addedAt: favPair?.fav.createdAt ?? recent?.lastOpenedAt,
        ),
      );

      if (recent != null) {
        continueList.add((
          card: WorkspaceContinueCardModel(
            seriesCanonicalId: key,
            title: rawTitle,
            action: action,
            remoteCoverUrl: coverUrl,
            discoverySubject: candidate,
            isOnlineOnly: true,
            gradientPlaceholder: gradient,
            sourceLabel: '在线',
          ),
          watchedAt: recent.lastOpenedAt,
        ));
      }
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
        _heroFrames.containsKey(id) ? 2 : _heroPosters.containsKey(id) ? 1 : 0;
    final byId = {for (final s in libraryCards) s.canonicalId: s};

    void addFromSeries(WorkspaceSeriesCardModel s) {
      if (!seen.add(s.canonicalId) || items.length >= 4) return;
      final buttonLabel = s.isOnlineOnly
          ? (s.action.state == SeriesPlaybackState.watching ? '继续观看' : '查看与播放')
          : switch (s.action.state) {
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
          remoteCoverUrl: s.remoteCoverUrl,
          discoverySubject: s.discoverySubject,
          isOnlineOnly: s.isOnlineOnly,
          switcherThumbFile: [
            _landscapes[s.canonicalId], _heroFrames[s.canonicalId],
            _heroPosters[s.canonicalId], s.posterFile, s.fallbackThumbnailFile,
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
    if (items.isNotEmpty) {
      return List<WorkspaceHeroItem>.unmodifiable(items);
    }
    return _onlineHeroItems;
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
        ConnectionStatus.authFailed || ConnectionStatus.forbidden =>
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
      final episodes = [..._controller.workspaceLibrary.resumeProjection(
          data.episodesByResolvedSeries[resolvedId] ?? const <LibraryEpisodeRecord>[])]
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

      final sourcesByEpisode = <String, List<SourceItemRef>>{};
      for (final source in seriesSources) {
        if (source.episodeKey case final key?) {
          (sourcesByEpisode[key] ??= []).add(source);
        }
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
              sourcesByEpisode[ep.episodeKey] ?? const [],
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
              for (final s in sourcesByEpisode[ep.episodeKey] ?? const <SourceItemRef>[])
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
        title: _libraryItems.firstWhere((s) => s.canonicalId == resolvedId).title,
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
    if (model != null) {
      final subject = _libraryItems
          .firstWhere((s) => s.canonicalId == model.seriesCanonicalId)
          .discoverySubject;
      if (subject != null) {
        WorkspaceSeriesDrawer.detailActions[model] =
            () => onOpenDiscoverySubject?.call(subject);
      }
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
    SourceItemKey? selectedKey, {
    required String? episodeKey,
  }) {
    if (selectedKey == null || episodeKey == null) return null;
    final sources = _sourcesBySeriesId[seriesCanonicalId] ?? const [];
    final sameEndpoint = sources.where((s) => s.episodeKey == episodeKey &&
        s.endpointId == selectedKey.endpointId);
    // An endpoint is only an unambiguous preference if it has one edition.
    return sameEndpoint.where((s) => s.key == selectedKey).firstOrNull ??
        sameEndpoint.singleOrNull;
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
    _retryTimers.remove(id)?.cancel();
    _retryCounts.remove(id);
    _running.remove(id);
    _pendingRemoteCoverJobs.remove(id);
    _attempted.remove(id);
    _episodePreviews.remove(id);
    _resolvedPosters.remove(id);
    _resolvedThumbnails.remove(id);
    _sceneAttempts.remove(id);
    _heroFrames.remove(id);
    _heroPosters.remove(id);
    _landscapes.remove(id);
    _matchedAliases.remove(id);
  }

  void _cancelRetries() {
    for (final t in _retryTimers.values) { t.cancel(); }
    _retryTimers.clear();
    _retryCounts.clear();
    _lastMissKeys.clear();
  }

  void _invalidateMedia() {
    _cancelRetries();
    for (final abort in _activeCoverAborts.toList()) {
      if (!abort.isCompleted) abort.complete();
    }
    _pendingRemoteCoverJobs.clear();
    _backgroundMatches = null;
    _running.clear();
    _attempted.clear();
    _targets.clear();
    _episodePreviews.clear();
    _resolvedPosters.clear();
    _resolvedThumbnails.clear();
    _sceneAttempts.clear();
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
    _chapterTried.clear();
    _rematchLocal = true;
    _dismissedWarning = null;
    _controller.displayInfoCoordinator.onManualBangumiBindingChanged();
  }

  final _chapterPending = <String>{};
  final _chapterTried = <String>{};

  void _scheduleChapterGroups(Iterable<SourceItemRef> items) {
    final library = _controller.workspaceLibrary;
    final repo = library.currentRepository;
    if (!_effectiveAllowRemoteCoverFetch || !_controller.canInspectRecentBangumi ||
        repo is! ChapterGroupMaintenance ||
        _controller.multiSourcePlayback.activeLogicalEpisode != null) { return; }
    for (final group in LocalMediaClassifier.chapterGroups(items)) {
      final refs = group.arcs.values.expand((list) => list);
      final ids = refs.map((s) => s.seriesCanonicalId!).toSet();
      final generation = _matchGeneration;
      bool valid() => !_disposed && !_resetting && generation == library.matchGeneration &&
          _controller.multiSourcePlayback.activeLogicalEpisode == null &&
          ids.every((id) => _targets.containsKey(id) && _targets[id]?.manual == null &&
              _seriesById[id]?.externalIds['bangumi'] == null);
      final attempt = '$generation:${refs.map((s) => s.providerItemId).join(',')}';
      if (!valid() || !_chapterTried.add(attempt)) continue;
      _chapterPending.addAll(ids);
      unawaited(() async {
        var merged = false;
        try {
          final candidates = await _withCoverAbort((a) =>
              _controller.searchBangumiAnime(group.title, abortTrigger: a.future));
          if (!valid() || candidates == null) return;
          final verified = <(BangumiSubjectCandidate, int, List<ChapterMove>)>[];
          for (final candidate in candidates) {
            final season = MediaTitleSanitizer.extractSeasonHint(candidate.nameCn) ??
                MediaTitleSanitizer.extractSeasonHint(candidate.name);
            if (season == null || (candidate.episodeCount != null &&
                candidate.episodeCount! < refs.where((s) => !s.episodeKey!.startsWith('sp_')).length) ||
                BangumiTitleMatcher.scoreCandidate(cleanQuery: group.title,
                  querySeasonNumber: season, candidate: candidate) < .9) { continue; }
            final episodes = await _withCoverAbort((a) => library.episodeTitles(candidate.id, a.future));
            if (!valid() || episodes == null || episodes.isEmpty) return;
            final moves = LocalMediaClassifier.mapChapters(group.arcs, episodes);
            if (moves != null) verified.add((candidate, season, moves));
          }
          if (verified.length != 1 || !valid()) return;
          final (subject, season, moves) = verified.single;
          merged = await (repo as ChapterGroupMaintenance).applyChapterGroup(
              moves: moves, season: season, valid: valid, subject: subject.id,
              title: subject.nameCn.isEmpty ? subject.name : subject.nameCn,
              original: subject.name, poster: subject.coverUrl);
          if (merged && !_disposed) {
            await refresh();
            markSeriesVisible(_seriesById.values.where((s) =>
                s.canonicalId.startsWith('local_series_arc_') &&
                s.externalIds['bangumi'] == '${subject.id}').map((s) => s.canonicalId));
          }
        } on HttpException {
          // Keep the donors unbound until the next refresh can check the episode list.
          _chapterTried.remove(attempt);
        } catch (_) {
          // Concurrent edits leave the original cards intact.
        } finally {
          _chapterPending.removeAll(ids);
          if (!merged && valid() && _chapterTried.contains(attempt)) markSeriesVisible(ids);
          _drainMediaJobs();
        }
      }());
    }
  }

  final _sceneAttempts = <String>{};
  bool _sceneBusy = false;

  // A single low priority decoder, separate from the four cover jobs.
  void resumeHomeMedia() {
    // Playback can supply a poster after the shelf already chose a frame.
    final cache = _controller.workspaceLibrary.thumbCache;
    _attempted.removeWhere((id) {
      final target = _targets[id];
      final path = target?.path;
      if (path == null || target?.manual != null || _resolvedPosters.containsKey(id)) return false;
      final entry = _controller.historyStore.findByLocator(path);
      return entry != null && cache.hasMatchedPoster(entry);
    });
    _scheduleLandingItems();
  }

  void _scheduleScenes() {
    if (_disposed || _resetting || _sceneBusy || !_effectiveAllowFrameExtraction ||
        _pendingRemoteCoverJobs.isNotEmpty ||
        _activeTab != WorkspaceTab.home || _controller.mediaVisible ||
        _appearanceStore.preferences.homeLayoutMode != HomeLayoutMode.cinemaFocus) { return; }
    for (final item in _heroItems) {
      final id = item.seriesCanonicalId;
      final target = _targets[id];
      final path = target?.path;
      if (path == null || _landscapes.containsKey(id) || _heroFrames.containsKey(id) ||
          !_attempted.contains(id) || _running.containsKey(id) || !_sceneAttempts.add(id)) { continue; }
      _sceneBusy = true;
      final resolver = _controller.workspaceLibrary.getCoverResolver(
        libmpvPath: _controller.runtimeConfig.resolveLibmpvPath());
      final episode = target?.episode;
      unawaited(() async {
        try {
          final result = await resolver.resolveHeroBackdropFrame(LibraryCoverRequest(
            seriesCanonicalId: id, seriesTitle: item.title, localVideoPath: path,
            mediaDuration: Duration(milliseconds: episode?.durationMs ?? 0),
            allowRemoteFetch: false, allowFrameExtraction: true));
          if (!_disposed && result.file != null && _targets[id]?.path == path &&
              !_landscapes.containsKey(id) && _sceneAttempts.contains(id)) {
            _heroFrames[id] = result.file!;
            _applyResolvedSeriesMedia(id);
          }
        } catch (_) {
          // Keep the poster when the decoder or media is unavailable.
        } finally {
          _sceneBusy = false;
          _scheduleScenes();
        }
      }());
      break;
    }
  }

  void _scheduleLandingItems() {
    _scheduleScenes();
    if (_activeTab == WorkspaceTab.home) {
      markSeriesVisible([
        for (final h in _heroItems) h.seriesCanonicalId,
        for (final c in _continueItems.take(7)) c.seriesCanonicalId,
        if (_libraryItems.firstOrNull?.lastWatchedAt != null) _libraryItems.first.canonicalId,
        for (final s in WorkspaceSeriesCardModel.recentAdditions(_libraryItems).take(14))
          s.canonicalId,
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
      _sceneBusy || _chapterPending.isNotEmpty || _activeRemoteCoverJobs > 0 || _pendingRemoteCoverJobs.isNotEmpty ||
      _backgroundMatches != null;

  void markSeriesVisible(Iterable<String> ids) {
    if (_disposed || _resetting) return;
    final visible = <String>{
      for (final id in ids)
        if (_targets.containsKey(id) && !_chapterPending.contains(id) && !_attempted.contains(id)) id,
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
        if (_attempted.contains(id) || _chapterPending.contains(id)) continue;
      } else {
        id = _pendingRemoteCoverJobs.first;
        _pendingRemoteCoverJobs.remove(id);
        if (_running.containsKey(id)) {
          // A background lookup became visible. Finish it before requesting
          // its artwork; starting a second lookup would race its metadata.
          _pendingRemoteCoverJobs.add(id);
          if (_pendingRemoteCoverJobs.every(_running.containsKey)) break;
          continue;
        }
        if (!_attempted.add(id)) continue;
      }
      if (!_targets.containsKey(id) || _running.containsKey(id)) continue;
      final token = Object();
      _running[id] = token;
      _activeRemoteCoverJobs++;
      unawaited(_resolveMedia(id, token, background: background).catchError((Object error) {
        if (error is HttpException && _running[id] == token) _retryLater(id);
      }).whenComplete(() {
        if (_running[id] == token) _running.remove(id);
        _activeRemoteCoverJobs--;
        _scheduleScenes();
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

    Future<void> publish(File file, {bool trusted = false, bool Function()? previewValid}) async {
      final type = await LibraryCoverResolver.classifyHeroArtwork(file, official: trusted);
      if (!valid()) return;
      if (previewValid != null) {
        if (!previewValid()) return;
        _episodePreviews.add(id);
      } else if (_episodePreviews.remove(id)) {
        _heroPosters.remove(id);
        _landscapes.remove(id);
      }
      _resolvedPosters[id] = file;
      if (type.landscape) _landscapes[id] = file;
      if (type.poster) _heroPosters[id] = file;
      if (type.landscape) _heroFrames.remove(id);
      _resolvedThumbnails.remove(id);
      _applyResolvedSeriesMedia(id);
    }

    if (!_resolvedPosters.containsKey(id) || _episodePreviews.contains(id) || _retryCounts.containsKey(id)) {
      final url = target.manual?.bangumiCoverUrl ?? series.coverUri;
      File? local;
      if (url == null && path != null && target.manual == null) {
        local = await resolver.siblingPoster(path);
        if (!valid()) return;
        if (local != null) await publish(local);
      }
      File? file;
      try {
        file = await _resolvePoster(series, sources, target.manual, path, resolver, valid,
          metadataOnly: local != null,
          onPreview: (f) => publish(f, trusted: true));
      } on HttpException {
        if (valid()) _retryLater(id);
      }
      if (!valid()) return;
      if (file != null) {
        await publish(file, trusted: p.basename(file.path).startsWith('bgm_'));
      } else if (local == null && _effectiveAllowRemoteCoverFetch &&
          (url ?? _seriesById[id]?.coverUri) != null) {
        _retryLater(id);
      }
    }
    if (!valid() || _heroPosters.containsKey(id) || _landscapes.containsKey(id)) return;
    // A verified episode poster is a preview only. It must not win over a
    // binding, poison the Bangumi metadata cache or stop later API retries.
    final current = _seriesById[id];
    if (path != null && !isStreamRecentLocator(path) && target.manual == null && current != null &&
        current.coverUri == null && !current.externalIds.containsKey('bangumi') &&
        !_resolvedPosters.containsKey(id)) {
      final history = _controller.historyStore;
      final previous = history.findByLocator(path);
      // A visible, newly scanned TV episode has no playback history yet.
      // Keep this preview request transient. Never invent a watched episode.
      final entry = previous ?? RecentWatchEntry(
        locator: path, displayTitle: series.displayTitle,
        episodeKey: episode?.episodeKey ?? 'series:$id', seriesKey: id,
        lastOpenedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        lastPosition: Duration.zero, duration: Duration.zero,
      );
      if (history.findManualBangumiBindingForEntry(entry) == null) {
        final poster = await library.thumbCache.matchedPoster(
          entry, online: _effectiveAllowRemoteCoverFetch,
          expectedSeason: episode?.seasonNumber,
          allowCatalog: _retryCounts.containsKey(id) &&
              sources.any((s) => s.kind == MediaSourceKind.localFile && s.locator == path),
        );
        if (!valid()) return;
        if (poster != null) {
          await publish(poster, previewValid: () {
            final now = history.findByLocator(path) ?? (previous == null ? entry : null);
            final row = _seriesById[id];
            return _targets[id]?.path == path && _targets[id]?.manual == null &&
                _targets[id]?.episode?.seasonNumber == episode?.seasonNumber &&
                row != null && row.coverUri == null && !row.externalIds.containsKey('bangumi') &&
                now != null && now.thumbnailSourceKey == entry.thumbnailSourceKey &&
                now.rejectedBangumiSubjectId == null &&
                now.bangumiSubjectId == null && now.bangumiCoverUrl == null &&
                history.findManualBangumiBindingForEntry(now) == null;
          });
          return;
        }
      }
    }
    if (!_resolvedPosters.containsKey(id) && !_resolvedThumbnails.containsKey(id)) {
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

    if (path == null || !valid()) return;
    if (!_resolvedThumbnails.containsKey(id) &&
        !_resolvedPosters.containsKey(id)) {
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
      if (isStreamRecentLocator(entry.locator)) continue;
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
      if (isStreamRecentLocator(entry.locator)) continue;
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
        if (isStreamRecentLocator(entry.locator)) continue;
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
    LibraryCoverResolver resolver, bool Function() valid, {bool metadataOnly = false,
      Future<void> Function(File)? onPreview}
  ) async {
    final id = series.canonicalId;
    final canFetch = _effectiveAllowRemoteCoverFetch;
    final claims = path == null ? null : MediaTitleSanitizer.parseFilename(path);
    final season = id.startsWith('local_series_arc_') ? _targets[id]?.episode?.seasonNumber :
        claims?.seasonNumber ?? _targets[id]?.episode?.seasonNumber;
    final previousSeason = MediaTitleSanitizer.extractSeasonHint(series.displayTitle) ??
        MediaTitleSanitizer.extractSeasonHint(series.originalTitle ?? '');
    final staleSeason = path != null && manual == null && season != null &&
        (previousSeason != null || !series.externalIds.containsKey('_vela_auto_bangumi_v1') ||
            sources.any((s) => s.episodeKey?.startsWith('s01e') == true)) &&
        !id.startsWith('local_series_arc_') &&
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
      final settings = VelaNetworkSettingsStore.instance.value;
      bool allowed(String raw) {
        final url = Uri.tryParse(raw);
        return url != null && settings.allowsBangumiUri(url);
      }

      if (uri != null && !allowed(uri)) uri = null;
      if (poster != null && !allowed(poster)) poster = null;
      if (uri != null && LibraryCoverResolver.posterVariants(uri).length > 1) {
        final variants = LibraryCoverResolver.posterVariants(uri);
        final original = await resolver.thumbCache.lookupUsableCover(
            deriveThumbnailCacheKey(variants.first), bangumi: true);
        if (original != null) return original;
        final old = await resolver.thumbCache.lookupUsableCover(
            deriveThumbnailCacheKey(uri), bangumi: true);
        if (old != null && valid()) {
          if (!canFetch || uri == variants.first) return old;
          await onPreview?.call(old);
        }
        if (!valid()) return null;
        poster = uri;
        uri = null;
      }
      final result = await resolver.resolvePoster(LibraryCoverRequest(
        seriesCanonicalId: id, seriesTitle: series.displayTitle,
        manualCoverUri: uri, remotePosterUrl: poster,
        allowRemoteFetch: canFetch, allowFrameExtraction: false,
      ));
      if (result.file != null && poster != null &&
          LibraryCoverResolver.posterVariants(poster).first != result.uri &&
          canFetch && valid()) { _retryLater(id); }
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

    if (!hasStem || ((known != null || series.externalIds.containsKey('_vela_auto_bangumi_v1'))
        && uri != null)) { return file; }
    final negative = _controller.workspaceLibrary.negativeCache;
    final key = (seriesCanonicalId: id,
        queryFingerprint: 'match-v4:$season:${series.displayTitle}:${series.originalTitle}:$path:$known');
    _lastMissKeys[id] = key;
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
      if (candidate == null && (file != null || lookup?.invalid == false)) {
        if (file == null) _retryLater(id);
        return file;
      }
    }
    // A film collection has no single episode identity. Its representative
    // poster may be cached without changing the title or assigning an ID.
    if (known == null && sources.length >= 2 && sources.length <= 10 &&
        sources.every((s) => s.kind == MediaSourceKind.localFile && s.locator != null)) {
      final cover = await _collectionCover(series, sources, valid);
      if (!valid()) return null;
      final repo = _controller.workspaceLibrary.currentRepository;
      if (cover != null && repo is LibraryM4Repository) {
        final saved = await repo.m4Transaction((tx) async {
          if (!valid() || !await tx.patchAutoMatchedSeriesMetadata(
              seriesCanonicalId: id, displayTitle: series.displayTitle,
              coverUri: cover, updatedAt: DateTime.now().toUtc())) { return null; }
          return (await tx.series()).where((s) => s.canonicalId == id).singleOrNull;
        });
        if (saved == null || !valid()) return null;
        _seriesById[id] = saved;
        _applyResolvedSeriesMedia(id);
        if (metadataOnly) return null;
        return fetch(null, cover);
      }
    }
    candidate ??= await _resolveBangumiPosterViaMatcher(
      series: series, sources: sources, localVideoPath: path, valid: valid,
      season: season,
      onMiss: () => negative.recordMiss(key),
    );
    if (candidate == null || !valid()) return file;
    await negative.forget(key);
    if (!valid()) return null;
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

  Future<String?> _collectionCover(LibrarySeriesRecord series,
      List<SourceItemRef> sources, bool Function() valid) async {
    final first = sources.where((s) => s.episodeKey == 's01e01').singleOrNull;
    if (first == null || !sources.any((s) => s.episodeKey == 's01e02')) return null;
    final name = p.basenameWithoutExtension(first.locator!);
    final subtitle = RegExp(r'(?:\s|_)(?:Ⅰ|I|1)\s+([^_\[\]]{2,32})$').firstMatch(name)?[1];
    final filmFolder = MediaTitleSanitizer.hasMovieHint(series.displayTitle);
    // A short run of wide film encodes is a hint only. Require a numbered
    // set of single-episode subjects matching the entire local title.
    final wide = sources.every((s) {
      final match = RegExp(r'(\d{3,4})[xX](\d{3,4})').firstMatch(p.basename(s.locator!));
      return match != null && int.parse(match[1]!) > 2 * int.parse(match[2]!);
    });
    if (!(filmFolder && subtitle != null) && !wide && !series.displayTitle.endsWith('电影')) {
      return null;
    }
    final query = MediaTitleSanitizer.sanitizeForNetworkQuery(subtitle ?? series.displayTitle);
    if (!BangumiTitleMatcher.canAutoMatch(query)) return null;
    final options = await _withCoverAbort((a) =>
        _controller.searchBangumiAnime(query, abortTrigger: a.future));
    if (options == null || !valid()) return null;
    String norm(String value) => MediaTitleSanitizer.normalizeSeriesGroupKey(value)
        .replaceAll(RegExp(r'[^\p{N}\p{L}]', unicode: true), '');
    final stem = norm(series.displayTitle.replaceFirst(RegExp(r'\s*(剧场版|劇場版)$'), ''));
    if (stem.length < 3) return null;
    final movies = options.where((o) => o.episodeCount == 1 &&
        norm(o.nameCn).contains(stem)).toList();
    if (subtitle != null) {
      return movies.where((o) => norm(o.nameCn).endsWith(norm(subtitle)) &&
          RegExp(r'(?:\s|〈)(?:Ⅰ|I|1)\s').hasMatch(o.nameCn)).singleOrNull?.coverUrl;
    }
    const ordinal = ['I','II','III','IV','V','VI','VII','VIII','IX','X'];
    final parts = <BangumiSubjectCandidate>[];
    for (final numeral in ordinal.take(sources.length)) {
      final film = movies.where((o) => RegExp(r'[〈《\s]' + numeral + r'\s')
          .hasMatch(MediaTitleSanitizer.normalizeTitleSymbols(o.nameCn))).singleOrNull;
      if (film == null) return null;
      parts.add(film);
    }
    return parts.first.coverUrl;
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
    if (localVideoPath != null &&
        RegExp(r'^(?:下半(?:部分|段)?|后半(?:部分|段)?)$').hasMatch(folder)) {
      final clean = MediaTitleSanitizer.parseFilename(localVideoPath).cleanSeriesTitle;
      final numbers = <int>{};
      for (final source in sources) {
        if (source.locator == null || p.basename(p.dirname(source.locator!)) != folder) continue;
        final match = RegExp(r'^s(\d+)e(\d+)$').firstMatch(source.episodeKey ?? '');
        if (match != null && int.parse(match[1]!) == season) numbers.add(int.parse(match[2]!));
      }
      if (numbers.isEmpty || !BangumiTitleMatcher.canAutoMatch(clean)) return null;
      final options = await _withCoverAbort((a) =>
          _controller.searchBangumiAnime(clean, abortTrigger: a.future));
      final confirmed = <BangumiSubjectCandidate>[];
      for (final option in options ?? const <BangumiSubjectCandidate>[]) {
        if (!valid()) return null;
        final forms = [option.name, option.nameCn, ...option.aliases];
        if (!forms.any((s) => RegExp(r'第\d+(?:部分|クール)|\b(?:cour|part)\s*\d+',
            caseSensitive: false).hasMatch(s)) ||
            !forms.any((s) => MediaTitleSanitizer.normalizeSeriesGroupKey(s)
                .startsWith(MediaTitleSanitizer.normalizeSeriesGroupKey(clean))) ||
            !forms.any((s) => MediaTitleSanitizer.extractSeasonHint(s) == season)) {
          continue;
        }
        final episodes = await _withCoverAbort((a) =>
            _controller.workspaceLibrary.episodeTitles(option.id, a.future));
        if (episodes == null || episodes.isEmpty) {
          if (valid()) _retryLater(series.canonicalId);
          return null;
        }
        if (numbers.every(episodes.containsKey)) confirmed.add(option);
      }
      return confirmed.singleOrNull;
    }
    if (localVideoPath != null && sources.length == 1 &&
        MediaTitleSanitizer.hasMovieHint(series.displayTitle)) {
      final parts = p.split(localVideoPath);
      final index = parts.lastIndexWhere((s) => RegExp(r'^(?:剧场版|劇場版|movies?)$',
          caseSensitive: false).hasMatch(s));
      if (index > 0 && index + 2 < parts.length) {
        final subtitle = MediaTitleSanitizer.sanitizeForNetworkQuery(parts[index + 1]);
        final parent = MediaTitleSanitizer.normalizeSeriesGroupKey(parts[index - 1]);
        if (parent.length >= 2 && subtitle.length >= 2 && !subtitle.startsWith('[')) {
          final results = await _withCoverAbort((a) =>
              _controller.searchBangumiAnime(subtitle, abortTrigger: a.future));
          final movie = results?.where((c) =>
              (c.episodeCount == null || c.episodeCount == 1) &&
              [c.nameCn, c.name, ...c.aliases].any((name) {
                final key = MediaTitleSanitizer.normalizeSeriesGroupKey(name);
                return key.contains(parent) &&
                    key.endsWith(MediaTitleSanitizer.normalizeSeriesGroupKey(subtitle));
              })).singleOrNull;
          if (movie != null) return movie;
        }
      }
    }

    void addProbe(String raw, {required bool isPath}) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || isStreamRecentLocator(trimmed)) return;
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

    if (series.canonicalId.startsWith('local_series_arc_')) {
      addProbe(series.displayTitle, isPath: false);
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
    if (!definitive && valid() && probes.isNotEmpty) _retryLater(series.canonicalId);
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

  void _applyResolvedSeriesMedia(String rootId, {bool metadataChanged = false,
      SeriesPlaybackAction? activity, DateTime? watched}) {
    if (_disposed) return;
    final series = _seriesById[rootId];
    if (series == null) return;
    final posterFile = _resolvedPosters[rootId];
    final thumbnailFile = _resolvedThumbnails[rootId];

    final matchedId = int.tryParse(series.externalIds['bangumi']?.trim() ?? '');
    WorkspaceSeriesCardModel updateSeriesCard(WorkspaceSeriesCardModel card) =>
        card.canonicalId != rootId
            ? card
            : WorkspaceSeriesCardModel(
                canonicalId: card.canonicalId,
                title: card.matchStatus == WorkspaceMatchStatus.manual ? card.title :
                    WorkspaceMediaType.seriesName(series.displayTitle, card.seasonCount),
                seasonCount: card.seasonCount,
                mediaType: _category(series, card.isMovie, card.isPureSpecialOnly),
                originalTitle: series.originalTitle,
                alternateTitles: {...card.alternateTitles, ...?_matchedAliases[rootId]},
                isPureSpecialOnly: card.isPureSpecialOnly,
                hasCover: card.hasCover || series.coverUri != null,
                matchStatus: metadataChanged ? WorkspaceMatchStatus.matched : card.matchStatus,
                episodeCount: card.episodeCount,
                isMovie: card.isMovie,
                movieYearOrDuration: card.movieYearOrDuration,
                action: activity ?? card.action,
                protocols: card.protocols,
                posterFile: posterFile ?? card.posterFile,
                fallbackThumbnailFile:
                    thumbnailFile ?? card.fallbackThumbnailFile,
                discoverySubject: metadataChanged && card.matchStatus != WorkspaceMatchStatus.manual &&
                        matchedId != null && matchedId > 0
                    ? BangumiSubjectCandidate(
                        id: matchedId,
                        name: series.originalTitle ?? series.displayTitle,
                        nameCn: series.displayTitle,
                        coverUrl: series.coverUri,
                      )
                    : card.discoverySubject,
                remoteCoverUrl: card.remoteCoverUrl,
                isOnlineOnly: card.isOnlineOnly,
                gradientPlaceholder: card.gradientPlaceholder,
                originalResolutionLabel: card.originalResolutionLabel,
                enhancementStatusLabel: card.enhancementStatusLabel,
                lastWatchedAt: watched ?? card.lastWatchedAt,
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
      if (metadataChanged || activity != null) nextLibrary.sort(WorkspaceSeriesCardModel.compareActivity);
      _libraryItems = List<WorkspaceSeriesCardModel>.unmodifiable(nextLibrary);
      if (metadataChanged) _updatePaletteSeries();
    }

    if (activity != null) {
      _continueItems = List.unmodifiable([
        for (final card in nextLibrary)
          if (card.action.showInContinueWatching)
            WorkspaceContinueCardModel(seriesCanonicalId: card.canonicalId,
              title: card.title, action: card.action, posterFile: card.posterFile,
              gradientPlaceholder: card.gradientPlaceholder,
              originalResolutionLabel: card.originalResolutionLabel,
              enhancementStatusLabel: card.enhancementStatusLabel,
              sourceLabel: _endpointsById[card.action.candidates.firstOrNull?.endpointId]?.displayName),
      ]);
    }
    var continueChanged = false;
    final nextContinue = <WorkspaceContinueCardModel>[];
    for (final card in _continueItems) {
      if (card.seriesCanonicalId == rootId) {
        continueChanged = true;
        nextContinue.add(
          WorkspaceContinueCardModel(
            seriesCanonicalId: card.seriesCanonicalId,
            title: nextLibrary.firstWhere((s) => s.canonicalId == rootId).title,
            action: card.action,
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
      if (activity != null) _scheduleLandingItems();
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
    _historyTitles?.dispose();
    onOpenDiscoverySubject = null;
    _appearanceStore.preferencesListenable.removeListener(_scheduleScenes);
    _cancelRetries();
    _pendingRemoteCoverJobs.clear();
    _localCoverBackfillQueue.clear();
    _backgroundMatches = null;
    for (final abort in _activeCoverAborts.toList(growable: false)) {
      if (!abort.isCompleted) abort.complete();
    }
    _activeCoverAborts.clear();
    if (_attached) {
      _controller.workspaceLibrary.activityListenable.removeListener(_onActivity);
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
