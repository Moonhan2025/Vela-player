import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/bangumi_search_client.dart';
import '../media/local_file_media_source_provider.dart';
import '../platform/win32_wake_lock.dart';
import '../playback/gpu_compat.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/managed_runtime_store.dart';
import '../quality/windows_proxy_resolver.dart';
import '../startup/dropped_folder_scanner.dart';
import '../startup/local_startup_service.dart';
import '../ui/vela_toast.dart';
import '../update/vela_self_update_controller.dart';
import '../update/windows_update_handoff.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'home_shelf_coordinator.dart';

@immutable
class MediaOpeningState {
  const MediaOpeningState({
    this.isOpening = false,
    this.displayTitle = '',
    this.phaseLabel = '',
  });

  final bool isOpening;
  final String displayTitle;
  final String phaseLabel;
}

Future<MediaEpisodeIdentity?> _identifyLocalMedia(String path) =>
    Isolate.run(() => LocalFileMediaSourceProvider.resolveLocalFileIdentity(path));

final class _WindowsTokenPrivileges extends ffi.Struct {
  @ffi.Uint32()
  external int count;

  @ffi.Uint32()
  external int luidLow;

  @ffi.Uint32()
  external int luidHigh;

  @ffi.Uint32()
  external int attributes;
}

/// Whether [VelaPlayerController.openRecentEntry] must toast that an
/// experimental slot was skipped during resume.
///
/// [resolveResumeSlot] returns null for experimental profiles; the resume path
/// then keeps whatever slot is currently active. Staying silent is correct
/// when the recorded slot is the one the user hand-picked this session, so
/// only a genuine skip (the active slot differs from the recorded one) is
/// announced.
bool shouldAnnounceExperimentalResumeFallback({
  required int? resolvedSlot,
  required int requestedSlot,
  required int activeSlot,
}) {
  if (resolvedSlot != null) return false;
  return activeSlot != requestedSlot;
}

/// Whether [VelaPlayerController.openRecentEntry] must toast that a persisted
/// slot no longer exists in the loaded profile and resume converged to S0.
///
/// Mirrors the experimental-fallback rule (dd2dd06): only a genuine change of
/// the active slot is announced; staying on the resolved slot is silent.
bool shouldAnnounceUnknownResumeFallback({
  required int? resolvedSlot,
  required int requestedSlot,
  required int activeSlot,
}) {
  if (resolvedSlot == null || resolvedSlot == requestedSlot) return false;
  return activeSlot != resolvedSlot;
}

/// Top-level application coordinator sitting strictly on top of `vela_core`
/// contracts. Keeps all widgets free of `MethodChannel`, `HWND`, or `libmpv`.
class VelaPlayerController extends ChangeNotifier {
  VelaPlayerController({
    required this.runtimeConfig,
    required this.playerBackend,
    required QualityProfileEngine qualityEngine,
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this.identityResolver,
    required this.historyStore,
    AppSettingsStore? settingsStore,
    SingleInstanceStartupService? startupService,
    StartupBatchScheduler? scheduleStartupBatch,
    Stream<List<String>>? droppedFilesStream,
    BangumiSearchClient? bangumiSearchClient,
    BangumiTitleMatcher? titleMatcher,
    DanmakuBindingCacheStore? danmakuBindingCache,
    DanmakuAutoLoadCoordinator? danmakuAutoLoad,
    DanmakuBlockRuleStore? danmakuBlockRuleStore,
    VelaEnhancementService? enhancementService,
    EnhancementInstallerService? enhancementInstaller,
    AudioCoordinator? audioCoordinator,
    Win32WakeLock? wakeLock,
    this._onRequestAppExit,
    this._onRequestSystemSleep,
    this._screenshotDirectory,
    this._screenshotFallbackDirectory,
  }) : _settingsStore = settingsStore ?? AppSettingsStore(persistToDisk: false),
       _wakeLock = wakeLock ?? Win32WakeLock(),
       // ignore: prefer_initializing_formals
       _droppedFilesStream = droppedFilesStream,
       _bangumiSearchClient = bangumiSearchClient,
       _canSearchBangumi = bangumiSearchClient != null || titleMatcher != null,
       _titleMatcher = titleMatcher ??
           BangumiTitleMatcher(
             client: bangumiSearchClient ?? const _SilentBangumiSearchClient(),
             overrideStore: historyStore,
           ),
       _danmakuBindingCache =
           danmakuBindingCache ?? InMemoryDanmakuBindingCacheStore() {
    _startupService = startupService ?? LocalStartupService(
      (paths) => _enqueueLocalPaths(paths, expandFolders: true),
      scheduleBatch: scheduleStartupBatch,
    );
    final pipeline = danmakuPipeline;
    _danmakuBlockRuleStore = danmakuBlockRuleStore ??
        (pipeline is VelaDanmakuPipeline ? pipeline.blockRuleStore : null) ??
        DanmakuBlockRuleStore(persistToDisk: _settingsStore.persistToDisk);
    if (pipeline is VelaDanmakuPipeline) {
      _refreshBurstPeaks();
      pipeline.timelineChanges.addListener(_refreshBurstPeaks);
    }
    _audioCoordinator = audioCoordinator ?? AudioCoordinator(
      playerBackend: playerBackend,
      persistToDisk: _settingsStore.persistToDisk,
      onToast: (message) => _publishToast(message),
    );
    _danmakuAutoLoad = danmakuAutoLoad ??
        DanmakuAutoLoadCoordinator(bindingCache: _danmakuBindingCache);
    _enhancementCoordinator = EnhancementCoordinator(
      qualityEngine: qualityEngine,
      playerBackend: playerBackend,
      enhancementService: enhancementService,
      enhancementInstaller: enhancementInstaller,
      readMediaSession: () => (
        generation: _mediaSessionGeneration,
        item: _currentItem,
        visible: _mediaVisible,
      ),
      applyHwdecPolicy: _applyHwdecPolicy,
      restoreHwdecPolicy: () => _applyHwdecPolicyIfAvailable(publishGlobally: false),
      prepareManualSwitch: _cancelHoldCompareForSelection,
      persistWatchProgress: () => _persistCurrentWatchProgress(force: true),
      enforceSpeedLock: ({bool announce = false}) =>
          _enforceSpeedLock(announce: announce, publishGlobally: false),
      setStatusMessage: (message) => _statusMessage = message,
      publishToast: _publishToast,
    );
  }

  /// Two-phase (local 2.5 s / remote 5.5 s) progressive danmaku loader with
  /// episode-generation fencing and a `(MediaIdentity, episodeKey)` binding
  /// cache fast path.
  late final DanmakuAutoLoadCoordinator _danmakuAutoLoad;

  /// `(MediaIdentity, episodeKey)` bindings, hot path for already-resolved
  /// episodes. Disk-backed in production, in-memory in tests.
  final DanmakuBindingCacheStore _danmakuBindingCache;

  final VelaRuntimeConfig runtimeConfig;
  final PlayerBackend playerBackend;
  QualityProfileEngine get qualityEngine => enhancementCoordinator.qualityEngine;
  final DanmakuPipeline danmakuPipeline;
  late final DanmakuBlockRuleStore _danmakuBlockRuleStore;
  final _burstPeaks = ValueNotifier<List<DanmakuBurstPeak>>(const []);
  int? _closingBurstGeneration;

  DanmakuBlockRuleStore get danmakuBlockRuleStore => _danmakuBlockRuleStore;
  ValueListenable<List<DanmakuBurstPeak>> get burstPeaksNotifier => _burstPeaks;

  void _refreshBurstPeaks() {
    // A rule edit can rebuild the old timeline while the backend is stopping.
    if (_closingBurstGeneration == _mediaSessionGeneration) return;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      _burstPeaks.value = pipeline.currentBurstPeaks;
    }
  }

  Future<void> jumpToNextDanmakuBurst() async {
    if (_disposed || !mediaVisible) return;
    final target = DanmakuBurstPeakExtractor.findNextPeakTimestamp(
      peaks: _burstPeaks.value,
      currentPosition: playbackState.position,
    );
    if (target == null) {
      _publishToast('后方暂无更高能波峰');
      return;
    }
    final generation = _mediaSessionGeneration;
    await seekTo(target);
    if (_isCurrentMediaSession(generation)) _publishToast('已跳至下一高能波峰');
  }

  final MediaSourceProvider mediaProvider;
  final MediaIdentityResolver identityResolver;
  final LocalWatchHistoryStore historyStore;
  late final HomeShelfCoordinator<RecentWatchEntry> homeShelf =
      LocalHomeShelfCoordinator(
        historyStore: historyStore,
        openEntry: _openRecentEntry,
        onChanged: notifyListeners,
      );
  late final SingleInstanceStartupService _startupService;
  Future<void>? _localDropTail;
  final AppSettingsStore _settingsStore;
  final Win32WakeLock _wakeLock;
  late final AudioCoordinator _audioCoordinator;
  AudioCoordinator get audioCoordinator => _audioCoordinator;
  final Future<void> Function()? _onRequestAppExit;
  final Future<void> Function()? _onRequestSystemSleep;
  VelaSelfUpdateController? _selfUpdate;
  Future<void>? _updateShutdown;

  VelaSelfUpdateController get selfUpdate => _selfUpdate ??= VelaSelfUpdateController(
    settings: _settingsStore,
    windows: WindowsUpdateHandoff(readProtectedPaths: _updateProtectedPaths),
    shutdownPlayback: _shutdownPlaybackForUpdate,
  );
  final Stream<List<String>>? _droppedFilesStream;
  final BangumiSearchClient? _bangumiSearchClient;
  final bool _canSearchBangumi;
  final BangumiTitleMatcher _titleMatcher;

  late final EnhancementCoordinator _enhancementCoordinator;

  EnhancementCoordinator get enhancementCoordinator => _enhancementCoordinator;

  /// Monotonic media-session fence. Bumped by `openMediaItem` and
  /// `closeCurrentMedia`; async enhancement probes compare their captured
  /// token so a late range read can never write into a newer session.
  int _mediaSessionGeneration = 0;
  Future<void>? _mediaTransition;
  int? _stageOpeningGeneration;
  int? _backendOpeningGeneration;
  String? _backendOpeningUri;
  String? _backendOpeningError;
  Duration _backendStartPosition = Duration.zero;
  bool _currentItemIsOpen = false;
  Timer? _windowBoundsDebounce;
  Win32PlanBSurfaceHost? _startupSurfaceHost;
  int _windowBoundsSaveRevision = 0;
  Future<void>? _windowClose;
  final ValueNotifier<MediaOpeningState> _openingMediaNotifier =
      ValueNotifier<MediaOpeningState>(const MediaOpeningState());

  ValueListenable<MediaOpeningState> get openingMediaNotifier =>
      _openingMediaNotifier;

  /// Presentation-only display metadata keyed by identityKey. Deliberately a
  /// standalone [ValueNotifier]: display backfills and manual renames must
  /// never call [notifyListeners] (the whole stage tree, including the Plan B
  /// host sync, lives inside `ListenableBuilder(controller)`).
  final ValueNotifier<Map<String, MediaDisplayInfo>> _displayInfo =
      ValueNotifier<Map<String, MediaDisplayInfo>>(
    const <String, MediaDisplayInfo>{},
  );

  /// identityKey -> raw local path, registered when an item is opened or a
  /// queue entry becomes visible. Used by manual rename and as a staleness
  /// guard for in-flight lookups after close.
  final Map<String, String> _displayRawPaths = <String, String>{};
  final Set<String> _displayResolveRequested = <String>{};

  final Stopwatch _uptime = Stopwatch()..start();
  final List<BackendLogEntry> _logs = <BackendLogEntry>[];

  final List<StreamSubscription<dynamic>> _subs =
      <StreamSubscription<dynamic>>[];

  final ValueNotifier<PlaybackState> _playbackPositionNotifier =
      ValueNotifier<PlaybackState>(const PlaybackState());
  final ValueNotifier<PlaybackTelemetry> _telemetryNotifier =
      ValueNotifier<PlaybackTelemetry>(const PlaybackTelemetry());

  int? _nativeWid;
  List<GpuAdapterInfo> _gpuAdapters = const <GpuAdapterInfo>[];
  String _effectiveHwdec = '';
  PlaybackState _playbackState = const PlaybackState();
  bool _completionLatched = false;
  PlaybackTelemetry _telemetry = const PlaybackTelemetry();
  WindowStateSnapshot _windowState = const WindowStateSnapshot();
  int _windowGeometryRevision = 0;

  MediaItem? _currentItem;
  MediaEpisodeIdentity? _currentIdentity;
  List<DanmakuSourceInfo> _danmakuSources = const <DanmakuSourceInfo>[];
  List<DanmakuDensityBucket> _densityBuckets = const <DanmakuDensityBucket>[];

  bool _initialized = false;
  bool _startupPrepared = false;
  Future<void>? _startupSetup;
  Future<void>? _backendWarmup;
  Future<void>? _startupOpen;
  bool Function()? _dismissEmptyStartup;
  bool _mediaVisible = false;
  bool _danmakuVisible = true;
  DanmakuPresentationStyle _danmakuStyle = defaultDanmakuPresentationStyle;
  DanmakuFilterConfig _fallbackDanmakuFilter = DanmakuFilterConfig.defaults;
  final _danmakuSettingsChanges = ValueNotifier<int>(0);
  Future<void>? _danmakuPreferencesLoad;
  List<String> _localPlaylist = const <String>[];
  int _localPlaylistIndex = -1;
  final _playbackPreferences = ValueNotifier(PlaybackPreferences.defaults);
  final _sleepTimer = ValueNotifier(SleepTimerAction.off);
  bool _sleepTimerRunning = false;
  int _sleepTimerRevision = 0;
  final _secondarySubtitleTrackId = ValueNotifier<String?>(null);
  final _chapters = ValueNotifier<List<MediaChapter>>(const []);
  final _activeChapter = ValueNotifier<MediaChapter?>(null);
  final _skipSuggestion = ValueNotifier<ChapterSkipSuggestion?>(null);
  final _dismissedChapterIndices = <int>{};
  final _autoSkippedChapterIndices = <int>{};
  Timer? _chapterRetry;
  String? _chapterJson;
  Duration? _chapterDuration;

  static const _holdComparePolicy = HoldCompareStateMachine();
  final _holdCompare = ValueNotifier(HoldCompareState.initial);
  Timer? _holdCompareTimer;
  AppLifecycleListener? _holdCompareLifecycle;
  Future<void>? _holdCompareTransition;
  bool _holdCompareApplied = false;

  final _subDelaySeconds = ValueNotifier(0.0);
  final Directory? _screenshotDirectory;
  final Directory? _screenshotFallbackDirectory;
  final _aspectPreset = ValueNotifier(VideoAspectPreset.original);
  final _hwdecPolicy = ValueNotifier(resolvePlanBHwdecPolicy(
    hwdecEnabled: true,
    preferredMode: PlanBHwdecMode.auto,
    enhancementActive: false,
  ));
  Future<void>? _hwdecWrite;
  Future<void>? _aspectWrite;
  bool _pausingForMinimize = false;
  final _manuallySelectedTracks = <TrackType>{};
  final _appliedTrackMemory = <TrackType>{};
  bool _allowSpeedWithEnhancement = false;
  bool _speedDropWarningShown = false;
  String _statusMessage = '正在初始化 Plan B 引擎…';
  final _toast = ValueNotifier<VelaToastMessage?>(null);
  int _toastSequence = 0;
  int _danmakuSearchPromptVersion = 0;
  String _suggestedSearchKeyword = '';
  bool _lastSearchPromptAuto = false;
  bool _localDanmakuHintShown = false;
  bool _danmakuLoadStartedForCurrentItem = false;
  int _danmakuBangumiRetryGeneration = -1;
  String? _initError;
  bool _disposed = false;

  Rect? _lastStageRect;
  double? _lastStageDpr;
  DateTime _lastHistoryPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _manualSeekSinceOpen = false;
  bool _openedWithoutDirectHistory = false;
  bool _exactInheritanceHit = false;
  bool _bangumiInheritanceTried = false;
  int? _confirmedBangumiId;
  Duration? _pendingInheritedPosition;
  Duration? _pendingInheritedDuration;
  Future<void>? _pendingDanmakuLoad;

  // Monotonic phase-locked clock for silky 120Hz+ danmaku interpolation.
  final Stopwatch _playbackStopwatch = Stopwatch()..start();
  final PlaybackClockPll _clockPll = PlaybackClockPll();

  bool get initialized => _initialized;
  bool get busy => enhancementCoordinator.busy || _openingMediaNotifier.value.isOpening;
  bool get mediaVisible => _mediaVisible;

  SidecarLifecycle? get sidecarLifecycle {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.sidecarLifecycle : null;
  }

  /// Last danmu_api sidecar launch/probe error, empty when healthy.
  String get danmakuSidecarError => sidecarLifecycle?.lastError ?? '';
  bool get danmakuVisible => _danmakuVisible;
  bool get usesMpvDanmaku => runtimeConfig.usesMpvDanmaku;

  bool get mpvDanmakuScriptReady {
    final backend = playerBackend;
    return backend is LibmpvPlanBPlayerBackend &&
        backend.mpvDanmakuScriptReady;
  }

  int get mpvDanmakuCount {
    final backend = playerBackend;
    return backend is LibmpvPlanBPlayerBackend
        ? backend.mpvDanmakuCount
        : 0;
  }
  double get danmakuOpacity => danmakuFilterConfig.opacity;
  double get danmakuDisplayArea => danmakuFilterConfig.displayArea;
  double get danmakuFontScale => danmakuFilterConfig.fontScale;
  double get danmakuScrollSpeed => _danmakuStyle.scrollSpeed;
  bool get danmakuScaleWithScreen => _danmakuStyle.scaleWithScreen;
  bool get danmakuAvoidSubtitles => _danmakuStyle.avoidSubtitles;
  String get danmakuFontFamily => _danmakuStyle.fontFamily;
  bool get danmakuBold => danmakuFilterConfig.fontWeightIndex == 2;
  DanmakuStrokeStyle get danmakuStrokeStyle => danmakuFilterConfig.strokeEnabled
      ? _danmakuStyle.strokeStyle
      : DanmakuStrokeStyle.none;
  Listenable get danmakuSettingsChanges => _danmakuSettingsChanges;
  Map<String, DanmakuAlignmentResult> get danmakuAlignmentResults {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.alignmentResults : const {};
  }

  bool get hasPreviousLocalEpisode => _localPlaylistIndex > 0;
  bool get hasNextLocalEpisode =>
      _localPlaylistIndex >= 0 &&
      _localPlaylistIndex < _localPlaylist.length - 1;
  String? get previousLocalEpisodeTitle => hasPreviousLocalEpisode
      ? p.basenameWithoutExtension(_localPlaylist[_localPlaylistIndex - 1])
      : null;
  String? get nextLocalEpisodeTitle => hasNextLocalEpisode
      ? p.basenameWithoutExtension(_localPlaylist[_localPlaylistIndex + 1])
      : null;

  DanmakuFilterConfig get danmakuFilterConfig =>
      danmakuPipeline is VelaDanmakuPipeline
          ? (danmakuPipeline as VelaDanmakuPipeline).filterConfig
          : _fallbackDanmakuFilter;
  /// Live enhancement state is published separately from the playback stage.
  ValueNotifier<EnhancementStatus> get enhancementStatus =>
      enhancementCoordinator.statusNotifier;

  ValueNotifier<EnhancementDownloadTaskState> get enhancementDownloadState =>
      enhancementCoordinator.downloadStateNotifier;

  ValueNotifier<ManagedRuntimeSnapshot> get managedRuntimeState =>
      enhancementCoordinator.managedRuntimeNotifier;

  ValueListenable<List<EnhancementChainOption>> get availableChainOptionsNotifier =>
      enhancementCoordinator.availableChainOptionsNotifier;

  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier =>
      enhancementCoordinator.slotBindingsNotifier;

  ValueListenable<List<CustomEnhancementSlot>> get customSlotsNotifier =>
      enhancementCoordinator.customSlotsNotifier;

  ValueListenable<String?> get activeCustomSlotIdNotifier =>
      enhancementCoordinator.activeCustomSlotIdNotifier;

  ValueListenable<GlobalEngineOverrides> get globalEngineOverridesNotifier =>
      enhancementCoordinator.globalEngineOverridesNotifier;

  ValueListenable<List<QualitySlotSpec>> get qualitySlotsNotifier =>
      enhancementCoordinator.qualitySlotsNotifier;

  DiagnosticProxyMode? get enhancementProxyMode => enhancementCoordinator.proxyMode;

  VelaEnhancementService? get enhancementService =>
      enhancementCoordinator.enhancementService;

  /// Redacted `%LOCALAPPDATA%\Vela`-style data root for the diagnostics report
  /// and drawer. Never exposes the user profile path or user name.
  String get dataDirDisplay => VelaDataDir.current().displayPath;
  String get statusMessage => _statusMessage;
  VelaToastMessage? get activeToast => _toast.value;
  ValueListenable<VelaToastMessage?> get toastListenable => _toast;
  int get danmakuSearchPromptVersion => _danmakuSearchPromptVersion;
  String get suggestedSearchKeyword => _suggestedSearchKeyword;
  bool get lastSearchPromptAuto => _lastSearchPromptAuto;
  String? get initError => _initError;

  int? get nativeWid => _nativeWid;
  PlaybackState get playbackState => _playbackState;
  ValueListenable<PlaybackState> get playbackPositionListenable =>
      _playbackPositionNotifier;
  PlaybackTelemetry get telemetry => _telemetry;
  ValueListenable<PlaybackTelemetry> get telemetryListenable =>
      _telemetryNotifier;
  WindowStateSnapshot get windowState => _windowState;

  /// Bumped whenever the native window settled a move/resize; the shell uses
  /// it to force one fresh stage-rect sync (channel races can leave a stale
  /// offset even when the logical rect looks unchanged).
  int get windowGeometryRevision => _windowGeometryRevision;
  List<QualitySlotSpec> get qualitySlots => enhancementCoordinator.qualitySlots;
  int get activeSlot => enhancementCoordinator.activeSlot;
  int? get lastSwitchMs => enhancementCoordinator.lastSwitchMs;
  AutoTuneRecommendation? get recommendation => enhancementCoordinator.recommendation;
  MediaItem? get currentItem => _currentItem;
  MediaEpisodeIdentity? get currentIdentity => _currentIdentity;
  List<DanmakuSourceInfo> get danmakuSources => _danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline
        ? pipeline.currentDensityBuckets
        : _densityBuckets;
  }
  List<BackendLogEntry> get recentLogs => List<BackendLogEntry>.unmodifiable(_logs);
  List<RecentWatchEntry> get recentWatch => historyStore.entries;

  /// Snapshot shared by the drawer and playback navigation.
  PlaybackQueue localQueueSnapshot() {
    if (_localPlaylist.isEmpty) {
      return const PlaybackQueue.empty();
    }
    final entries = <PlaybackQueueEntry>[
      for (final path in _localPlaylist) _localQueueEntry(path),
    ];
    final index = _localPlaylistIndex >= 0 &&
            _localPlaylistIndex < entries.length
        ? _localPlaylistIndex
        : -1;
    return PlaybackQueue(entries: entries, currentIndex: index);
  }

  PlaybackQueueEntry _localQueueEntry(String path) => PlaybackQueueEntry(
    item: _localPlaybackItem(path),
    localPath: path,
    duration: historyStore.findByLocator(path)?.duration,
  );

  /// Resume/progress lookup for a queue locator (delegates to history).
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      historyStore.findByLocator(locator);

  /// Immutable display-metadata map keyed by identityKey. Updated exclusively
  /// through this listenable (never through [notifyListeners]).
  ValueListenable<Map<String, MediaDisplayInfo>> get displayInfoListenable =>
      _displayInfo;

  bool get canInspectRecentBangumi => !_disposed && _canSearchBangumi;

  /// Reuses the playback matcher's series cache and serial queue for home cards.
  Future<MediaDisplayInfo?> resolveRecentDisplayInfo(
    RecentWatchEntry entry, {
    Completer<void>? coverInspection,
  }) async {
    if (!canInspectRecentBangumi) return null;
    return _titleMatcher.resolve(
      identityKey: entry.episodeKey,
      rawPathOrFileName: entry.locator,
      seriesFolderKey: _seriesFolderKeyFor(entry.locator),
      excludedSubjectId: entry.rejectedBangumiSubjectId,
      coverInspection: coverInspection,
    );
  }

  Future<BangumiSubjectLookup?> lookupRecentBangumiSubject(
    int id, {
    required Future<void> abortTrigger,
  }) async {
    final client = _bangumiSearchClient;
    if (_disposed || client is! HttpBangumiSearchClient) return null;
    return client.lookupAnimeSubject(id, abortTrigger: abortTrigger);
  }

  /// Stable display key for a raw local path: persisted episodeKey when the
  /// history knows the file, otherwise the normalized locator.
  String displayIdentityKeyFor(String rawPath) {
    final recent = historyStore.findByLocator(rawPath);
    final key = recent?.episodeKey;
    if (key != null && key.isNotEmpty) return key;
    return _normalizeDisplayLocator(rawPath);
  }

  /// Resolves the raw local path behind [identityKey] when the open-time
  /// priming map has no entry: first the currently open item (its resolved
  /// episodeKey or its display key), then persisted watch history.
  String? _lookupRawPathForIdentityKey(String identityKey) {
    final item = _currentItem;
    if (item != null) {
      final locator = item.locator.trim();
      if (locator.isNotEmpty &&
          (_currentIdentity?.episodeKey == identityKey ||
              displayIdentityKeyFor(locator) == identityKey)) {
        return locator;
      }
    }
    for (final entry in historyStore.entries) {
      if (entry.episodeKey == identityKey && entry.locator.trim().isNotEmpty) {
        return entry.locator.trim();
      }
    }
    return null;
  }

  /// Persists (null/empty = restore default) a user manual display title and
  /// refreshes [displayInfoListenable] without rebuilding the stage tree.
  Future<void> setManualMediaDisplayTitle(
    String identityKey,
    String? customTitle,
  ) async {
    if (_disposed || identityKey.isEmpty) return;
    var rawPath = _displayRawPaths[identityKey];
    // Not primed under this key yet (rename issued right after an episodeKey
    // was learned, a drawer entry, or a resumed session): recover the raw
    // path from the open item / persisted history so the rename refreshes the
    // UI immediately instead of only persisting for the next open.
    rawPath ??= _lookupRawPathForIdentityKey(identityKey);
    if (rawPath == null) {
      // Item neither opened nor visible yet: persist only; the override
      // applies the next time the item is resolved.
      await historyStore.setManualTitle(identityKey, customTitle);
      return;
    }
    _displayRawPaths[identityKey] = rawPath;
    final folderKey = _seriesFolderKeyFor(rawPath);
    final info = await _titleMatcher.setManualTitle(
      identityKey: identityKey,
      rawPathOrFileName: rawPath,
      customTitle: customTitle,
      seriesFolderKey: folderKey,
    );
    if (_disposed || !_displayRawPaths.containsKey(identityKey)) return;
    _putDisplayInfo(info);
    final cleared = customTitle == null || customTitle.trim().isEmpty;
    if (cleared &&
        info.source == DisplayTitleSource.filenameFallback &&
        !info.isSpecialOrExtra) {
      // Restored default may still resolve to a Bangumi title in background.
      unawaited(_backfillDisplayInfo(identityKey, rawPath, folderKey));
    }
  }

  /// Read-only passthrough to the engine property reader (i/T panel).
  Future<String> readEngineProperty(String name) async {
    return await playerBackend.getEngineProperty(name) ?? '';
  }

  /// Compatibility read for alternate backends that do not publish live sid
  /// changes in their track snapshots.
  Future<String?> readSubtitleSelection() async {
    if (playerBackend is LibmpvPlanBPlayerBackend) return null;
    return readEngineProperty('sid');
  }

  Future<void> openProjectLink(Uri uri) async {
    const projectPath = '/Moonhan2025/Vela-player';
    if (uri.scheme != 'https' || uri.authority != 'github.com' ||
        (uri.path != projectPath && !uri.path.startsWith('$projectPath/'))) {
      return;
    }
    final url = uri.toString();
    try {
      if (Platform.isWindows) {
        await Process.start('rundll32.exe', ['url.dll,FileProtocolHandler', url]);
      } else if (Platform.isMacOS) {
        await Process.start('open', [url]);
      } else if (Platform.isLinux) {
        await Process.start('xdg-open', [url]);
      }
    } on ProcessException {
      if (!_disposed) pushToast('无法打开项目链接', kind: VelaToastKind.error);
    }
  }

  /// Low-frequency on-demand resolution for the episode drawer: only paths
  /// actually visible to the user are primed, once per media session. Pure
  /// filename parsing + the matcher's serial Bangumi queue; never probes
  /// unplayed queue files.
  void requestDisplayInfoForPaths(List<String> rawPaths) {
    if (_disposed) return;
    for (final raw in rawPaths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final key = displayIdentityKeyFor(trimmed);
      if (_displayRawPaths.containsKey(key)) continue;
      _primeDisplayInfo(trimmed);
    }
  }

  static String _normalizeDisplayLocator(String rawPath) =>
      rawPath.trim().replaceAll('\\', '/').toLowerCase();

  /// Opaque same-folder cache key (normalized parent directory, lowercased).
  /// Local paths only; never transmitted over the network.
  static String? _seriesFolderKeyFor(String rawPath) {
    final normalized = rawPath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty || normalized.contains('://')) return null;
    final dir = p.dirname(normalized);
    if (dir.isEmpty || dir == '.' || dir == normalized) return null;
    return dir.toLowerCase();
  }

  void _putDisplayInfo(MediaDisplayInfo info) {
    if (_disposed) return;
    final next = Map<String, MediaDisplayInfo>.of(_displayInfo.value);
    next[info.identityKey] = info;
    _displayInfo.value = Map<String, MediaDisplayInfo>.unmodifiable(next);
  }

  void _resetDisplayInfos() {
    _displayRawPaths.clear();
    _displayResolveRequested.clear();
    if (_displayInfo.value.isNotEmpty) {
      _displayInfo.value = const <String, MediaDisplayInfo>{};
    }
  }

  /// Synchronous filename/manual/cached snapshot (never blocks open), then an
  /// unawaited serial Bangumi backfill for plain filename fallbacks only.
  ///
  /// Returns the display key that was primed, or null when nothing was primed.
  String? _primeDisplayInfo(String rawPath, {MediaEpisodeIdentity? identity}) {
    if (_disposed) return null;
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;
    final key = identity?.episodeKey ?? displayIdentityKeyFor(trimmed);
    _displayRawPaths[key] = trimmed;
    final folderKey = _seriesFolderKeyFor(trimmed);
    final immediate = _titleMatcher.resolveImmediate(
      identityKey: key,
      rawPathOrFileName: trimmed,
      seriesFolderKey: folderKey,
    );
    _putDisplayInfo(immediate);
    if (immediate.source == DisplayTitleSource.filenameFallback &&
        !immediate.isSpecialOrExtra &&
        _displayResolveRequested.add(key)) {
      unawaited(_backfillDisplayInfo(key, trimmed, folderKey));
    }
    return key;
  }

  /// Re-keys display metadata once `episodeIdentity` became known.
  ///
  /// [openMediaItem] can only prime the normalized locator key before identity
  /// resolution finishes, while the queue drawer, rename dialog and danmaku
  /// binding all read `episodeIdentity.episodeKey`. Re-priming under the
  /// resolved key keeps one entry per episode; when the locator key already
  /// resolved a real (non-fallback) title, that result is migrated instead of
  /// being requested from Bangumi again.
  void _alignDisplayInfoToResolvedIdentity(MediaItem item, String? initialKey) {
    if (_disposed) return;
    final identity = _currentIdentity;
    if (identity == null) return;
    final episodeKey = identity.episodeKey.trim();
    if (episodeKey.isEmpty || episodeKey == initialKey) return;

    final previous = initialKey == null ? null : _displayInfo.value[initialKey];
    if (previous != null &&
        previous.source != DisplayTitleSource.filenameFallback) {
      _displayRawPaths[episodeKey] = item.locator.trim();
      _displayResolveRequested.add(episodeKey);
      _putDisplayInfo(
        MediaDisplayInfo(
          identityKey: episodeKey,
          primaryTitle: previous.primaryTitle,
          originalFileName: previous.originalFileName,
          source: previous.source,
          seriesFolderKey: previous.seriesFolderKey,
          bangumiSubjectId: previous.bangumiSubjectId,
          coverUrl: previous.coverUrl,
          originalTitle: previous.originalTitle,
          alternateTitles: previous.alternateTitles,
          confidence: previous.confidence,
          episodeNumber: previous.episodeNumber,
          isSpecialOrExtra: previous.isSpecialOrExtra,
          claims: previous.claims,
        ),
      );
      if (initialKey != null) {
        _displayRawPaths.remove(initialKey);
        _removeDisplayInfo(initialKey);
      }
      return;
    }
    _primeDisplayInfo(item.locator, identity: identity);
  }

  void _removeDisplayInfo(String identityKey) {
    if (_disposed || !_displayInfo.value.containsKey(identityKey)) return;
    final next = Map<String, MediaDisplayInfo>.of(_displayInfo.value)
      ..remove(identityKey);
    _displayInfo.value = Map<String, MediaDisplayInfo>.unmodifiable(next);
  }

  Future<void> _backfillDisplayInfo(
    String identityKey,
    String rawPath,
    String? folderKey,
  ) async {
    final info = await _titleMatcher.resolve(
      identityKey: identityKey,
      rawPathOrFileName: rawPath,
      seriesFolderKey: folderKey,
    );
    if (_disposed || !_displayRawPaths.containsKey(identityKey)) return;
    final current = _displayInfo.value[identityKey];
    if (current?.source == DisplayTitleSource.manualOverride &&
        info.source != DisplayTitleSource.manualOverride) {
      // A newer manual rename landed while the lookup ran: never clobber it.
      return;
    }
    _putDisplayInfo(info);
    _maybeConfirmBangumiFromDisplay(info);
    if (info.source == DisplayTitleSource.bangumiMatched ||
        info.source == DisplayTitleSource.manualOverride) {
      unawaited(
        _maybeRetryDanmakuWithDisplayInfo(
          info: info,
          rawPath: rawPath,
        ),
      );
    }
  }

  /// Terminal state for the active entry, `null` while playback is running.
  PlaybackEndState? get playbackEndState {
    if (!_mediaVisible || _playbackState.status != PlaybackStatus.completed ||
        _sleepTimerRunning || _updateShutdown != null) {
      return null;
    }
    return PlaybackEndState.completed(queue: localQueueSnapshot());
  }

  ValueListenable<PlaybackPreferences> get playbackPreferencesNotifier =>
      _playbackPreferences;

  ValueListenable<String?> get secondarySubtitleTrackIdNotifier =>
      _secondarySubtitleTrackId;
  ValueListenable<List<MediaChapter>> get chaptersListenable => _chapters;
  ValueListenable<MediaChapter?> get activeChapterListenable => _activeChapter;
  ValueListenable<ChapterSkipSuggestion?> get skipSuggestionListenable =>
      _skipSuggestion;
  ValueListenable<HoldCompareState> get holdCompareListenable => _holdCompare;
  ValueListenable<double> get subDelaySecondsListenable => _subDelaySeconds;
  ValueListenable<double> get audioDelaySecondsListenable =>
      audioCoordinator.delaySecondsNotifier;
  ValueListenable<SleepTimerAction> get sleepTimerNotifier => _sleepTimer;

  ValueListenable<VideoAspectPreset> get videoAspectPresetNotifier =>
      _aspectPreset;
  // The playback settings pane also reads the slot behind the decoder policy.
  // Forward slot updates to that pane even when the effective decoder matches.
  late final ValueListenable<ResolvedHwdecPolicy> hwdecPolicyNotifier =
      _PlaybackHwdecListenable(
        _hwdecPolicy,
        enhancementCoordinator.activeSlotNotifier,
        enhancementCoordinator.qualitySlotsNotifier,
      );

  bool get autoNextEnabled => _sleepTimer.value == SleepTimerAction.off &&
      !_sleepTimerRunning && _updateShutdown == null &&
      _playbackPreferences.value.autoPlayNextEpisode;

  Future<void> setSleepTimerAction(SleepTimerAction action) async {
    if (_disposed || _updateShutdown != null) return;
    if (_sleepTimer.value == action) return;
    _sleepTimerRevision++;
    _sleepTimer.value = action;
  }

  /// Whether >1.0x playback stays unlocked while an enhancement slot is
  /// active. Persisted in `vela_settings.json`, defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  bool get speedLocked => SpeedLockPolicy.isLockedForSlot(
        activeSlot: activeSlot,
        allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
        isPurePostProcess: activeSlotSpec.isPurePostProcess,
        speedPolicy: activeSlotSpec.speedPolicy,
      );

  /// Loads UI preferences. Deliberately separate from [initialize] so the
  /// Plan B surface/VO startup order stays unchanged.
  Future<void> loadPlaybackUiSettings() async {
    final danmakuLoad = _danmakuPreferencesLoad ??= _loadDanmakuPreferences();
    await _settingsStore.load();
    if (_disposed) return;
    _calibrateRuntimePreferences();
    _playbackPreferences.value = _settingsStore.playbackPreferences;
    _allowSpeedWithEnhancement = _settingsStore.allowSpeedWithEnhancement;
    await _applyHwdecPolicyIfAvailable();
    if (_disposed) return;
    notifyListeners();
    await danmakuLoad;
  }

  /// Persists the dual-instance switch and mirrors it to the native startup
  /// marker the Windows runner reads before Flutter boots.
  Future<void> setAllowMultiInstance(bool enabled) async {
    if (_disposed) return;
    await _settingsStore.setAllowMultiInstance(enabled);
    if (!_disposed && _settingsStore.persistToDisk && Platform.isWindows) {
      await LocalStartupService.syncAllowMultiInstanceMarker(enabled);
    }
    if (!_disposed) notifyListeners();
  }

  /// Mirrors runtime preferences once the settings file has been read: the
  /// danmaku pipeline learns the low-memory policy and the Windows runner's
  /// `allowMultiInstance` marker is calibrated for the next launch.
  void _calibrateRuntimePreferences() {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.refreshRuntimePreferences());
    }
    if (_settingsStore.persistToDisk && Platform.isWindows) {
      unawaited(
        LocalStartupService.syncAllowMultiInstanceMarker(
          _settingsStore.allowMultiInstance,
        ),
      );
    }
  }

  Future<void> setAutoNextEnabled(bool enabled) => setPlaybackPreferences(
    _playbackPreferences.value.copyWith(autoPlayNextEpisode: enabled),
  );

  Future<void> setPlaybackPreferences(PlaybackPreferences preferences) async {
    if (_disposed) return;
    _playbackPreferences.value = preferences;
    notifyListeners();
    _pauseIfMinimized();
    final save = _settingsStore.setPlaybackPreferences(preferences);
    try {
      await _applyHwdecPolicy();
    } catch (_) {
      if (!_disposed) pushToast('无法应用硬件解码设置', kind: VelaToastKind.error);
    }
    await save;
  }

  Future<void> setHoldBoostRate(double rate) => _updatePlaybackPreference(
    (current) => current.copyWith(
      holdBoostRate: rate.isFinite ? rate.clamp(1.25, 4.0) : current.holdBoostRate,
    ),
  );

  Future<void> setAutoSkipOpEd(bool enabled) async {
    await _updatePlaybackPreference(
      (current) => current.copyWith(autoSkipOpEd: enabled),
    );
    if (!_disposed && enabled) _updateChapterSelection(_playbackState);
  }

  Future<void> setScreenshotIncludeSubtitles(bool include) =>
      _updatePlaybackPreference(
        (current) => current.copyWith(screenshotIncludeSubtitles: include),
      );

  Future<void> setSubtitleScale(double scale) => _updateSubtitlePresentation(
    (current) => current.copyWith(scale: scale),
    (config) => _setSubtitleProperty('sub-scale', '${config.scale}'),
  );

  Future<void> setSubtitleVerticalPos(int pos) => _updateSubtitlePresentation(
    (current) => current.copyWith(verticalPos: pos),
    (config) => _setSubtitleProperty('sub-pos', '${config.verticalPos}'),
  );

  Future<void> setAutoLoadSiblingFonts(bool enabled) => _updateSubtitlePresentation(
    (current) => current.copyWith(autoLoadSiblingFonts: enabled),
    (config) => _setSubtitleProperty(
      'sub-fonts-dir',
      _siblingFontsDirectory(_currentItemIsOpen ? _currentItem : null, config),
    ),
  );

  Future<void> _updateSubtitlePresentation(
    SubtitlePresentationConfig Function(SubtitlePresentationConfig) update,
    Future<void> Function(SubtitlePresentationConfig) apply,
  ) => _serializeMediaTransition(() async {
    if (_disposed) return;
    await _updatePlaybackPreference((current) => current.copyWith(
      subtitlePresentation: update(current.subtitlePresentation),
    ));
    if (_initialized && !_disposed) {
      await apply(_playbackPreferences.value.subtitlePresentation);
    }
  });

  Future<bool> _setSubtitleProperty(String name, String value) async {
    try {
      await playerBackend.setEngineProperty(name, value);
      return true;
    } catch (_) {
      // Subtitle presentation options may be unavailable on alternate backends.
      return false;
    }
  }

  String _siblingFontsDirectory(MediaItem? item, SubtitlePresentationConfig config) {
    if (!config.autoLoadSiblingFonts || item?.kind != MediaSourceKind.localFile) {
      return '';
    }
    final parent = Directory(p.dirname(p.absolute(item!.locator)));
    try {
      final candidates = parent.listSync(followLinks: false)
          .whereType<Directory>()
          .where((entry) => p.basename(entry.path).toLowerCase() == 'fonts')
          .toList()..sort((a, b) => a.path.compareTo(b.path));
      if (candidates.isNotEmpty) {
        final physicalParent = parent.resolveSymbolicLinksSync();
        for (final candidate in candidates) {
          final physical = candidate.resolveSymbolicLinksSync();
          if (p.equals(p.join(physicalParent, p.basename(candidate.path)), physical)) {
            return p.normalize(physical).replaceAll('\\', '/');
          }
        }
      }
    } on FileSystemException {
      // A missing or unreadable directory leaves the media on default fonts.
    }
    return '';
  }

  Future<void> _prepareSubtitlePresentation(MediaItem item, int generation) async {
    final config = _playbackPreferences.value.subtitlePresentation;
    await _writeSecondarySubtitleTrack(null);
    for (final (name, value) in [
      ('sub-scale', '${config.scale}'),
      ('sub-pos', '${config.verticalPos}'),
      ('sub-fonts-dir', _siblingFontsDirectory(item, config)),
    ]) {
      if (!_isCurrentMediaSession(generation)) return;
      await _setSubtitleProperty(name, value);
    }
  }

  Future<void> _updatePlaybackPreference(
    PlaybackPreferences Function(PlaybackPreferences current) update,
  ) async {
    if (_disposed) return;
    await _settingsStore.updatePlaybackPreferences((current) {
      if (_disposed) return current;
      final next = update(current);
      _playbackPreferences.value = next;
      return next;
    });
  }

  bool get _preferNvdecForAuto =>
      _gpuAdapters.any((adapter) => adapter.active && adapter.isNvidia);

  ResolvedHwdecPolicy _resolveHwdecPolicy() {
    final prefs = _playbackPreferences.value;
    final policy = resolvePlanBHwdecPolicy(
      hwdecEnabled: prefs.hwdecEnabled,
      preferredMode: prefs.hwdecMode,
      enhancementActive: enhancementCoordinator.requiresHwdecLock,
      preferNvdecForAuto: _preferNvdecForAuto,
    );
    if (policy.forcedByEnhancement) return policy;
    final decision = resolveHwdecForAdapters(policy.effectiveMpvHwdec, _gpuAdapters);
    return ResolvedHwdecPolicy(
      effectiveMpvHwdec: decision.hwdec,
      forcedByEnhancement: false,
    );
  }

  Future<void> _applyHwdecPolicy() {
    Future<void> apply() async {
      if (_disposed) return;
      final policy = _resolveHwdecPolicy();
      final value = policy.effectiveMpvHwdec;
      if (_effectiveHwdec.isNotEmpty && _effectiveHwdec != value) {
        final backend = playerBackend;
        if (backend is LibmpvPlanBPlayerBackend) {
          await backend.setHwdec(
            value,
            waitForDecoder: policy.forcedByEnhancement,
          );
        } else {
          await backend.setEngineProperty('hwdec', value);
        }
        _effectiveHwdec = value;
      }
      if (!_disposed &&
          (_hwdecPolicy.value.effectiveMpvHwdec != value ||
          _hwdecPolicy.value.forcedByEnhancement != policy.forcedByEnhancement)) {
        _hwdecPolicy.value = policy;
      }
    }

    final previous = _hwdecWrite;
    final write = previous == null ? apply() : previous.then((_) => apply());
    late final Future<void> settled;
    void clearWrite() {
      if (identical(_hwdecWrite, settled)) _hwdecWrite = null;
    }
    settled = write.then<void>((_) => clearWrite(), onError: (Object _) => clearWrite());
    _hwdecWrite = settled;
    return write;
  }

  Future<void> _applyHwdecPolicyIfAvailable({bool publishGlobally = true}) async {
    try {
      await _applyHwdecPolicy();
    } catch (_) {
      _publishToast(
        '无法恢复硬件解码设置',
        kind: VelaToastKind.error,
        publishGlobally: publishGlobally,
      );
    }
  }

  Future<void> setVideoAspectPreset(VideoAspectPreset preset) {
    final write = (_aspectWrite ?? Future<void>.value()).then((_) async {
      if (_disposed || !_initialized) return;
      final backend = playerBackend;
      if (backend is LibmpvPlanBPlayerBackend) {
        await backend.setVideoAspectPreset(preset);
      }
      if (!_disposed) _aspectPreset.value = preset;
    });
    _aspectWrite = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  void _pauseIfMinimized() {
    if (!_windowState.isMinimized || !_playbackPreferences.value.pauseOnMinimize ||
        !_playbackState.isPlaying || _pausingForMinimize) {
      return;
    }
    _pausingForMinimize = true;
    unawaited(playerBackend.pause().then<void>(
      (_) => _pausingForMinimize = false,
      onError: (Object _) { _pausingForMinimize = false; },
    ));
  }

  Future<void> setAllowSpeedWithEnhancement(bool enabled) async {
    if (_disposed || _allowSpeedWithEnhancement == enabled) return;
    _allowSpeedWithEnhancement = enabled;
    notifyListeners();
    // Turning the permission off while >1x is running is an explicit user
    // action: converge immediately and announce once.
    _enforceSpeedLock(announce: true);
    await _settingsStore.setAllowSpeedWithEnhancement(enabled);
  }

  /// Single synchronous gate converging playback to 1.0x while the speed lock
  /// is engaged. [announce] is only true for explicit user actions; silent
  /// auto-next / queue paths must never toast (seamless playback red line).
  void _enforceSpeedLock({bool announce = false, bool publishGlobally = true}) {
    if (_disposed || !speedLocked) return;
    final rate = _playbackState.rate;
    if ((rate - 1.0).abs() < 0.001) return;
    unawaited(audioCoordinator.setPlaybackRate(1.0));
    if (announce) _announceSpeedLock(publishGlobally: publishGlobally);
  }

  /// Once-per-session conservative drop warning when the user allowed speed
  /// with enhancement and telemetry crosses the threshold at >1x.
  void _maybeWarnSpeedDrops(PlaybackTelemetry t) {
    if (activeSlotSpec.isPurePostProcess) return;
    if (!SpeedLockPolicy.shouldWarnSpeedDrops(
      activeSlot: activeSlot,
      allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
      rate: _playbackState.rate,
      frameDropCount: t.frameDropCount,
      decoderFrameDropCount: t.decoderFrameDropCount,
      alreadyWarned: _speedDropWarningShown,
    )) {
      return;
    }
    _speedDropWarningShown = true;
    pushToast(
      '倍速 + 增强出现掉帧',
      subtitle: '建议降低倍速或切回纯超分/直通档位',
      kind: VelaToastKind.warning,
      duration: const Duration(seconds: 6),
    );
  }

  QualitySlotSpec get activeSlotSpec => enhancementCoordinator.activeSlotSpec;

  /// Computes smooth current playback position at display refresh rate.
  Duration get interpolatedPosition =>
      _clockPll.positionAt(_playbackStopwatch.elapsedMicroseconds);

  static bool _tracksEqual(List<TrackInfo> a, List<TrackInfo> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.type != y.type ||
          x.title != y.title ||
          x.language != y.language ||
          x.codec != y.codec ||
          x.isDefault != y.isDefault ||
          x.isSelected != y.isSelected ||
          x.isExternal != y.isExternal) {
        return false;
      }
    }
    return true;
  }

  Duration _clampClockPosition(Duration position) {
    if (position < Duration.zero) return Duration.zero;
    final duration = _playbackState.duration;
    if (duration > Duration.zero && position > duration) return duration;
    return position;
  }

  /// [dismissEmptyStartup] defers native initialization for an empty shell.
  /// It returns true if it removed a startup overlay that was still visible.
  Future<void> initialize({
    List<String> startupArgs = const <String>[],
    bool Function()? dismissEmptyStartup,
  }) {
    if (_disposed) return Future<void>.value();
    final service = _startupService;
    if (service is LocalStartupService) service.startAccepting();
    if (startupArgs.isNotEmpty) {
      return _startupOpen ??=
          _openStartupPaths(SingleInstanceLaunchPayload(startupArgs));
    }
    if (dismissEmptyStartup != null && _backendWarmup == null) {
      _dismissEmptyStartup = dismissEmptyStartup;
      return _startupSetup ??= _prepareStartup();
    }
    return ensureBackendWarmedUp();
  }

  void dispatchForwardedLaunch(SingleInstanceLaunchPayload payload) {
    if (!_disposed) unawaited(_openStartupPaths(payload));
  }

  /// Shares backend and initial filter setup between idle warm-up and opens.
  Future<void> ensureBackendWarmedUp() {
    if (_disposed || _updateShutdown != null) return Future<void>.value();
    return _backendWarmup ??= _warmUpBackend();
  }

  Future<void> _openStartupPaths(SingleInstanceLaunchPayload payload) async {
    try {
      await _startupService.dispatch(payload);
    } catch (error) {
      _reportInitializationError(error);
    }
  }

  Future<void> _prepareStartup() async {
    try {
      _subscribeForStartup();
      await Future.wait([historyStore.load(), _danmakuBlockRuleStore.load()]);
      if (!_disposed) notifyListeners();
    } catch (error) {
      _reportInitializationError(error);
    } finally {
      _startupPrepared = true;
    }
  }

  void _subscribeForStartup() {
    // Warm the cached danmaku episode bindings without blocking startup: the
    // read is file I/O, and `initialize()` must stay free of awaits that a
    // `flutter_test` fake-async zone cannot pump. Bindings only save a
    // discovery round-trip, so a cold miss is harmless.
    final bindingCache = _danmakuBindingCache;
    if (bindingCache is DiskDanmakuBindingStore) {
      bindingCache.warmUp();
    }

    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost) {
      host.onGeometrySettled = () {
        if (_disposed) return;
        _windowGeometryRevision++;
        _scheduleWindowBoundsSave();
        notifyListeners();
      };
      host.onCloseRequested = closeWindow;
      _startupSurfaceHost = host;
    }

    _subs.add(
      playerBackend.surfaceHost.windowStateStream.listen((ws) {
        if (_disposed) return;
        final wasMaximized = _windowState.isMaximized;
        _windowState = ws;
        if (ws.isMinimized) cancelHoldCompare();
        _pauseIfMinimized();
        if (wasMaximized != ws.isMaximized) _scheduleWindowBoundsSave();
        notifyListeners();
      }),
    );

    _subs.add(
      playerBackend.stateStream.listen((state) {
        if (_disposed) return;
        // media_kit emits completed=true, then buffering=false; the backend
        // maps that trailing event to paused and would erase the end state.
        // Latch completed until a new open/play/idle/error transition.
        if (state.status == PlaybackStatus.completed) {
          _completionLatched = true;
        } else if (state.status == PlaybackStatus.opening ||
            state.status == PlaybackStatus.idle ||
            state.status == PlaybackStatus.playing ||
            state.status == PlaybackStatus.error) {
          _completionLatched = false;
        }
        final prev = _playbackState;
        final effectiveState =
            _completionLatched && state.status != PlaybackStatus.completed
                ? state.copyWith(status: PlaybackStatus.completed)
                : state;
        _playbackState = effectiveState;
        _wakeLock.setPlaybackActive(effectiveState.isPlaying);
        _maybeRunSleepTimer();
        if (effectiveState.isPlaying && !prev.isPlaying) _pauseIfMinimized();
        _playbackPositionNotifier.value = effectiveState;
        if (_backendOpeningGeneration == _mediaSessionGeneration &&
            state.currentUri == _backendOpeningUri) {
          if (state.status == PlaybackStatus.error) {
            _backendOpeningError = state.errorMessage ?? '播放引擎无法打开媒体';
            _finishOpening();
          } else if (state.isPlaying && state.position > _backendStartPosition) {
            _finishOpening();
          }
        }

        final clockChanged = effectiveState.position != prev.position ||
            effectiveState.status != prev.status ||
            effectiveState.rate != prev.rate ||
            effectiveState.duration != prev.duration;
        if (clockChanged) {
          _clockPll.updateSample(
            samplePosition: effectiveState.position,
            monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
            rate: effectiveState.rate,
            isPlaying: effectiveState.isPlaying,
            duration: effectiveState.duration,
          );
        }
        if (_currentItemIsOpen &&
            _backendOpeningGeneration == _mediaSessionGeneration) {
          if (state.status == PlaybackStatus.idle ||
              state.status == PlaybackStatus.error) {
            cancelHoldCompare();
            _resetChapterState();
          } else if (state.currentUri == _backendOpeningUri && clockChanged) {
            if (_chapterJson != null && state.duration != _chapterDuration) {
              _publishChapters(_chapterJson, state.duration);
            }
            _updateChapterSelection(effectiveState);
          }
        }
        // Defensive read-back gate: external rate changes (mpv IPC / scripts)
        // bypass [setRate], so converge silently through the same lock gate
        // whenever a locked read-back reports >1.0x. Once the backend reports
        // 1.0x again the guard no longer fires — no setRate/stateStream loop.
        if (effectiveState.rate != prev.rate) {
          audioCoordinator.onPlaybackRateChanged(effectiveState.rate);
        }
        if (speedLocked && effectiveState.rate > 1.0) {
          _enforceSpeedLock();
        }
        final previousBuckets = _densityBuckets;
        final pipeline = danmakuPipeline;
        if (pipeline is VelaDanmakuPipeline) {
          pipeline.setPlaybackRate(effectiveState.rate);
          pipeline.updateMediaDuration(state.duration);
          _densityBuckets = pipeline.currentDensityBuckets;
        }
        final bucketsChanged = !identical(previousBuckets, _densityBuckets);
        _maybePersistProgress();

        final structuralChanged = effectiveState.status != prev.status ||
            effectiveState.currentUri != prev.currentUri ||
            effectiveState.duration != prev.duration ||
            effectiveState.rate != prev.rate ||
            effectiveState.errorMessage != prev.errorMessage ||
            !_tracksEqual(effectiveState.tracks, prev.tracks) ||
            bucketsChanged;
        if (structuralChanged) {
          if (_currentItemIsOpen && !_tracksEqual(effectiveState.tracks, prev.tracks)) {
            unawaited(_restoreSeriesTracks(_mediaSessionGeneration));
          }
          notifyListeners();
        }
      }),
    );

    _subs.add(
      playerBackend.telemetryStream.listen((t) {
        if (_disposed) return;
        _telemetry = t;
        _telemetryNotifier.value = t;
        _maybeWarnSpeedDrops(t);
      }),
    );

    enhancementCoordinator.attach();
    _subs.add(
      playerBackend.logStream.listen((entry) {
        if (_disposed) return;
        final isEnhancementLog = enhancementCoordinator.handleBackendLog(entry);
        final isAudioLog = audioCoordinator.handleBackendLog(entry);
        if (entry.level.index >= runtimeConfig.mpvLogLevel.index) {
          _logs.add(entry);
          if (_logs.length > 300) {
            _logs.removeRange(0, _logs.length - 300);
          }
          if (!isEnhancementLog && !isAudioLog) notifyListeners();
        }
      }),
    );

    _subs.add(
      danmakuPipeline.sourcesStream.listen((sources) {
        if (_disposed) return;
        _danmakuSources = sources;
        final pipeline = danmakuPipeline;
        if (pipeline is VelaDanmakuPipeline) {
          _densityBuckets = pipeline.currentDensityBuckets;
        }
        _danmakuSettingsChanges.value++;
        notifyListeners();
      }),
    );

    if (_droppedFilesStream != null) {
      _subs.add(
        _droppedFilesStream.listen((paths) {
          unawaited(handleDroppedPaths(paths));
        }),
      );
    }
  }

  Future<void> _warmUpBackend() async {
    final dismissEmptyStartup = _dismissEmptyStartup;
    _dismissEmptyStartup = null;
    final host = playerBackend.surfaceHost;
    try {
      if (dismissEmptyStartup?.call() == true && host is Win32PlanBSurfaceHost) {
        // An early open interrupted the animation. Present that change before
        // the native backend can begin synchronous work on the UI isolate.
        await SchedulerBinding.instance.endOfFrame;
      }
    } catch (error) {
      _reportInitializationError(error);
    }

    var backendReady = false;
    try {
      if (!_startupPrepared) await (_startupSetup ??= _prepareStartup());
      if (_disposed) return;

      await _settingsStore.load();
      if (_disposed) return;
      _calibrateRuntimePreferences();
      await audioCoordinator.load();
      if (_disposed) return;
      _playbackPreferences.value = _settingsStore.playbackPreferences;
      final libmpvPath = runtimeConfig.resolveLibmpvPath();
      if (host is Win32PlanBSurfaceHost) {
        final adapters = await host.queryGpuAdapters();
        if (_disposed) return;
        if (adapters.isNotEmpty) {
          _gpuAdapters = adapters;
        }
        final preference = _playbackPreferences.value;
        final policy = resolvePlanBHwdecPolicy(
          hwdecEnabled: preference.hwdecEnabled,
          preferredMode: preference.hwdecMode,
          enhancementActive: false,
          preferNvdecForAuto: _preferNvdecForAuto,
        );
        final decision = resolveHwdecForAdapters(policy.effectiveMpvHwdec, _gpuAdapters);
        if (decision.changed) {
          pushToast(
            '已启用软件解码',
            subtitle: decision.fallbackReason,
            kind: VelaToastKind.warning,
            duration: const Duration(seconds: 7),
          );
        }
      }
      final hwdec = _resolveHwdecPolicy().effectiveMpvHwdec;
      final backendConfig = PlayerBackendConfig.windowsPlanB(
        libmpvPath: libmpvPath,
        hwdec: hwdec,
        logLevel: runtimeConfig.mpvLogLevel,
      );

      await playerBackend.initialize(backendConfig);
      if (_disposed) return;
      _effectiveHwdec = hwdec;
      backendReady = true;
      await audioCoordinator.applyOnBackendReady();
      if (_disposed) return;
      _nativeWid = await host.acquireNativeHandle();
      if (_disposed) return;
      _windowState = host.currentWindowState;

      await enhancementCoordinator.initialize(
        runtimeConfig.toQualityRuntimeConfig(),
        _gpuAdapters,
      );
      if (_disposed) return;

      _initialized = true;
      await _applyHwdecPolicyIfAvailable();
      if (_disposed) return;
      _statusMessage = 'Plan B 就绪 · Vulkan wid=${_nativeWid ?? 0}';
      notifyListeners();
    } catch (error) {
      // Optional quality setup can fail after libmpv is ready to play at S0.
      _initialized = backendReady && !_disposed;
      _reportInitializationError(error);
    }
  }

  void _reportInitializationError(Object error) {
    if (_disposed) return;
    _initError = '$error';
    _statusMessage = '初始化异常：$error';
    notifyListeners();
  }

  void pushToast(
    String title, {
    String? subtitle,
    VelaToastKind kind = VelaToastKind.info,
    Duration duration = const Duration(milliseconds: 2800),
  }) => _publishToast(
    title, subtitle: subtitle, kind: kind, duration: duration,
    publishGlobally: true,
  );

  void _publishToast(
    String title, {
    String? subtitle,
    VelaToastKind kind = VelaToastKind.info,
    Duration duration = const Duration(milliseconds: 2800),
    bool publishGlobally = false,
  }) {
    if (_disposed) return;
    _statusMessage =
        subtitle != null && subtitle.trim().isNotEmpty ? '$title · $subtitle' : title;
    _toast.value = VelaToastMessage(
      id: ++_toastSequence,
      title: title,
      subtitle: subtitle,
      kind: kind,
      duration: duration,
    );
    if (publishGlobally) notifyListeners();
  }

  /// Opens the manual danmaku search-and-bind modal pre-filled with the
  /// parsed series title of the active media.
  void openManualDanmakuSearch({bool automatic = false}) {
    if (_disposed) return;
    final item = _currentItem;
    var keyword = _currentIdentity?.series.title ?? '';
    if (keyword.trim().isEmpty && item != null) {
      keyword = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        p.basenameWithoutExtension(item.locator),
      ).title;
    }
    _suggestedSearchKeyword = keyword.trim();
    _lastSearchPromptAuto = automatic;
    _danmakuSearchPromptVersion++;
    notifyListeners();
  }

  /// Streams anime search candidates from the sidecar.
  ///
  /// [onPartialResults] receives one batch per endpoint as soon as that
  /// endpoint settles. It is forwarded untouched and deliberately never calls
  /// [`notifyListeners`]: streaming state belongs to the search dialog's own
  /// `setState`, and notifying here would rebuild the whole stage (including
  /// the Plan B host sync) once per endpoint.
  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.searchSidecarAnime(
        keyword,
        onPartialResults: onPartialResults,
      );
    }
    return const <DanmuAnimeSearchResult>[];
  }

  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(
    String bangumiId, {
    String? serverUrl,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.fetchSidecarEpisodes(bangumiId, serverUrl: serverUrl);
    }
    return const <DanmuEpisodeInfo>[];
  }

  Future<bool> bindDanmakuEpisode({
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline) return false;
    final item = _currentItem;
    final episodeKey = _currentIdentity?.episodeKey ?? item?.id ?? 'default-session';
    final res = await pipeline.bindSidecarEpisode(
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      mediaDuration: _playbackState.duration,
    );
    if (bangumiId != null && bangumiId > 0) {
      _confirmBangumiIdentity(bangumiId);
    }
    _danmakuSources = res.sources;
    _densityBuckets = res.densityBuckets;
    if (res.totalMergedCount > 0) {
      // A manual pick must survive the next auto-load even when the automatic
      // hash/filename match would resolve to a different episode. Persistence is
      // fire-and-forget: a slow disk must never delay closing the dialog or the
      // success toast.
      unawaited(
        _rememberManualDanmakuBinding(
          episodeId: episodeId,
          label: label,
          serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
          serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
        ),
      );
      unawaited(
        _pushClassicDanmaku(
          episodeId,
          label,
          serverUrl: pipeline.lastMatchedServerUrl,
        ),
      );
      pushToast(
        '弹幕绑定成功（共 ${res.totalMergedCount} 条）',
        subtitle: label,
        kind: VelaToastKind.success,
      );
      return true;
    }
    pushToast(
      '该分集暂无可用弹幕',
      subtitle: label,
      kind: VelaToastKind.warning,
    );
    return false;
  }

  /// Persists an explicit user binding as `isManual: true` so it outranks (and
  /// is never overwritten by) an automatically matched binding for the same
  /// episode.
  Future<void> _rememberManualDanmakuBinding({
    required int episodeId,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final item = _currentItem;
    final identity = _currentIdentity;
    if (item == null) return;
    final key = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: identity?.episodeKey ?? item.id,
    );
    if (!key.isValid) return;
    final now = DateTime.now();
    try {
      await _persistDanmakuBinding(
        DanmakuEpisodeBinding(
          mediaCanonicalId: key.mediaCanonicalId,
          episodeKey: key.episodeKey,
          episodeId: episodeId,
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          updatedAt: now,
          isManual: true,
        ),
        identity,
      );
      final seriesStore = _seriesBindingStore;
      if (bangumiId != null && bangumiId > 0 && seriesStore != null) {
        final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
          p.basenameWithoutExtension(item.locator),
        );
        final seriesKey = _resolveSeriesKey(
          item,
          identity,
          fallbackTitle: parsedName.title,
        );
        if (seriesKey.isNotEmpty) {
          final resolvedBangumiTitle = (bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: bangumiId,
              bangumiTitle: resolvedBangumiTitle.isNotEmpty
                  ? resolvedBangumiTitle
                  : label,
              serverUrl: serverUrl,
              serverLabel: serverLabel,
              updatedAt: now,
              isManual: true,
            ),
          );
        }
      }
    } catch (_) {
      // Losing the cache write must never fail an otherwise successful bind.
    }
  }

  /// Denoising aggressiveness for the three-layer danmaku deduplicator.
  ///
  /// This is the frozen entry point for the settings UI: it routes through
  /// [updateDanmakuFilter] so `DanmakuFilterConfig.deduplicate` and
  /// `dedupStrength` stay in sync via `copyWith`.
  Future<void> setDanmakuDedupStrength(DanmakuDedupStrength strength) async {
    await updateDanmakuFilter(
      (config) => config.copyWith(dedupStrength: strength),
    );
  }

  /// Currently effective deduplication aggressiveness.
  DanmakuDedupStrength get danmakuDedupStrength =>
      danmakuFilterConfig.effectiveDedupStrength;
  /// Syncs the Flutter stage hole rectangle to the Plan B Win32 video host.
  Future<void> syncStageBounds(Rect logicalRect, double devicePixelRatio) async {
    if (_disposed) return;
    _lastStageRect = logicalRect;
    _lastStageDpr = devicePixelRatio;
    await playerBackend.surfaceHost.syncStageRect(
      SurfaceRect(
        left: logicalRect.left,
        top: logicalRect.top,
        width: logicalRect.width,
        height: logicalRect.height,
      ),
      devicePixelRatio,
      visible: _mediaVisible ||
          _stageOpeningGeneration == _mediaSessionGeneration,
    );
  }

  /// Opens a video via native OS file picker.
  Future<void> pickAndOpenLocalVideo() async {
    if (_disposed || enhancementCoordinator.busy) return;
    final provider = mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      final generation = _mediaSessionGeneration;
      final path = await provider.pickLocalVideoPath();
      if (path != null && _isCurrentMediaSession(generation)) {
        await openMediaItem(provider.createLocalPlaybackItem(path));
      }
    }
  }

  static const _externalAudioExtensions = {
    '.flac', '.mka', '.aac', '.mp3', '.ogg', '.opus', '.wav',
  };

  /// Expands directories before handing the selection to the existing open path.
  Future<void> handleDroppedPaths(List<String> rawPaths) =>
      _enqueueLocalPaths(rawPaths, expandFolders: true);

  Future<void> _enqueueLocalPaths(
    List<String> rawPaths, {
    required bool expandFolders,
  }) {
    if (_disposed || rawPaths.isEmpty) return Future<void>.value();
    final paths = List<String>.of(rawPaths);
    final previous = _localDropTail;
    Future<void> consume() async {
      if (_disposed) return;
      var needsExpansion = expandFolders;
      if (needsExpansion && paths.length == 1) {
        final path = paths.single.trim().replaceAll('\\', '/');
        if (!path.startsWith('//')) {
          // Keep the single-file drop responsive. Only stat the path here;
          // all directory traversal happens on the worker isolate.
          needsExpansion = FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.directory;
        }
      }
      final selection = needsExpansion ? await expandDroppedPaths(paths) : null;
      if (_disposed) return;
      await _openLocalSelection(
        selection?.paths ?? paths,
        expandedDirectory: selection?.expandedDirectory ?? false,
      );
    }

    final next = previous == null ? consume() : previous.then((_) => consume());
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    _localDropTail = settled;
    return next.whenComplete(() {
      if (identical(_localDropTail, settled)) _localDropTail = null;
    });
  }

  Future<void> _openLocalSelection(
    List<String> rawPaths, {
    required bool expandedDirectory,
  }) async {
    final videos = <String>[];
    final danmakuPaths = <String>[];
    final subtitlePaths = <String>[];
    final audioPaths = <String>[];

    for (final raw in rawPaths) {
      final cleaned = raw.trim();
      if (cleaned.isEmpty) continue;
      if (LocalFileMediaSourceProvider.isSupportedVideoPath(cleaned)) {
        videos.add(cleaned.replaceAll('\\', '/'));
      } else if (LocalFileMediaSourceProvider.isSupportedDanmakuPath(cleaned)) {
        danmakuPaths.add(cleaned);
      } else {
        final ext = p.extension(cleaned).toLowerCase();
        if (LocalFileMediaSourceProvider.subtitleExtensions.contains(ext)) {
          subtitlePaths.add(cleaned);
        } else if (_externalAudioExtensions.contains(ext)) {
          audioPaths.add(p.normalize(cleaned).replaceAll('\\', '/'));
        }
      }
    }

    var generation = _mediaSessionGeneration;
    if (videos.isNotEmpty) {
      videos.sort(compareLocalDropPaths);
      final first = videos.first;
      final existing = localQueueSnapshot();
      final useExplicitQueue = expandedDirectory || videos.length > 1;
      final seen = <String>{};
      final queue = useExplicitQueue
          ? existing.mergeLocalFiles(
              videos
                  .where((path) => seen.add(localQueuePathKey(path)))
                  .take(maxLocalDropVideos)
                  .map(_localQueueEntry),
              pathKey: localQueuePathKey,
            )
          : null;
      final current = existing.current?.localPath;
      if (queue != null &&
          current != null &&
          localQueuePathKey(current) == localQueuePathKey(first) &&
          _hasCurrentMedia(generation)) {
        if (!identical(queue, existing)) {
          _setLocalPlaylist(queue.entries.map((entry) => entry.localPath!), current);
          notifyListeners();
        }
      } else {
        final pending = _openMediaItem(_localPlaybackItem(first), localQueue: queue);
        final openedGeneration = _mediaSessionGeneration;
        await pending;
        // A busy controller can decline the video open without changing media.
        if (openedGeneration == generation) return;
        generation = openedGeneration;
      }
    }
    if (!_isCurrentMediaSession(generation)) return;

    if (danmakuPaths.isNotEmpty) {
      await _pendingDanmakuLoad;
      if (!_isCurrentMediaSession(generation)) return;
      final pipeline = danmakuPipeline;
      if (pipeline is VelaDanmakuPipeline) {
        for (final dmPath in danmakuPaths) {
          if (!_isCurrentMediaSession(generation)) return;
          await pipeline.attachLocalDanmakuFile(dmPath);
        }
        if (!_isCurrentMediaSession(generation)) return;
        pushToast(
          '已挂载本地弹幕（${danmakuPaths.length} 个文件）',
          subtitle: p.basename(danmakuPaths.first),
          kind: VelaToastKind.success,
        );
      }
    }

    if (subtitlePaths.isEmpty && audioPaths.isEmpty) return;
    await _serializeMediaTransition(() async {
      if (!_hasCurrentMedia(generation)) return;
      for (final path in subtitlePaths) {
        if (!_hasCurrentMedia(generation)) return;
        try {
          await _attachSubtitles([path], generation);
          if (!_hasCurrentMedia(generation)) return;
          pushToast(
            '已加载外挂字幕',
            subtitle: p.basename(path),
            kind: VelaToastKind.success,
          );
        } catch (_) {
          if (!_hasCurrentMedia(generation)) return;
          _publishToast('无法加载外挂字幕', kind: VelaToastKind.error);
        }
      }
      for (final path in audioPaths) {
        if (!_hasCurrentMedia(generation)) return;
        _manuallySelectedTracks.add(TrackType.audio);
        try {
          await playerBackend.sendEngineCommand(['audio-add', path, 'select']);
          if (!_isCurrentMediaSession(generation)) return;
          _publishToast(
            '已加载外挂音轨',
            subtitle: p.basename(path),
            kind: VelaToastKind.success,
          );
        } catch (_) {
          if (!_isCurrentMediaSession(generation)) return;
          _publishToast('无法加载外挂音轨', kind: VelaToastKind.error);
        }
      }
    });
  }

  MediaItem _localPlaybackItem(String path, {RecentWatchEntry? recent}) {
    final provider = mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      return provider.createLocalPlaybackItem(path);
    }
    return MediaItem(
      id: recent?.episodeKey ?? path,
      providerId: provider.providerId,
      kind: MediaSourceKind.localFile,
      displayTitle: recent?.displayTitle ?? p.basename(path),
      locator: path,
    );
  }

  /// Opens a [RecentWatchEntry] from the empty-home card list.
  Future<void> openRecentEntry(RecentWatchEntry entry) => homeShelf.open(entry);

  Future<void> _openRecentEntry(RecentWatchEntry entry) =>
      _openMediaItem(_localPlaybackItem(entry.locator, recent: entry), recent: entry);

  int? _resumeSlotFor(RecentWatchEntry entry) {
    final requestedSlot = entry.lastSlot;
    final resumeSlot = resolveResumeSlot(
      requestedSlot,
      qualityEngine.availableSlots,
    );
    if (shouldAnnounceExperimentalResumeFallback(
      resolvedSlot: resumeSlot,
      requestedSlot: requestedSlot,
      activeSlot: qualityEngine.activeSlot,
    )) {
      pushToast(
        '实验槽位不会自动恢复',
        subtitle: '保持当前画质档位',
        kind: VelaToastKind.info,
      );
    }
    if (shouldAnnounceUnknownResumeFallback(
      resolvedSlot: resumeSlot,
      requestedSlot: requestedSlot,
      activeSlot: qualityEngine.activeSlot,
    )) {
      pushToast(
        '记录的画质槽位不可用',
        subtitle: '已回落 S0 原画直通',
        kind: VelaToastKind.info,
      );
    }
    return resumeSlot;
  }

  Future<void> removeRecentEntry(String locator) => homeShelf.remove(locator);

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => _openMediaItem(item, preferredSlot: preferredSlot, showToast: showToast);

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && generation == _mediaSessionGeneration;

  int _advanceMediaSession() {
    final generation = ++_mediaSessionGeneration;
    audioCoordinator.advanceMediaGeneration(generation);
    return generation;
  }

  bool _hasCurrentMedia(int generation) =>
      _isCurrentMediaSession(generation) &&
      _currentItemIsOpen &&
      _backendOpeningGeneration == generation &&
      _playbackState.status != PlaybackStatus.idle &&
      _playbackState.status != PlaybackStatus.error;

  void _finishOpening() {
    if (_openingMediaNotifier.value.isOpening) {
      _openingMediaNotifier.value = const MediaOpeningState();
    }
  }

  Future<void> _serializeMediaTransition(Future<void> Function() operation) {
    final previous = _mediaTransition;
    final next = previous == null ? operation() : previous.then((_) => operation());
    _mediaTransition = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _revealPlaybackStage(int generation) async {
    if (_mediaVisible) return;
    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost &&
        (_lastStageRect == null || _lastStageRect!.isEmpty)) {
      await SchedulerBinding.instance.endOfFrame;
      if (!_isCurrentMediaSession(generation)) return;
      if (_lastStageRect == null || _lastStageRect!.isEmpty) {
        throw StateError('播放舞台尚未就绪');
      }
    }
    final rect = _lastStageRect;
    final dpr = _lastStageDpr;
    _stageOpeningGeneration = generation;
    try {
      if (rect != null && dpr != null) await syncStageBounds(rect, dpr);
      if (!_isCurrentMediaSession(generation)) return;
      // The existing opaque home stays in place until the native host is ready.
      _mediaVisible = true;
      notifyListeners();
      if (host is Win32PlanBSurfaceHost) {
        await SchedulerBinding.instance.endOfFrame;
      }
    } finally {
      _stageOpeningGeneration = null;
    }
  }

  Future<void> _openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
  }) async {
    if (_disposed || enhancementCoordinator.busy || _updateShutdown != null || _windowClose != null) {
      return;
    }
    cancelHoldCompare();
    final hadDirectHistory = historyStore.findByLocator(item.locator) != null;
    _manualSeekSinceOpen = false;
    _openedWithoutDirectHistory = !hadDirectHistory;
    _exactInheritanceHit = false;
    _bangumiInheritanceTried = false;
    _confirmedBangumiId = null;
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
    final generation = _advanceMediaSession();
    unawaited(setSleepTimerAction(SleepTimerAction.off));
    _openingMediaNotifier.value = MediaOpeningState(
      isOpening: true,
      displayTitle: item.displayTitle,
      phaseLabel: '正在打开',
    );
    enhancementCoordinator.resetRangeRetry();
    _danmakuAutoLoad.cancelActive();
    _pendingDanmakuLoad = null;

    final provider = mediaProvider;
    final localProvider = provider is LocalFileMediaSourceProvider &&
            item.kind == MediaSourceKind.localFile
        ? provider
        : null;
    Future<MediaEpisodeIdentity?>? identity;
    Future<List<String>>? playlist;
    String? initialDisplayKey;
    var opened = false;

    try {
      await _serializeMediaTransition(() async {
        if (!_isCurrentMediaSession(generation)) return;
        if (recent != null && !await File(item.locator).exists()) {
          if (!_isCurrentMediaSession(generation)) return;
          pushToast('文件不存在或已移动', subtitle: item.locator, kind: VelaToastKind.error);
          return;
        }
        if (!_isCurrentMediaSession(generation)) return;

        await _persistCurrentWatchProgress(force: true);
        if (!_isCurrentMediaSession(generation)) return;
        _completionLatched = false;
        _danmakuLoadStartedForCurrentItem = false;
        _currentItem = item;
        _currentItemIsOpen = false;
        _resetChapterState();
        _manuallySelectedTracks.clear();
        _appliedTrackMemory.clear();
        _currentIdentity = item.episodeIdentity;
        _resetDisplayInfos();
        initialDisplayKey = _primeDisplayInfo(item.locator, identity: item.episodeIdentity);
        _statusMessage = '正在打开 ${item.displayTitle}…';

        identity = _resolveOpeningIdentity(item).then<MediaEpisodeIdentity?>(
          (value) => value, onError: (Object _) => null,
        );
        if (localQueue == null) playlist = _findLocalPlaylist(item, localProvider);
        if (localProvider != null) {
          unawaited(_discoverOpeningSubtitles(localProvider, item.locator, generation));
        }
        final pipeline = danmakuPipeline;
        if (pipeline is VelaDanmakuPipeline) {
          // Publishes the media/danmaku-visibility gate before the danmaku
          // loader runs; the pipeline starts the sidecar only when both allow
          // remote queries (low-memory mode keeps it off).
          unawaited(pipeline.updatePlaybackActivity(
            mediaActive: true,
            danmakuEnabled: _danmakuVisible,
          ));
        }

        final host = playerBackend.surfaceHost;
        if (host is Win32PlanBSurfaceHost) {
          await _revealPlaybackStage(generation);
        }
        if (!_isCurrentMediaSession(generation)) return;
        if (!_initialized) await ensureBackendWarmedUp();
        if (!_isCurrentMediaSession(generation)) return;
        if (!_initialized) throw StateError(_initError ?? '播放器初始化失败');
        if (host is! Win32PlanBSurfaceHost) {
          await _revealPlaybackStage(generation);
          if (!_isCurrentMediaSession(generation)) return;
        }

        final slot = recent != null ? _resumeSlotFor(recent) : preferredSlot;
        final resolved = localProvider?.resolveLocalPlaybackStart(item) ??
            await provider.resolvePlayable(item);
        if (!_isCurrentMediaSession(generation)) return;
        final preferences = _playbackPreferences.value;
        final request = item.kind == MediaSourceKind.localFile &&
                !preferences.autoResumeLastPosition
            ? MediaOpenRequest(
                uri: resolved.uri,
                headers: resolved.headers,
                autoPlay: resolved.autoPlay,
                externalSubtitles: resolved.externalSubtitles,
              )
            : resolved;
        await setVideoAspectPreset(preferences.defaultAspectPreset);
        final backend = playerBackend;
        if (backend is LibmpvPlanBPlayerBackend) {
          await backend.setPreferredTrackLanguages(preferences);
        }
        if (!_isCurrentMediaSession(generation)) return;

        _clockPll.hardSync(
          position: Duration.zero,
          monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
          rate: _playbackState.rate,
          isPlaying: false,
          duration: Duration.zero,
        );
        final enhancementControlled = enhancementCoordinator.controlsMediaOpen;
        if (enhancementControlled && qualityEngine.activeSlot != 0) {
          await enhancementCoordinator.switchEngineSlot(
            0,
            isCurrent: () => _isCurrentMediaSession(generation),
          );
          if (!_isCurrentMediaSession(generation)) return;
        }

        enhancementCoordinator.clearFilterFailure();
        _backendOpeningGeneration = generation;
        _backendOpeningUri = request.uri;
        _backendOpeningError = null;
        _backendStartPosition = request.startPosition;
        await _resetEngineDelays(generation);
        if (!_isCurrentMediaSession(generation)) return;
        await _prepareSubtitlePresentation(item, generation);
        if (!_isCurrentMediaSession(generation)) return;
        await playerBackend.open(request);
        if (!_isCurrentMediaSession(generation)) return;
        final playbackError = _backendOpeningError;
        if (playbackError != null) throw StateError(playbackError);
        opened = true;
        _currentItemIsOpen = true;
        _maybeRunSleepTimer();
        unawaited(_loadChapters(generation, retryIfEmpty: true));
        _finishOpening();
        await _restoreSeriesTracks(generation);
        if (!_isCurrentMediaSession(generation)) return;

        if (host is Win32PlanBSurfaceHost) {
          await host.reassertStageRect();
          unawaited(Future<void>.delayed(const Duration(milliseconds: 350), () {
            if (_isCurrentMediaSession(generation)) {
              unawaited(host.reassertStageRect());
            }
          }));
          if (!_isCurrentMediaSession(generation)) return;
        }

        if (!enhancementControlled) {
          await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
          if (!_isCurrentMediaSession(generation)) return;
        }
        _enforceSpeedLock();
        await enhancementCoordinator.applyAfterOpen();
        if (_isCurrentMediaSession(generation)) _enforceSpeedLock();
      });

      if (!opened || !_isCurrentMediaSession(generation)) return;
      if (showToast) {
        pushToast('正在播放', subtitle: item.displayTitle, kind: VelaToastKind.info);
      }
      final resolvedIdentity = await identity;
      final paths = localQueue?.entries.map((entry) => entry.localPath!) ??
          await playlist;
      if (!_isCurrentMediaSession(generation)) return;
      final displayBangumiId =
          _displayInfoForItem(item, resolvedIdentity)?.bangumiSubjectId;
      final effectiveIdentity = displayBangumiId != null &&
              displayBangumiId > 0 &&
              resolvedIdentity != null
          ? _identityWithBangumiId(resolvedIdentity, displayBangumiId)
          : resolvedIdentity;
      _currentIdentity = effectiveIdentity;
      _setLocalPlaylist(paths ?? const <String>[], item.locator);
      _alignDisplayInfoToResolvedIdentity(item, initialDisplayKey!);
      if (!hadDirectHistory) {
        await _inheritExactIdentityEvidence(
          item,
          effectiveIdentity,
          generation,
        );
        if (!_isCurrentMediaSession(generation)) return;
      }
      if (displayBangumiId != null && displayBangumiId > 0) {
        _confirmBangumiIdentity(displayBangumiId);
      }
      await _persistCurrentWatchProgress(force: true);
      if (!_isCurrentMediaSession(generation)) return;

      _localDanmakuHintShown = false;
      _pendingDanmakuLoad = _loadDanmakuForCurrent(item, generation);
      unawaited(_pendingDanmakuLoad);
      unawaited(_refreshRecommendation());
      notifyListeners();
    } catch (error) {
      if (!_isCurrentMediaSession(generation)) return;
      _finishOpening();
      if (!opened && identical(_currentItem, item)) {
        await closeCurrentMedia();
        if (!_isCurrentMediaSession(generation + 1)) return;
      }
      pushToast('打开媒体失败', subtitle: '$error', kind: VelaToastKind.error);
    } finally {
      if (_isCurrentMediaSession(generation)) _finishOpening();
    }
  }

  Future<MediaEpisodeIdentity?> _resolveOpeningIdentity(MediaItem item) {
    final identity = item.episodeIdentity;
    if (identity != null) return Future.value(identity);
    if (item.kind == MediaSourceKind.localFile &&
        identityResolver is LocalFileMediaSourceProvider) {
      return _identifyLocalMedia(item.locator);
    }
    return identityResolver.resolveFromItem(item);
  }

  /// Restores progress and the recorded quality slot from the unique exact
  /// episode match when the opened path has no history of its own. Runs only
  /// until the user seeks, so a fast manual seek always wins over inheritance.
  Future<void> _inheritExactIdentityEvidence(
    MediaItem item,
    MediaEpisodeIdentity? identity,
    int generation, {
    MediaEpisodeMatchTier? requiredTier,
  }) async {
    if (identity == null || _manualSeekSinceOpen) return;
    final match = historyStore.findExactIdentityInheritance(
      identity,
      excludeLocator: item.locator,
    );
    if (match == null ||
        (requiredTier != null && match.tier != requiredTier) ||
        !_isCurrentMediaSession(generation)) {
      return;
    }
    final entry = match.entry;
    _exactInheritanceHit = true;
    _currentIdentity = _identityWithEvidence(identity, entry);

    if (!_playbackPreferences.value.autoResumeLastPosition) return;

    var resumeAt = entry.lastPosition;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : entry.duration;
    if (duration > const Duration(seconds: 30) &&
        resumeAt >= duration - const Duration(seconds: 15)) {
      resumeAt = Duration.zero;
    }
    if (resumeAt > Duration.zero && _currentItemIsOpen) {
      _pendingInheritedPosition = resumeAt;
      _pendingInheritedDuration = duration;
      try {
        await playerBackend.seek(resumeAt, exact: true);
      } catch (_) {
        // A rejected seek must not fail the open; the entry is still saved.
      }
      if (!_isCurrentMediaSession(generation)) return;
    }

    final slot = _resumeSlotFor(entry);
    if (slot != null &&
        slot != activeSlot &&
        !enhancementCoordinator.controlsMediaOpen) {
      await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
    }
  }

  /// Confirmed evidence from the inherited record fills the gaps; guessed
  /// fields are never synthesized here.
  static MediaEpisodeIdentity _identityWithEvidence(
    MediaEpisodeIdentity identity,
    RecentWatchEntry source,
  ) {
    final seriesKey = identity.series.seriesKey ?? source.seriesKey;
    final episodeNumber = identity.episodeNumber ?? source.episodeNumber;
    final bangumiId = identity.series.bangumiId ?? source.bangumiSubjectId;
    if (seriesKey == identity.series.seriesKey &&
        episodeNumber == identity.episodeNumber &&
        bangumiId == identity.series.bangumiId) {
      return identity;
    }
    return MediaEpisodeIdentity(
      episodeKey: identity.episodeKey,
      series: MediaIdentity(
        canonicalId: identity.series.canonicalId,
        title: identity.series.title,
        bangumiId: bangumiId,
        seriesKey: seriesKey,
        tmdbId: identity.series.tmdbId,
        dandanAnimeId: identity.series.dandanAnimeId,
        coverUri: identity.series.coverUri,
      ),
      episodeIndex: episodeNumber ?? identity.episodeIndex,
      episodeNumber: episodeNumber,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
  }

  static MediaEpisodeIdentity _identityWithBangumiId(
    MediaEpisodeIdentity identity,
    int bangumiId,
  ) {
    if (identity.series.bangumiId == bangumiId) return identity;
    return MediaEpisodeIdentity(
      episodeKey: identity.episodeKey,
      series: MediaIdentity(
        canonicalId: identity.series.canonicalId,
        title: identity.series.title,
        bangumiId: bangumiId,
        seriesKey: identity.series.seriesKey,
        tmdbId: identity.series.tmdbId,
        dandanAnimeId: identity.series.dandanAnimeId,
        coverUri: identity.series.coverUri,
      ),
      episodeIndex: identity.episodeIndex,
      episodeNumber: identity.episodeNumber,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
  }

  /// Merges a confirmed Bangumi subject into the live identity, backfills the
  /// persisted evidence, and retries Tier 2 inheritance once for a file that
  /// opened without direct history or an earlier exact match.
  void _confirmBangumiIdentity(int bangumiId) {
    if (_disposed || bangumiId <= 0) return;
    final item = _currentItem;
    final identity = _currentIdentity;
    if (item == null || identity == null) return;
    if (_confirmedBangumiId == bangumiId &&
        identity.series.bangumiId == bangumiId) {
      return;
    }
    _confirmedBangumiId = bangumiId;
    final merged = _identityWithBangumiId(identity, bangumiId);
    _currentIdentity = merged;

    if (historyStore.findByLocator(item.locator) != null) {
      unawaited(
        historyStore.updateRecentMetadata(
          item.locator,
          bangumiSubjectId: bangumiId,
          seriesKey: merged.series.seriesKey,
          episodeNumber: merged.episodeNumber,
        ),
      );
    }

    final bindingStore = _danmakuBindingCache;
    if (bindingStore is DiskDanmakuBindingStore) {
      final key = DanmakuBindingKey(
        mediaCanonicalId: merged.series.canonicalId,
        episodeKey: merged.episodeKey,
      );
      unawaited(() async {
        await bindingStore.resolveInherited(key: key, identity: merged);
        final binding = bindingStore.get(key);
        if (binding != null) {
          await bindingStore.putWithIdentity(binding, merged);
        }
      }());
    }

    if (_currentItemIsOpen &&
        _openedWithoutDirectHistory &&
        !_exactInheritanceHit &&
        !_manualSeekSinceOpen &&
        !_bangumiInheritanceTried) {
      _bangumiInheritanceTried = true;
      final generation = _mediaSessionGeneration;
      unawaited(() async {
        await _inheritExactIdentityEvidence(
          item,
          merged,
          generation,
          requiredTier: MediaEpisodeMatchTier.bangumiEpisode,
        );
        if (_isCurrentMediaSession(generation)) {
          await _persistCurrentWatchProgress(force: true);
        }
      }());
    }
    notifyListeners();
  }

  void _maybeConfirmBangumiFromDisplay(MediaDisplayInfo info) {
    final subjectId = info.bangumiSubjectId;
    final item = _currentItem;
    final identity = _currentIdentity;
    if (subjectId == null ||
        subjectId <= 0 ||
        item == null ||
        identity == null) {
      return;
    }
    if (info.identityKey != identity.episodeKey &&
        info.identityKey != displayIdentityKeyFor(item.locator)) {
      return;
    }
    _confirmBangumiIdentity(subjectId);
  }

  Future<void> _persistDanmakuBinding(
    DanmakuEpisodeBinding binding,
    MediaEpisodeIdentity? identity,
  ) {
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore && identity != null) {
      return store.putWithIdentity(binding, identity);
    }
    return store.put(binding);
  }

  Future<List<String>> _findLocalPlaylist(
    MediaItem item,
    LocalFileMediaSourceProvider? provider,
  ) async {
    if (provider == null ||
        !LocalFileMediaSourceProvider.isSupportedVideoPath(item.locator) ||
        !await File(item.locator).exists()) {
      return const <String>[];
    }
    return provider.listSiblingVideoPaths(item.locator);
  }

  void _setLocalPlaylist(Iterable<String> paths, String currentPath) {
    final currentKey = localQueuePathKey(currentPath);
    final entries = paths.toList(growable: false);
    _localPlaylistIndex = entries.indexWhere(
      (path) => localQueuePathKey(path) == currentKey,
    );
    _localPlaylist = _localPlaylistIndex < 0 ? const <String>[] : entries;
  }

  Future<void> _discoverOpeningSubtitles(
    LocalFileMediaSourceProvider provider,
    String path,
    int generation,
  ) async {
    try {
      final subtitles = await provider.findSiblingSubtitles(path);
      if (subtitles.isEmpty || !_isCurrentMediaSession(generation)) return;
      await _serializeMediaTransition(() async {
        if (_backendOpeningGeneration != generation ||
            _backendOpeningError != null || !_currentItemIsOpen) {
          return;
        }
        await _attachSubtitles(subtitles, generation, select: false);
      });
    } catch (_) {
      // Unreadable sibling files must never prevent playback.
    }
  }

  Future<void> _attachSubtitles(
    List<String> paths,
    int generation, {
    bool select = true,
  }) async {
    for (final path in paths) {
      if (!_isCurrentMediaSession(generation)) return;
      await playerBackend.sendEngineCommand([
        'sub-add', path, select ? 'select' : 'auto',
      ]);
    }
  }

  Future<void> playPreviousLocalEpisode() => _playLocalPlaylistOffset(-1);

  Future<void> playNextLocalEpisode({bool silent = false}) =>
      _playLocalPlaylistOffset(1, silent: silent);

  /// Opens an entry by index while retaining the active queue across folders.
  Future<void> playLocalQueueIndex(int index) async {
    if (enhancementCoordinator.busy ||
        index < 0 ||
        index >= _localPlaylist.length ||
        index == _localPlaylistIndex) {
      return;
    }
    await _openMediaItem(
      _localPlaybackItem(_localPlaylist[index]),
      localQueue: localQueueSnapshot(),
    );
  }

  /// Replays the current episode without tearing down the Plan B host: seek
  /// back to zero, then resume only when the engine is no longer playing.
  Future<void> replayCurrentMedia() async {
    if (_disposed || !_mediaVisible || _currentItem == null) return;
    _completionLatched = false;
    _clockPll.hardSync(
      position: Duration.zero,
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: _playbackState.rate,
      isPlaying: _playbackState.isPlaying,
      duration: _playbackState.duration,
    );
    await playerBackend.seek(Duration.zero, exact: true);
    if (!_playbackState.isPlaying) {
      await playerBackend.play();
    }
    notifyListeners();
  }

  Future<void> _playLocalPlaylistOffset(int delta, {bool silent = false}) async {
    if (enhancementCoordinator.busy || _localPlaylist.isEmpty) return;
    final target = _localPlaylistIndex + delta;
    if (target < 0 || target >= _localPlaylist.length) return;
    await _openMediaItem(
      _localPlaybackItem(_localPlaylist[target]),
      showToast: !silent,
      localQueue: localQueueSnapshot(),
    );
  }

  DanmakuSeriesBindingStore? get _seriesBindingStore {
    final store = _danmakuBindingCache;
    if (store case final DanmakuSeriesBindingStore seriesStore) {
      return seriesStore;
    }
    return null;
  }

  static int _safeFileLengthSync(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) {
        return f.lengthSync();
      }
    } catch (_) {}
    return 0;
  }

  static String _resolveSeriesKey(
    MediaItem item,
    MediaEpisodeIdentity? identity, {
    String? fallbackTitle,
  }) {
    final canonical = identity?.series.canonicalId.trim() ?? '';
    if (canonical.isNotEmpty) return canonical.toLowerCase();
    final title = (fallbackTitle ?? '').trim().toLowerCase();
    if (title.isNotEmpty) return title;
    final folder = _seriesFolderKeyFor(item.locator);
    if (folder != null && folder.isNotEmpty) return folder;
    return item.id.trim().toLowerCase();
  }

  static List<String> _extraTitlesFromDisplayInfo(MediaDisplayInfo? info) {
    if (info == null) return const <String>[];
    if (info.source == DisplayTitleSource.filenameFallback) {
      return const <String>[];
    }
    return <String>[
      info.primaryTitle,
      if (info.originalTitle != null && info.originalTitle!.trim().isNotEmpty)
        info.originalTitle!.trim(),
      ...info.alternateTitles,
    ];
  }

  MediaDisplayInfo? _displayInfoForItem(
    MediaItem item,
    MediaEpisodeIdentity? identity,
  ) {
    final map = _displayInfo.value;
    final episodeKey = identity?.episodeKey;
    if (episodeKey != null && map.containsKey(episodeKey)) {
      return map[episodeKey];
    }
    final displayKey = displayIdentityKeyFor(item.locator);
    if (map.containsKey(displayKey)) {
      return map[displayKey];
    }
    return map[_normalizeDisplayLocator(item.locator)];
  }

  static bool _hasMatchedRemoteDanmaku(VelaDanmakuPipeline pipeline) {
    if (pipeline.lastMatchedEpisodeId != null) return true;
    return pipeline.currentSources.any(
      (s) => s.sourceId == 'danmu_api' && s.commentCount > 0,
    );
  }

  Future<void> _persistAutoDanmakuBindings({
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        generation != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    final now = DateTime.now();
    try {
      if (bindingKey.isValid &&
          _danmakuBindingCache.get(bindingKey)?.isManual != true) {
        await _persistDanmakuBinding(
          DanmakuEpisodeBinding(
            mediaCanonicalId: bindingKey.mediaCanonicalId,
            episodeKey: bindingKey.episodeKey,
            episodeId: matched.episodeId,
            label: matched.label,
            serverUrl: matched.serverUrl,
            serverLabel: matched.serverLabel,
            updatedAt: now,
            isManual: false,
          ),
          identity,
        );
      }
      final seriesStore = _seriesBindingStore;
      final bangumiId = matched.bangumiId;
      if (bangumiId != null && bangumiId > 0 && seriesStore != null) {
        final seriesKey = _resolveSeriesKey(
          item,
          identity,
          fallbackTitle: fallbackTitle,
        );
        if (seriesKey.isNotEmpty &&
            seriesStore.getSeries(seriesKey)?.isManual != true) {
          final resolvedTitle = (matched.bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: bangumiId,
              bangumiTitle:
                  resolvedTitle.isNotEmpty ? resolvedTitle : matched.label,
              serverUrl: matched.serverUrl,
              serverLabel: matched.serverLabel,
              updatedAt: now,
              isManual: false,
            ),
          );
        }
      }
    } catch (_) {
      // Cache persistence is best-effort.
    }
  }

  Future<DanmuMatchFetchResult?> _runSeriesOrTitleDanmakuMatch({
    required VelaDanmakuPipeline pipeline,
    required String seriesKey,
    required String fileName,
    required String? fileHash16Mb,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required List<String> extraTitles,
    required Duration budget,
  }) async {
    final startedAt = DateTime.now();
    DanmuMatchFetchResult? matched;
    final bindingStore = _seriesBindingStore;
    if (episodeNumber != null &&
        episodeNumber > 0 &&
        bindingStore != null &&
        seriesKey.isNotEmpty) {
      final seriesBinding = bindingStore.getSeries(seriesKey);
      if (seriesBinding != null && !seriesBinding.isExpired(DateTime.now())) {
        matched = await pipeline.fetchSeriesBoundSidecarEpisode(
          bangumiId: seriesBinding.bangumiId,
          episodeNumber: episodeNumber,
          bangumiTitle: seriesBinding.bangumiTitle,
          serverUrl: seriesBinding.serverUrl,
          serverLabel: seriesBinding.serverLabel,
          deadlineOverride: budget,
        );
      }
    }
    if (matched == null || matched.comments.isEmpty) {
      final elapsed = DateTime.now().difference(startedAt);
      final remaining = budget - elapsed;
      if (remaining > Duration.zero) {
        matched = await pipeline.matchSidecarEpisode(
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          fallbackTitle: mediaTitle,
          fallbackEpisodeNumber: episodeNumber,
          extraTitles: extraTitles,
          deadlineOverride: remaining,
        );
      }
    }
    return matched;
  }

  Future<void> _loadDanmakuForCurrent(MediaItem item, int generation) async {
    _danmakuLoadStartedForCurrentItem = true;
    final identity = _currentIdentity;
    final episodeKey = identity?.episodeKey ?? item.id;
    String? sidecarPath;
    final fileSize = _safeFileLengthSync(item.locator);

    final provider = mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      sidecarPath = await provider.findSiblingDanmakuSidecar(item.locator);
    }
    if (!_isCurrentMediaSession(generation)) return;

    // Identity resolution can still be in flight when the first media opens;
    // fall back to filename parsing so the danmaku match always receives the
    // absolute episode number (season mapping depends on it).
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      p.basenameWithoutExtension(item.locator),
    );

    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline) {
      final res = await danmakuPipeline.loadForEpisode(
        episodeKey: episodeKey,
        localSidecarPath: sidecarPath,
        mediaTitle: identity?.series.title ?? item.displayTitle,
        episodeNumber: identity?.episodeIndex,
      );
      if (!_isCurrentMediaSession(generation)) return;
      _danmakuSources = res.sources;
      _densityBuckets = res.densityBuckets;
      if (!_disposed) notifyListeners();
      return;
    }

    final mediaTitle = identity?.series.title ?? parsedName.title;
    final episodeNumber = identity?.episodeIndex ?? parsedName.episodeNumber;
    final fileName = p.basenameWithoutExtension(item.locator);
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: episodeKey,
    );
    final seriesKey = _resolveSeriesKey(
      item,
      identity,
      fallbackTitle: parsedName.title,
    );
    final extraTitles =
        _extraTitlesFromDisplayInfo(_displayInfoForItem(item, identity));

    final bindingStore = _danmakuBindingCache;
    if (bindingStore is DiskDanmakuBindingStore && identity != null) {
      await bindingStore.resolveInherited(key: bindingKey, identity: identity);
      if (!_isCurrentMediaSession(generation)) return;
    }

    // Warm the sidecar process while phase 1 reads local files so a cold start
    // overlaps with disk I/O instead of eating the remote budget.
    unawaited(pipeline.ensureSidecarAvailable());

    var localReportedEmpty = false;
    var remoteReportedEmpty = false;
    var warmupSettled = false;
    var warmupElapsed = Duration.zero;
    DanmuMatchFetchResult? autoMatchedResult;

    void onUpdate(DanmakuAutoLoadUpdate update) {
      if (!_isCurrentMediaSession(generation)) return;
      if (update.generation != _danmakuAutoLoad.currentGeneration) return;

      switch (update.phase) {
        case DanmakuAutoLoadPhase.localReady:
          // Phase 1 published local user + file sidecar danmaku: refresh the
          // exposed source list immediately, never waiting on the network.
          _danmakuSources = pipeline.currentSources;
          _densityBuckets = pipeline.currentDensityBuckets;
          if (!update.hasAnyExternalSource) localReportedEmpty = true;
          notifyListeners();

        case DanmakuAutoLoadPhase.remoteSupplemented:
          final remote = update.remoteSnapshot;
          if (remote == null) return;
          final matchedMeta = remote.fromBindingCache ? null : autoMatchedResult;
          final matchedBangumiId = matchedMeta?.bangumiId;
          if (matchedBangumiId != null && matchedBangumiId > 0) {
            _confirmBangumiIdentity(matchedBangumiId);
          }
          if (matchedMeta != null) {
            unawaited(
              _persistAutoDanmakuBindings(
                item: item,
                identity: _currentIdentity,
                bindingKey: bindingKey,
                fallbackTitle: parsedName.title,
                matched: matchedMeta,
                generation: generation,
              ),
            );
          }
          unawaited(
            _applyRemoteDanmaku(
              item,
              remote,
              generation: generation,
              bangumiId: matchedMeta?.bangumiId,
              bangumiTitle: matchedMeta?.bangumiTitle,
            ),
          );
          notifyListeners();

        case DanmakuAutoLoadPhase.completed:
          // The remote pool is merged exactly once, in `remoteSupplemented`;
          // re-applying it here would rebuild the timeline a second time.
          if (!update.hasAnyExternalSource) remoteReportedEmpty = true;
          final matchedEpisodeId = pipeline.lastMatchedEpisodeId;
          if (matchedEpisodeId != null) {
            unawaited(
              _pushClassicDanmaku(
                matchedEpisodeId,
                pipeline.lastMatchedLabel,
                serverUrl: pipeline.lastMatchedServerUrl,
              ),
            );
          }
          if (pipeline.totalMergedCount > 0) {
            if (!_localDanmakuHintShown) {
              _localDanmakuHintShown = true;
              final sources = pipeline.currentSources
                  .where((s) => s.sourceId != 'user_local' && s.commentCount > 0)
                  .toList(growable: false);
              pushToast(
                '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
                subtitle: sources.isEmpty ? null : sources.first.label,
                kind: VelaToastKind.success,
              );
            }
          } else if (localReportedEmpty &&
              remoteReportedEmpty &&
              pipeline.canQuerySidecar) {
            // Both phases came back with nothing. `canQuerySidecar` only proves
            // an endpoint is *configured*, so reachability still has to be
            // confirmed asynchronously before the prompt may open; a missing
            // launcher (or a cold start that never listened) must never pop the
            // manual-search dialog.
            final starvedByWarmup = update.remoteTimedOut &&
                (!warmupSettled || warmupElapsed >= const Duration(seconds: 6));
            unawaited(
              _promptManualDanmakuSearchWhenSidecarReady(
                pipeline: pipeline,
                item: item,
                generation: update.generation,
                canRecoverFromWarmupTimeout: starvedByWarmup,
                seriesKey: seriesKey,
                bindingKey: bindingKey,
                fileName: fileName,
                fileHash16Mb: identity?.partialFileHash16Mb,
                fileSizeBytes: fileSize,
                mediaTitle: mediaTitle,
                episodeNumber: episodeNumber,
                parsedTitle: parsedName.title,
              ),
            );
          }
          notifyListeners();
      }
    }

    final handle = _danmakuAutoLoad.startLoad(
      bindingKey: bindingKey,
      loadLocal: () async {
        final res = await pipeline.loadLocalOnly(
          episodeKey: episodeKey,
          localSidecarPath: sidecarPath,
          mediaDuration: _playbackState.duration,
        );
        return DanmakuLocalLoadSnapshot(
          hasExternalSidecar: pipeline.hasLocalFileSidecar,
          totalMergedCount: res.totalMergedCount,
        );
      },
      queryRemote: pipeline.canQuerySidecar,
      fetchBoundRemote: (binding, remainingBudget) async {
        final warmupStart = DateTime.now();
        final ok = await pipeline.ensureSidecarAvailable();
        warmupElapsed = DateTime.now().difference(warmupStart);
        warmupSettled = true;
        if (!ok) return null;
        final comments = await pipeline.fetchSidecarComments(
          binding.episodeId,
          serverUrl: binding.serverUrl,
          timeoutOverride: remainingBudget,
        );
        if (comments.isEmpty) return null;
        return DanmakuRemoteFetchSnapshot(
          episodeId: binding.episodeId,
          label: binding.label,
          serverUrl: binding.serverUrl,
          serverLabel: binding.serverLabel,
          comments: comments,
          fromBindingCache: true,
        );
      },
      autoMatchRemote: (remainingBudget) async {
        final warmupStart = DateTime.now();
        final ok = await pipeline.ensureSidecarAvailable();
        warmupElapsed = DateTime.now().difference(warmupStart);
        warmupSettled = true;
        if (!ok) return null;
        final currentExtra = _extraTitlesFromDisplayInfo(
          _displayInfoForItem(item, identity),
        );
        final matched = await _runSeriesOrTitleDanmakuMatch(
          pipeline: pipeline,
          seriesKey: seriesKey,
          fileName: fileName,
          fileHash16Mb: identity?.partialFileHash16Mb,
          fileSizeBytes: fileSize,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          extraTitles: currentExtra.isNotEmpty ? currentExtra : extraTitles,
          budget: remainingBudget,
        );
        if (matched == null || matched.comments.isEmpty) return null;
        autoMatchedResult = matched;
        return DanmakuRemoteFetchSnapshot(
          episodeId: matched.episodeId,
          label: matched.label,
          serverUrl: matched.serverUrl,
          serverLabel: matched.serverLabel,
          comments: matched.comments,
        );
      },
      onUpdate: onUpdate,
    );
    await handle.completed;
  }

  /// Opens the automatic manual-search prompt for the current episode only when
  /// the `danmu_api` sidecar really answered.
  ///
  /// [VelaDanmakuPipeline.canQuerySidecar] is a *configuration* check: it stays
  /// true when the launcher is missing or the cold start never listened. The
  /// authoritative signal is [VelaDanmakuPipeline.sidecarLastError], which every
  /// `ensureSidecarAvailable` attempt refreshes, plus one final single-flight
  /// `ensureSidecarAvailable` probe (the same call the remote phase and the
  /// manual search already use, so it never spawns a second process). A
  /// configured-but-unreachable sidecar surfaces the launch error in a toast and
  /// deliberately keeps the dialog closed.
  Future<void> _promptManualDanmakuSearchWhenSidecarReady({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required int generation,
    bool canRecoverFromWarmupTimeout = false,
    String seriesKey = '',
    DanmakuBindingKey? bindingKey,
    String fileName = '',
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String mediaTitle = '',
    int? episodeNumber,
    String parsedTitle = '',
  }) async {
    // Fast path: the launch/probe already failed earlier in this load, so the
    // dialog must stay closed and no extra network work is needed.
    var sidecarError = pipeline.sidecarLastError.trim();
    var reachable = sidecarError.isEmpty;
    if (reachable) {
      reachable = await pipeline.ensureSidecarAvailable();
      sidecarError = pipeline.sidecarLastError.trim();
    }

    if (_disposed || _currentItem?.locator != item.locator) return;
    if (generation != _danmakuAutoLoad.currentGeneration) return;

    if (!reachable) {
      pushToast(
        '未自动匹配到弹幕',
        subtitle: sidecarError.isEmpty ? null : sidecarError,
        kind: VelaToastKind.warning,
      );
      return;
    }

    if (canRecoverFromWarmupTimeout && !_hasMatchedRemoteDanmaku(pipeline)) {
      final extraTitles = _extraTitlesFromDisplayInfo(
        _displayInfoForItem(item, _currentIdentity),
      );
      final recovered = await _runSeriesOrTitleDanmakuMatch(
        pipeline: pipeline,
        seriesKey: seriesKey,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: mediaTitle,
        episodeNumber: episodeNumber,
        extraTitles: extraTitles,
        budget: _danmakuAutoLoad.budgets.totalRemoteBudget,
      );
      if (_disposed ||
          _currentItem?.locator != item.locator ||
          generation != _danmakuAutoLoad.currentGeneration) {
        return;
      }
      if (recovered != null && recovered.comments.isNotEmpty) {
        final effectiveKey = bindingKey ??
            DanmakuBindingKey(
              mediaCanonicalId: _currentIdentity?.series.canonicalId ?? item.id,
              episodeKey: _currentIdentity?.episodeKey ?? item.id,
            );
        await _applyRecoveredRemoteDanmaku(
          pipeline: pipeline,
          item: item,
          identity: _currentIdentity,
          bindingKey: effectiveKey,
          fallbackTitle: parsedTitle,
          matched: recovered,
          generation: generation,
        );
        return;
      }
    }

    pushToast(
      '未自动匹配到弹幕',
      subtitle: '请通过本地 danmu_api 手动搜索绑定',
      kind: VelaToastKind.warning,
    );
    openManualDanmakuSearch(automatic: true);
  }

  Future<void> _maybeRetryDanmakuWithDisplayInfo({
    required MediaDisplayInfo info,
    required String rawPath,
  }) async {
    if (_disposed) return;
    final item = _currentItem;
    if (item == null ||
        _normalizeDisplayLocator(item.locator) !=
            _normalizeDisplayLocator(rawPath)) {
      return;
    }
    if (!_danmakuLoadStartedForCurrentItem) {
      // `_loadDanmakuForCurrent` has not started yet and will include the
      // resolved Bangumi/manual titles directly in its initial match.
      return;
    }

    final gen = _danmakuAutoLoad.currentGeneration;
    await _pendingDanmakuLoad;
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        gen != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    if (_danmakuBangumiRetryGeneration == gen) return;

    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline || !pipeline.canQuerySidecar) return;
    if (_hasMatchedRemoteDanmaku(pipeline)) return;

    final identity = _currentIdentity;
    final episodeKey = identity?.episodeKey ?? item.id;
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: episodeKey,
    );
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    final extraTitles = _extraTitlesFromDisplayInfo(info);
    if (extraTitles.isEmpty) return;

    _danmakuBangumiRetryGeneration = gen;
    final ok = await pipeline.ensureSidecarAvailable();
    if (!ok ||
        _disposed ||
        _currentItem?.locator != item.locator ||
        gen != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    if (_hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      p.basenameWithoutExtension(item.locator),
    );
    final episodeNumber = identity?.episodeIndex ?? parsedName.episodeNumber;
    final fileName = p.basenameWithoutExtension(item.locator);
    final fileSize = _safeFileLengthSync(item.locator);

    final matched = await pipeline.matchSidecarEpisode(
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSize,
      fallbackTitle: info.primaryTitle,
      fallbackEpisodeNumber: episodeNumber,
      extraTitles: extraTitles,
      deadlineOverride: _danmakuAutoLoad.budgets.totalRemoteBudget,
    );
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        gen != _danmakuAutoLoad.currentGeneration ||
        matched == null ||
        matched.comments.isEmpty) {
      return;
    }
    if (_hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    await _applyRecoveredRemoteDanmaku(
      pipeline: pipeline,
      item: item,
      identity: identity,
      bindingKey: bindingKey,
      fallbackTitle: parsedName.title,
      matched: matched,
      generation: gen,
    );
  }

  /// Applies a late/recovered remote match under generation fencing, persists
  /// auto bindings, syncs classic mpv danmaku, and shows at most one toast.
  Future<void> _applyRecoveredRemoteDanmaku({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    await pipeline.applyRemoteComments(
      episodeKey: bindingKey.episodeKey,
      comments: matched.comments,
      label: matched.label,
      serverUrl: matched.serverUrl,
      serverLabel: matched.serverLabel,
      episodeId: matched.episodeId,
      bangumiId: matched.bangumiId,
      bangumiTitle: matched.bangumiTitle,
    );
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        generation != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    _danmakuSources = pipeline.currentSources;
    _densityBuckets = pipeline.currentDensityBuckets;

    await _persistAutoDanmakuBindings(
      item: item,
      identity: identity,
      bindingKey: bindingKey,
      fallbackTitle: fallbackTitle,
      matched: matched,
      generation: generation,
    );
    unawaited(
      _pushClassicDanmaku(
        matched.episodeId,
        matched.label,
        serverUrl: matched.serverUrl,
      ),
    );
    if (!_localDanmakuHintShown && pipeline.totalMergedCount > 0) {
      _localDanmakuHintShown = true;
      pushToast(
        '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
        subtitle: matched.label,
        kind: VelaToastKind.success,
      );
    } else {
      notifyListeners();
    }
  }

  /// Merges a phase-2 remote pool into the already-published timeline.
  Future<void> _applyRemoteDanmaku(
    MediaItem item,
    DanmakuRemoteFetchSnapshot remote, {
    required int generation,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline) return;
    await pipeline.applyRemoteComments(
      episodeKey: _currentIdentity?.episodeKey ?? item.id,
      comments: remote.comments,
      label: remote.label,
      serverUrl: remote.serverUrl,
      serverLabel: remote.serverLabel,
      episodeId: remote.episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
    );
    if (!_isCurrentMediaSession(generation)) return;
    _danmakuSources = pipeline.currentSources;
    _densityBuckets = pipeline.currentDensityBuckets;
    // The coordinator emits `completed` synchronously right after
    // `remoteSupplemented`, so the merged source list is published here rather
    // than relying on the `completed` notify alone.
    notifyListeners();
  }

  /// Hands an already matched sidecar episode to the classic mpv renderer so
  /// the ASS overlay shows the same comments the Flutter path would draw.
  Future<void> _pushClassicDanmaku(
    int episodeId,
    String label, {
    String serverUrl = '',
  }) async {
    if (!usesMpvDanmaku) return;
    final backend = playerBackend;
    if (backend is! LibmpvPlanBPlayerBackend ||
        !backend.classicDanmakuActive) {
      return;
    }
    final title =
        _currentIdentity?.series.title ?? _currentItem?.displayTitle ?? '';
    await backend.loadMpvDanmaku(
      episodeId: episodeId,
      animeTitle: title,
      episodeTitle: label,
      apiServer: serverUrl,
    );
  }
  Future<void> _refreshRecommendation() =>
      enhancementCoordinator.refreshRecommendation(_telemetry);

  /// Returns to the opaque empty home state and hides Plan B `VideoHostWindow`.
  Future<void> closeCurrentMedia() {
    if (_disposed || _updateShutdown != null) return Future<void>.value();
    unawaited(setSleepTimerAction(SleepTimerAction.off));
    cancelHoldCompare();
    final generation = _advanceMediaSession();
    _closingBurstGeneration = generation;
    _burstPeaks.value = const [];
    _resetChapterState();
    _subDelaySeconds.value = 0;
    _finishOpening();
    _danmakuAutoLoad.cancelActive();
    return _serializeMediaTransition(() => _closeCurrentMedia(generation));
  }

  Future<void> _closeCurrentMedia(int generation) async {
    if (!_isCurrentMediaSession(generation)) return;
    enhancementCoordinator.resetRangeRetry();
    _completionLatched = false;
    _danmakuLoadStartedForCurrentItem = false;
    _danmakuAutoLoad.cancelActive();
    _localDanmakuHintShown = false;
    _manualSeekSinceOpen = false;
    _openedWithoutDirectHistory = false;
    _exactInheritanceHit = false;
    _bangumiInheritanceTried = false;
    _confirmedBangumiId = null;
    await _persistCurrentWatchProgress(force: true);
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
    if (!_isCurrentMediaSession(generation)) return;
    if (_initialized) {
      await playerBackend.stop();
      await _writeSecondarySubtitleTrack(null);
      await _setSubtitleProperty('sub-fonts-dir', '');
    }
    if (!_isCurrentMediaSession(generation)) return;
    _clockPll.hardSync(
      position: Duration.zero,
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: _playbackState.rate,
      isPlaying: false,
      duration: Duration.zero,
    );
    await danmakuPipeline.clear();
    if (!_isCurrentMediaSession(generation)) return;
    _mediaVisible = false;
    _currentItem = null;
    _currentItemIsOpen = false;
    _resetDisplayInfos();
    _localPlaylist = const <String>[];
    _localPlaylistIndex = -1;
    _currentIdentity = null;
    _danmakuSources = const <DanmakuSourceInfo>[];
    _densityBuckets = const <DanmakuDensityBucket>[];
    // Awaited so a fast close→open sequence preserves the new envelope.
    await enhancementCoordinator.handleMediaClosed();
    if (!_isCurrentMediaSession(generation)) return;
    _statusMessage = '已回到主页';
    notifyListeners();
    if (playerBackend.surfaceHost is Win32PlanBSurfaceHost) {
      await SchedulerBinding.instance.endOfFrame;
    }
    if (_isCurrentMediaSession(generation) &&
        _lastStageRect != null && _lastStageDpr != null) {
      await syncStageBounds(_lastStageRect!, _lastStageDpr!);
    }
  }

  Future<void> switchQualitySlot(int slotIndex) =>
      enhancementCoordinator.switchQualitySlot(slotIndex);

  Future<void> setEnhancementEnabled(bool enabled) =>
      enhancementCoordinator.setEnhancementEnabled(enabled);

  Future<void> setEnhancementPreset(EnhancementPreset preset) =>
      enhancementCoordinator.setEnhancementPreset(preset);

  Future<void> importEnhancementRuntime() =>
      enhancementCoordinator.importEnhancementRuntime();

  Future<void> removeEnhancementRuntime() =>
      enhancementCoordinator.removeEnhancementRuntime();

  Future<EnhancementPreflightResult> refreshEnhancementPreflight() =>
      enhancementCoordinator.refreshEnhancementPreflight();

  Future<void> startManagedRuntimeInstall({required bool includeRife}) =>
      enhancementCoordinator.startManagedRuntimeInstall(includeRife: includeRife);

  Future<void> installManagedRifeAddon() =>
      enhancementCoordinator.installManagedRifeAddon();

  Future<void> pauseManagedRuntimeDownload() =>
      enhancementCoordinator.pauseManagedRuntimeDownload();

  Future<void> resumeManagedRuntimeDownload() =>
      enhancementCoordinator.resumeManagedRuntimeDownload();

  Future<void> cancelManagedRuntimeDownload() =>
      enhancementCoordinator.cancelManagedRuntimeDownload();

  Future<void> switchEnhancementRuntimeSource(EnhancementRuntimeSource source) =>
      enhancementCoordinator.switchEnhancementRuntimeSource(source);

  Future<void> uninstallManagedRuntime() =>
      enhancementCoordinator.uninstallManagedRuntime();

  Future<void> clearEnhancementDownloadCache() =>
      enhancementCoordinator.clearEnhancementDownloadCache();

  Future<void> setEnhancementProxyOverride(String rawProxy) =>
      enhancementCoordinator.setEnhancementProxyOverride(rawProxy);

  Future<void> setSlotBinding(EnhancementConfigurableSlot slot, String? optionId) =>
      enhancementCoordinator.setSlotBinding(slot, optionId);

  Future<void> saveCustomSlot(CustomEnhancementSlot slot) =>
      enhancementCoordinator.saveCustomSlot(slot);

  Future<CustomEnhancementSlot?> cloneToCustomSlot({
    String? fromCustomSlotId,
    EnhancementPreset? fromBuiltInPreset,
  }) => enhancementCoordinator.cloneToCustomSlot(
    fromCustomSlotId: fromCustomSlotId,
    fromBuiltInPreset: fromBuiltInPreset,
  );

  Future<void> reorderCustomSlots(int oldIndex, int newIndex) =>
      enhancementCoordinator.reorderCustomSlots(oldIndex, newIndex);

  Future<void> deleteCustomSlot(String id) =>
      enhancementCoordinator.deleteCustomSlot(id);

  Future<void> selectCustomSlot(String id) =>
      enhancementCoordinator.selectCustomSlot(id);

  Future<void> updateGlobalEngineOverrides(GlobalEngineOverrides overrides) =>
      enhancementCoordinator.updateGlobalEngineOverrides(overrides);

  List<String> discoverAvailableUpscaleModels() =>
      enhancementCoordinator.discoverAvailableUpscaleModels();

  List<String> discoverAvailableRifeModels() =>
      enhancementCoordinator.discoverAvailableRifeModels();

  Future<void> _loadChapters(int generation, {required bool retryIfEmpty}) async {
    String? raw;
    try {
      raw = await playerBackend.getEngineProperty('chapter-list');
    } catch (_) {
      // Some sources or alternate backends do not expose chapters.
    }
    if (!_hasCurrentMedia(generation)) return;
    final state = playerBackend.currentState;
    if (state.status == PlaybackStatus.idle ||
        state.status == PlaybackStatus.error) {
      return;
    }
    _publishChapters(raw, state.duration);
    _updateChapterSelection(state);
    if (_chapters.value.isEmpty && retryIfEmpty) {
      _chapterRetry = Timer(const Duration(milliseconds: 150), () {
        if (_hasCurrentMedia(generation)) {
          unawaited(_loadChapters(generation, retryIfEmpty: false));
        }
      });
    }
  }

  void _publishChapters(String? raw, Duration duration) {
    _chapterJson = raw;
    _chapterDuration = duration;
    final chapters = parseMpvChapterList(raw, mediaDuration: duration);
    if (!listEquals(_chapters.value, chapters)) _chapters.value = chapters;
  }

  void _updateChapterSelection(PlaybackState state) {
    final chapters = _chapters.value;
    if (chapters.isEmpty || state.currentUri != _backendOpeningUri) return;
    final chapter = findActiveChapter(chapters, state.position);
    _activeChapter.value = chapter;
    final target = chapter?.end;
    if (chapter == null ||
        chapter.kind == ChapterSegmentKind.regular ||
        target == null ||
        _dismissedChapterIndices.contains(chapter.index)) {
      _skipSuggestion.value = null;
      return;
    }
    final previous = _skipSuggestion.value;
    final suggestion = previous?.chapter == chapter &&
            previous?.targetPosition == target
        ? previous!
        : ChapterSkipSuggestion(chapter: chapter, targetPosition: target);
    _skipSuggestion.value = suggestion;
    if (state.isPlaying &&
        _playbackPreferences.value.autoSkipOpEd &&
        _autoSkippedChapterIndices.add(chapter.index)) {
      final generation = _mediaSessionGeneration;
      unawaited(_autoSkipChapter(generation, suggestion));
    }
  }

  Future<void> _autoSkipChapter(
    int generation,
    ChapterSkipSuggestion suggestion,
  ) async {
    try {
      await _serializeMediaTransition(() async {
        if (!_hasCurrentMedia(generation)) return;
        if (_skipSuggestion.value != suggestion ||
            !_playbackPreferences.value.autoSkipOpEd ||
            !_playbackState.isPlaying) {
          _autoSkippedChapterIndices.remove(suggestion.chapter.index);
          return;
        }
        await seekTo(suggestion.targetPosition, exact: true);
        if (_hasCurrentMedia(generation)) {
          _publishToast('已自动${suggestion.label}', kind: VelaToastKind.success);
        }
      });
    } catch (_) {
      if (_hasCurrentMedia(generation)) {
        _publishToast('无法${suggestion.label}', kind: VelaToastKind.error);
      }
    }
  }

  void _resetChapterState() {
    _chapterRetry?.cancel();
    _chapterJson = null;
    _chapterDuration = null;
    _dismissedChapterIndices.clear();
    _autoSkippedChapterIndices.clear();
    if (_chapters.value.isNotEmpty) _chapters.value = const [];
    _activeChapter.value = null;
    _skipSuggestion.value = null;
  }

  Future<void> jumpToChapter(int chapterIndex) async {
    for (final chapter in _chapters.value) {
      if (chapter.index == chapterIndex) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> previousChapter() async {
    final from = _activeChapter.value?.start ?? _playbackState.position;
    for (final chapter in _chapters.value.reversed) {
      if (chapter.start < from) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> nextChapter() async {
    final from = _playbackState.position;
    for (final chapter in _chapters.value) {
      if (chapter.start > from) {
        await _seekInCurrentMedia(chapter.start);
        return;
      }
    }
  }

  Future<void> skipCurrentChapterSegment() async {
    final suggestion = _skipSuggestion.value;
    if (suggestion != null) {
      await _seekInCurrentMedia(suggestion.targetPosition);
    }
  }

  void dismissCurrentSkipSuggestion() {
    final suggestion = _skipSuggestion.value;
    if (suggestion == null) return;
    _dismissedChapterIndices.add(suggestion.chapter.index);
    _skipSuggestion.value = null;
  }

  Future<void> _seekInCurrentMedia(Duration position) {
    final generation = _mediaSessionGeneration;
    return _serializeMediaTransition(() async {
      if (_hasCurrentMedia(generation)) await seekTo(position, exact: true);
    });
  }

  void handleHoldCompareKeyDown() {
    if (_disposed || busy || !_hasCurrentMedia(_mediaSessionGeneration)) return;
    if (_windowState.isMinimized) return;
    _holdCompareLifecycle ??= AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) cancelHoldCompare();
      },
    );
    _applyHoldCompareStep(_holdComparePolicy.onKeyDown(
      _holdCompare.value,
      activeSlotIndex: activeSlot,
      now: DateTime.now(),
    ));
  }

  void handleHoldCompareKeyUp() {
    if (_disposed) return;
    _applyHoldCompareStep(_holdComparePolicy.onKeyUp(
      _holdCompare.value,
      now: DateTime.now(),
    ));
  }

  void cancelHoldCompare() {
    if (_disposed) return;
    _applyHoldCompareStep(_holdComparePolicy.onForceCancel(_holdCompare.value));
  }

  Future<void> _cancelHoldCompareForSelection() async {
    if (_disposed) return;
    _holdCompareTimer?.cancel();
    _holdCompare.value = HoldCompareState.initial;
    _holdCompareApplied = false;
    await _holdCompareTransition;
    if (_disposed) return;
    _holdCompareApplied = false;
    enhancementCoordinator.cancelComparisonForSelection();
  }

  void _applyHoldCompareStep(HoldCompareStepResult step) {
    final delay = step.scheduleTimerDelay;
    if (identical(_holdCompare.value, step.state) && delay == null) return;
    _holdCompareTimer?.cancel();
    _holdCompare.value = step.state;
    if (delay != null) {
      final deadline = DateTime.now().add(delay);
      _holdCompareTimer = Timer(delay, () {
        _applyHoldCompareStep(_holdComparePolicy.onTimerFired(
          _holdCompare.value,
          now: deadline,
        ));
      });
    }

    final target = step.targetSlotIndex;
    if (target == null) return;
    final generation = _mediaSessionGeneration;
    // Queue the restore ahead of a subsequent media open or stop.
    final transition = _serializeMediaTransition(() async {
      if (_disposed) return;
      if (step.command == HoldCompareCommand.switchToOriginal) {
        if (!_hasCurrentMedia(generation) || !_holdCompare.value.isComparing) {
          return;
        }
      } else if (!_holdCompareApplied) {
        return;
      }
      try {
        final result = target == 0
            ? await enhancementCoordinator.compareWithOriginal()
            : await enhancementCoordinator.restoreAfterCompare(target);
        if (_disposed) return;
        _holdCompareApplied = target == 0 && (result?.succeeded ?? false);
        if (result?.succeeded ?? false) {
          _enforceSpeedLock();
        }
      } catch (_) {
        // The quality engine owns filter recovery and convergence to S0.
      }
    });
    _holdCompareTransition = transition;
    unawaited(transition.whenComplete(() {
      if (identical(_holdCompareTransition, transition)) {
        _holdCompareTransition = null;
      }
    }));
  }

  Future<void> _resetEngineDelays(int generation) async {
    _subDelaySeconds.value = 0;
    if (!_isCurrentMediaSession(generation)) return;
    try {
      await playerBackend.setEngineProperty('sub-delay', '0');
    } catch (_) {
      // Subtitle delay overrides are optional on alternate backends.
    }
    if (_isCurrentMediaSession(generation)) {
      await audioCoordinator.onMediaOpened(generation);
    }
  }

  Future<void> adjustSubDelay(double deltaSeconds) => _adjustDelay(
    deltaSeconds,
    seconds: _subDelaySeconds,
    limit: 30,
    property: 'sub-delay',
    label: '字幕延迟',
  );

  Future<void> adjustAudioDelay(double deltaSeconds) async {
    final generation = _mediaSessionGeneration;
    if (!deltaSeconds.isFinite || !_hasCurrentMedia(generation)) return;
    await audioCoordinator.adjustAudioDelay(deltaSeconds);
    if (!_hasCurrentMedia(generation)) return;
    final seconds = audioDelaySecondsListenable.value;
    final sign = seconds > 0 ? '+' : '';
    _publishToast('音轨延迟 $sign${seconds.toStringAsFixed(2)} s');
  }

  Future<void> _adjustDelay(
    double delta, {
    required ValueNotifier<double> seconds,
    required double limit,
    required String property,
    required String label,
  }) async {
    final generation = _mediaSessionGeneration;
    if (!delta.isFinite || !_hasCurrentMedia(generation)) return;
    await _serializeMediaTransition(() async {
      if (!_hasCurrentMedia(generation)) return;
      final next = (seconds.value + delta).clamp(-limit, limit);
      try {
        await playerBackend.setEngineProperty(property, next.toString());
      } catch (_) {
        if (_hasCurrentMedia(generation)) {
          _publishToast('无法调整$label', kind: VelaToastKind.error);
        }
        return;
      }
      if (!_hasCurrentMedia(generation)) return;
      seconds.value = next;
      final sign = next > 0 ? '+' : '';
      _publishToast('$label $sign${next.toStringAsFixed(2)} s');
    });
  }

  Future<String?> captureScreenshot() async {
    final generation = _mediaSessionGeneration;
    if (!_hasCurrentMedia(generation)) return null;
    final profile = Platform.environment['USERPROFILE']?.trim();
    final primary = _screenshotDirectory ??
        (profile == null || profile.isEmpty
            ? null
            : Directory(p.join(profile, 'Pictures', VelaDataDir.appFolderName)));
    final fallback = _screenshotFallbackDirectory ??
        Directory(VelaDataDir.current().child('screenshots'));
    final mode = _playbackPreferences.value.screenshotIncludeSubtitles
        ? 'subtitles'
        : 'video';
    String? savedPath;
    await _serializeMediaTransition(() async {
      for (final directory in {if (primary != null) primary.path, fallback.path}) {
        if (!_hasCurrentMedia(generation)) return;
        try {
          await Directory(directory).create(recursive: true);
          var timestamp = DateTime.now();
          var file = _screenshotFile(directory, timestamp);
          while (await file.exists()) {
            timestamp = timestamp.add(const Duration(milliseconds: 1));
            file = _screenshotFile(directory, timestamp);
          }
          if (!_hasCurrentMedia(generation)) return;
          await playerBackend.sendEngineCommand([
            'screenshot-to-file', file.path, mode,
          ]);
          if (await file.exists() && await file.length() > 0) {
            savedPath = file.path;
            _publishToast(
              '截图已保存',
              subtitle: p.basename(file.path),
              kind: VelaToastKind.success,
            );
            return;
          }
        } catch (_) {
          // Directory creation and the engine write can each fail.
        }
      }
      if (_hasCurrentMedia(generation)) {
        _publishToast('截图保存失败', kind: VelaToastKind.error);
      }
    });
    return savedPath;
  }

  File _screenshotFile(String directory, DateTime time) {
    String pad(int value, int width) => value.toString().padLeft(width, '0');
    final date = '${pad(time.year, 4)}${pad(time.month, 2)}${pad(time.day, 2)}';
    final clock = '${pad(time.hour, 2)}${pad(time.minute, 2)}${pad(time.second, 2)}';
    return File(p.join(directory, 'vela_${date}_${clock}_${pad(time.millisecond, 3)}.png'));
  }

  Future<void> cycleQualitySlot() async {
    final slots = qualitySlots.map((slot) => slot.slotIndex).toList();
    if (slots.isEmpty) return;
    final active = _holdCompare.value.savedSlotIndex ?? activeSlot;
    final next = slots[(slots.indexOf(active) + 1) % slots.length];
    if (next != active) {
      await enhancementCoordinator.switchQualitySlot(next, shortcut: false);
    }
  }

  Future<void> stepFrame({required bool forward}) {
    final generation = _mediaSessionGeneration;
    return _serializeMediaTransition(() async {
      if (_hasCurrentMedia(generation)) {
        await playerBackend.sendEngineCommand([
          forward ? 'frame-step' : 'frame-back-step',
        ]);
      }
    });
  }

  Future<void> stepSpeed({required bool faster}) {
    if (_disposed) return Future<void>.value();
    final rate = _playbackState.rate + (faster ? 0.25 : -0.25);
    return _setRate(rate.clamp(0.25, 4.0), publishGlobally: false);
  }

  Future<void> resetSpeed() => _disposed
      ? Future<void>.value()
      : _setRate(1.0, publishGlobally: false);

  Future<void> cycleAudioTrack() => _cycleTrack(TrackType.audio);

  Future<void> cycleSubtitleTrack() => _cycleTrack(TrackType.subtitle);

  Future<void> setSecondarySubtitleTrack(String? trackId) {
    final generation = _mediaSessionGeneration;
    return _serializeMediaTransition(() async {
      if (!_hasCurrentMedia(generation)) return;
      final tracks = playerBackend.currentState.tracks;
      final candidate = resolveActiveSecondarySubtitleTrackId(
        secondarySid: trackId,
        tracks: tracks,
      );
      final primary = candidate == null ? null : await _readPrimarySubtitleTrackId();
      if (!_hasCurrentMedia(generation)) return;
      await _writeSecondarySubtitleTrack(candidate == primary ? null : candidate);
    });
  }

  Future<String?> _readPrimarySubtitleTrackId() async {
    final sid = (await playerBackend.getEngineProperty('sid'))?.trim();
    if (sid == 'no') return null;
    if (int.tryParse(sid ?? '') != null) return sid;
    final current = await playerBackend.getEngineProperty('current-tracks/sub/id');
    if (int.tryParse(current ?? '') != null) return current;
    return playerBackend.currentState.tracks.where((track) =>
        track.type == TrackType.subtitle && track.isSelected &&
        track.id != _secondarySubtitleTrackId.value).firstOrNull?.id;
  }

  Future<void> _writeSecondarySubtitleTrack(String? id) async {
    final applied = await _setSubtitleProperty('secondary-sid', id ?? 'no');
    if (!_disposed && (applied || id == null)) {
      _secondarySubtitleTrackId.value = id;
    }
  }

  Future<void> _cycleTrack(TrackType type) {
    final generation = _mediaSessionGeneration;
    return _serializeMediaTransition(() async {
      if (!_hasCurrentMedia(generation)) return;
      final tracks = playerBackend.currentState.tracks
          .where((track) => track.type == type && track.id != 'no' && track.id != 'auto')
          .toList();
      if (tracks.isEmpty) return;
      final selected = tracks.indexWhere((track) => track.isSelected);
      final next = selected + 1;
      final id = next == tracks.length && type == TrackType.subtitle
          ? 'no'
          : tracks[next % tracks.length].id;
      await _selectTrack(type, id, generation);
    });
  }

  Future<void> togglePlayPause() => playerBackend.togglePlayPause();

  Future<void> seekTo(Duration pos, {bool exact = false}) async {
    _manualSeekSinceOpen = true;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.markPlaybackSeek();
    _clockPll.hardSync(
      position: _clampClockPosition(pos),
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: _playbackState.rate,
      isPlaying: _playbackState.isPlaying,
      duration: _playbackState.duration,
    );
    await playerBackend.seek(pos, exact: exact);
  }

  Future<void> seekBy(Duration delta) =>
      seekTo(_playbackState.position + delta);

  /// Public rate write path. While the speed lock is engaged, requests above
  /// 1.0x are clamped to 1.0x with one light toast (explicit user action);
  /// this also guards the long-press boost restore (`_preBoostRate`).
  Future<void> setRate(double rate) => _setRate(rate, publishGlobally: true);

  Future<void> _setRate(double rate, {required bool publishGlobally}) async {
    final clamped = speedLocked && rate > 1.0 ? 1.0 : rate;
    if (clamped != rate) {
      _announceSpeedLock(publishGlobally: publishGlobally);
    }
    await audioCoordinator.setPlaybackRate(clamped);
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.setPlaybackRate(clamped);
    _clockPll.hardSync(
      position: interpolatedPosition,
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: clamped,
      isPlaying: _playbackState.isPlaying,
      duration: _playbackState.duration,
    );
  }

  void _announceSpeedLock({required bool publishGlobally}) {
    _publishToast(
      '增强模式下倍速已锁定 1.0x',
      subtitle: '可在播放设置中允许增强时倍速',
      publishGlobally: publishGlobally,
    );
  }

  Future<void> setVolume(double volume) => audioCoordinator.setVolume(volume);

  Future<void> toggleMute() => audioCoordinator.toggleMute();

  String _trackSeriesKey(MediaItem item) {
    // Use the same filename parser as the background identity resolver so
    // track memory is available before the local file hash has finished.
    final title = item.kind == MediaSourceKind.localFile
        ? LocalFileMediaSourceProvider.parseTitleAndEpisode(
            p.basenameWithoutExtension(item.locator),
          ).title
        : item.metadata['seriesTitle'];
    return _resolveSeriesKey(item, item.episodeIdentity, fallbackTitle: title);
  }

  static String _trackHint(TrackInfo track) {
    final metadata = [track.language, track.title, track.codec]
        .map((value) => value?.trim().toLowerCase() ?? '')
        .toList();
    if (metadata[0].isEmpty && metadata[1].isEmpty) return 'id:${track.id}';
    return jsonEncode([...metadata, track.isExternal]);
  }

  Future<void> _restoreSeriesTracks(int generation) async {
    final item = _currentItem;
    if (item == null || !_isCurrentMediaSession(generation)) return;
    final key = _trackSeriesKey(item);
    final memory = _settingsStore.seriesTrackMemory
        .where((entry) => entry.seriesKey == key)
        .firstOrNull;
    if (memory == null) return;

    var usedMemory = false;
    for (final type in [TrackType.audio, TrackType.subtitle]) {
      if (!_isCurrentMediaSession(generation)) break;
      if (_manuallySelectedTracks.contains(type) || _appliedTrackMemory.contains(type)) {
        continue;
      }
      final hint = type == TrackType.audio
          ? memory.audioTrackHint
          : memory.subtitleTrackHint;
      if (hint == null) continue;
      final tracks = playerBackend.currentState.tracks;
      final match = tracks.where((track) =>
          track.type == type && _trackHint(track) == hint).firstOrNull;
      final id = hint == 'no' ? 'no' : match?.id;
      if (id == null || tracks.isEmpty) continue;
      _appliedTrackMemory.add(type);
      try {
        if (match?.isSelected != true) await playerBackend.selectTrack(type, id);
        usedMemory = true;
      } catch (_) {
        // mpv's automatic language/default selection remains available.
      }
    }
    if (usedMemory && _isCurrentMediaSession(generation)) {
      await _settingsStore.rememberSeriesTracks(key);
    }
  }

  Future<void> selectTrack(TrackType type, String id) {
    final generation = _mediaSessionGeneration;
    return _serializeMediaTransition(() => _selectTrack(type, id, generation));
  }

  Future<void> _selectTrack(TrackType type, String id, int generation) async {
    if (!_isCurrentMediaSession(generation)) return;
    final item = _currentItem;
    if (item != null &&
        (!_currentItemIsOpen || _backendOpeningGeneration != generation)) {
      return;
    }
    final remember = item != null && type != TrackType.video;
    final track = _playbackState.tracks
        .where((track) => track.type == type && track.id == id)
        .firstOrNull;
    if (remember) _manuallySelectedTracks.add(type);
    if (type == TrackType.subtitle && id == _secondarySubtitleTrackId.value) {
      await _writeSecondarySubtitleTrack(null);
      if (!_isCurrentMediaSession(generation)) return;
    }
    await playerBackend.selectTrack(type, id);
    if (type == TrackType.subtitle && id == 'auto' && _isCurrentMediaSession(generation)) {
      final secondary = _secondarySubtitleTrackId.value;
      if (secondary != null && secondary == await _readPrimarySubtitleTrackId() &&
          _isCurrentMediaSession(generation)) {
        await _writeSecondarySubtitleTrack(null);
      }
    }
    if (!remember || !_isCurrentMediaSession(generation)) return;
    final hint = switch (id) {
      'auto' => '',
      'no' => 'no',
      _ => track == null ? null : _trackHint(track),
    };
    if (hint == null) return;
    await _settingsStore.rememberSeriesTracks(
      _trackSeriesKey(item),
      audioTrackHint: type == TrackType.audio ? hint : null,
      subtitleTrackHint: type == TrackType.subtitle ? hint : null,
    );
  }

  Future<void> toggleFullscreen() =>
      playerBackend.surfaceHost.toggleFullscreen();

  Future<void> togglePictureInPicture() async {
    final host = playerBackend.surfaceHost;
    await host.togglePictureInPicture();
    _windowState = host.currentWindowState;
    notifyListeners();
  }

  Future<void> beginWindowDrag() =>
      playerBackend.surfaceHost.beginWindowDrag();

  Future<void> minimizeWindow() =>
      playerBackend.surfaceHost.minimizeWindow();

  Future<void> toggleMaximizeWindow() =>
      playerBackend.surfaceHost.toggleMaximizeWindow();

  void _scheduleWindowBoundsSave() {
    if (!_settingsStore.persistToDisk || _windowClose != null) return;
    _windowBoundsDebounce?.cancel();
    _windowBoundsDebounce = Timer(const Duration(milliseconds: 300), () {
      unawaited(_saveWindowBounds());
    });
  }

  Future<void> _saveWindowBounds() async {
    if (!_settingsStore.persistToDisk) return;
    final revision = ++_windowBoundsSaveRevision;
    final host = playerBackend.surfaceHost;
    final saved = await host.getWindowBounds();
    if (saved == null) return;
    final bounds = resolveRestorableWindowBounds(
      saved: saved,
      activeWorkAreas: await host.getMonitorWorkAreas(),
    );
    if (bounds != null && !_disposed && revision == _windowBoundsSaveRevision) {
      await _settingsStore.setWindowBounds(bounds);
    }
  }

  Future<void> closeWindow() => _windowClose ??= _closeWindow();

  Future<void> _closeWindow() async {
    await setSleepTimerAction(SleepTimerAction.off);
    _windowBoundsDebounce?.cancel();
    cancelHoldCompare();
    _advanceMediaSession();
    await _holdCompareTransition;
    _danmakuAutoLoad.cancelActive();
    _finishOpening();
    await _saveWindowBounds();
    try {
      await cancelManagedRuntimeDownload();
    } catch (_) {
      // Never block window close if installer cancellation throws.
    }
    await _persistCurrentWatchProgress(force: true);
    try {
      // The native host closes right after this; the sidecar must be reaped
      // (or its startup withdrawn) before the process can lose its Dart side.
      await danmakuPipeline.clear();
    } catch (_) {
      // Sidecar shutdown must never block window close.
    }
    await playerBackend.surfaceHost.closeWindow();
  }

  Future<List<String>> _updateProtectedPaths() async {
    final enhancement = enhancementService;
    await enhancement?.load();
    return [
      runtimeConfig.ajiRuntimeRoot,
      runtimeConfig.animejanaiConfPath,
      runtimeConfig.defaultMediaDir,
      runtimeConfig.mpvLogFile,
      if (enhancement != null) enhancement.preferences.byorRoot,
      if (enhancement?.managedStore case final store?) store.rootDir,
    ];
  }

  Future<void> _shutdownPlaybackForUpdate() {
    final pending = _updateShutdown;
    if (pending != null) return pending;
    if (_disposed || busy) {
      throw const FormatException('播放器正在切换媒体或画质，请稍后重试');
    }
    return _updateShutdown = _releasePlaybackForUpdate();
  }

  void _maybeRunSleepTimer() {
    final action = _sleepTimer.value;
    final generation = _mediaSessionGeneration;
    if (action == SleepTimerAction.off || _sleepTimerRunning ||
        _updateShutdown != null || !_hasCurrentMedia(generation) ||
        _playbackState.status != PlaybackStatus.completed ||
        _playbackState.currentUri != _backendOpeningUri) {
      return;
    }
    _sleepTimerRunning = true;
    unawaited(_runSleepTimer(action, generation, _sleepTimerRevision));
  }

  Future<void> _runSleepTimer(SleepTimerAction action, int generation, int revision) async {
    try {
      await _persistCurrentWatchProgress(force: true);
      if (!_isCurrentMediaSession(generation) || revision != _sleepTimerRevision ||
          _windowClose != null || _updateShutdown != null) {
        return;
      }
      _currentItemIsOpen = false;
      final release = _updateShutdown = _releasePlaybackForUpdate(keepWindow: true);
      _sleepTimer.value = SleepTimerAction.off;
      await release;
      if (_disposed || _windowClose != null) return;
      switch (action) {
        case SleepTimerAction.off:
          break;
        case SleepTimerAction.quitApp:
          await (_onRequestAppExit ?? closeWindow)();
        case SleepTimerAction.systemSleep:
          await (_onRequestSystemSleep ?? _requestSystemSleep)();
      }
    } catch (_) {
      _publishToast('无法执行睡眠定时操作', kind: VelaToastKind.error);
    } finally {
      _sleepTimerRunning = false;
      if (revision != _sleepTimerRevision && _isCurrentMediaSession(generation)) {
        _maybeRunSleepTimer();
      }
    }
  }

  static Future<void> _requestSystemSleep() async {
    if (!Platform.isWindows) throw UnsupportedError('Windows system sleep');
    await Isolate.run(_suspendWindows);
  }

  static void _suspendWindows() {
    final kernel = ffi.DynamicLibrary.open('kernel32.dll');
    final security = ffi.DynamicLibrary.open('advapi32.dll');
    final power = ffi.DynamicLibrary.open('powrprof.dll');
    final suspend = power.lookupFunction<
        ffi.Uint8 Function(ffi.Uint8, ffi.Uint8, ffi.Uint8),
        int Function(int, int, int)>('SetSuspendState');
    final alloc = kernel.lookupFunction<ffi.Pointer<ffi.Void> Function(ffi.Uint32, ffi.UintPtr),
        ffi.Pointer<ffi.Void> Function(int, int)>('LocalAlloc');
    final free = kernel.lookupFunction<ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>),
        ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>)>('LocalFree');
    final process = kernel.lookupFunction<ffi.IntPtr Function(), int Function()>('GetCurrentProcess');
    final close = kernel.lookupFunction<ffi.Int32 Function(ffi.IntPtr),
        int Function(int)>('CloseHandle');
    final lastError = kernel.lookupFunction<ffi.Uint32 Function(), int Function()>('GetLastError');
    final openToken = security.lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Uint32, ffi.Pointer<ffi.IntPtr>),
        int Function(int, int, ffi.Pointer<ffi.IntPtr>)>('OpenProcessToken');
    final lookupPrivilege = security.lookupFunction<
        ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint32>),
        int Function(ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint8>, ffi.Pointer<ffi.Uint32>)>(
      'LookupPrivilegeValueA',
    );
    final adjust = security.lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Int32, ffi.Pointer<_WindowsTokenPrivileges>,
          ffi.Uint32, ffi.Pointer<_WindowsTokenPrivileges>, ffi.Pointer<ffi.Uint32>),
        int Function(int, int, ffi.Pointer<_WindowsTokenPrivileges>,
          int, ffi.Pointer<_WindowsTokenPrivileges>, ffi.Pointer<ffi.Uint32>)>(
      'AdjustTokenPrivileges',
    );

    final allocations = <ffi.Pointer<ffi.Void>>[];
    ffi.Pointer<T> allocate<T extends ffi.NativeType>(int size) {
      const zeroInitialize = 0x0040;
      final pointer = alloc(zeroInitialize, size);
      if (pointer == ffi.nullptr) throw StateError('LocalAlloc failed');
      allocations.add(pointer);
      return pointer.cast<T>();
    }

    var token = 0;
    try {
      const privilegeName = 'SeShutdownPrivilege';
      const queryAndAdjustPrivileges = 0x0008 | 0x0020;
      const privilegeEnabled = 0x0002;
      final tokenOut = allocate<ffi.IntPtr>(ffi.sizeOf<ffi.IntPtr>());
      if (openToken(process(), queryAndAdjustPrivileges, tokenOut) == 0) {
        throw StateError('OpenProcessToken failed (${lastError()})');
      }
      token = tokenOut.value;
      final name = allocate<ffi.Uint8>(privilegeName.length + 1);
      name.asTypedList(privilegeName.length).setAll(0, privilegeName.codeUnits);
      final luid = allocate<ffi.Uint32>(2 * ffi.sizeOf<ffi.Uint32>());
      if (lookupPrivilege(ffi.nullptr, name, luid) == 0) {
        throw StateError('LookupPrivilegeValue failed (${lastError()})');
      }
      final size = ffi.sizeOf<_WindowsTokenPrivileges>();
      final requested = allocate<_WindowsTokenPrivileges>(size);
      final previous = allocate<_WindowsTokenPrivileges>(size);
      final returnedLength = allocate<ffi.Uint32>(ffi.sizeOf<ffi.Uint32>());
      requested.ref
        ..count = 1
        ..luidLow = luid[0]
        ..luidHigh = luid[1]
        ..attributes = privilegeEnabled;
      try {
        final adjusted = adjust(token, 0, requested, size, previous, returnedLength);
        final error = lastError();
        if (adjusted == 0 || error != 0) {
          throw StateError('AdjustTokenPrivileges failed ($error)');
        }
        if (suspend(0, 0, 0) == 0) {
          throw StateError('SetSuspendState failed (${lastError()})');
        }
      } finally {
        if (previous.ref.count != 0) {
          adjust(token, 0, previous, 0, ffi.nullptr, ffi.nullptr);
        }
      }
    } finally {
      if (token != 0) close(token);
      for (final pointer in allocations) {
        free(pointer);
      }
    }
  }

  Future<void> _releasePlaybackForUpdate({bool keepWindow = false}) async {
    cancelHoldCompare();
    _resetChapterState();
    await _backendWarmup;
    await _mediaTransition;
    _advanceMediaSession();
    _danmakuAutoLoad.cancelActive();
    _pendingDanmakuLoad = null;
    final backend = playerBackend;
    final disposeBackend = keepWindow && backend is LibmpvPlanBPlayerBackend &&
        backend.surfaceHost is Win32PlanBSurfaceHost
        ? backend.disposeKeepingSurfaceHost
        : backend.dispose;
    Object? failure;
    StackTrace? failureStack;
    for (final release in <Future<void> Function()>[
      () async { await _holdCompareTransition; },
      cancelManagedRuntimeDownload,
      () async {
        try {
          await _persistCurrentWatchProgress(force: true);
        } finally {
          _currentItemIsOpen = false;
        }
      },
      audioCoordinator.dispose,
      backend.stop,
      danmakuPipeline.dispose,
      qualityEngine.dispose,
      disposeBackend,
    ]) {
      try {
        await release();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  void toggleDanmakuVisible() {
    _danmakuVisible = !_danmakuVisible;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(
        mediaActive: _mediaVisible,
        danmakuEnabled: _danmakuVisible,
      ));
    }
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend &&
        backend.classicDanmakuActive) {
      unawaited(backend.setMpvDanmakuVisible(_danmakuVisible));
    }
    _danmakuSettingsChanges.value++;
    notifyListeners();
  }

  void setDanmakuOpacity(double opacity) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(opacity: opacity.clamp(0.1, 1.0)),
    ));
  }

  void setDanmakuDisplayArea(double area) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(displayArea: area.clamp(0.15, 1.0)),
    ));
  }

  void setDanmakuFontScale(double scale) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(fontScale: scale.clamp(0.3, 2.0)),
    ));
  }

  void setDanmakuScrollSpeed(double speed) =>
      _setDanmakuStyle(scrollSpeed: speed.clamp(0.5, 2.0));

  void setDanmakuScaleWithScreen(bool value) =>
      _setDanmakuStyle(scaleWithScreen: value);

  void setDanmakuAvoidSubtitles(bool value) =>
      _setDanmakuStyle(avoidSubtitles: value);

  void setDanmakuFontFamily(String family) => _setDanmakuStyle(fontFamily: family);

  void setDanmakuBold(bool value) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(fontWeightIndex: value ? 2 : 0),
    ));
  }

  void setDanmakuStrokeStyle(DanmakuStrokeStyle style) {
    if (style != DanmakuStrokeStyle.none) {
      _setDanmakuStyle(strokeStyle: style, publish: false);
    }
    unawaited(updateDanmakuFilter((config) => config.copyWith(
      strokeEnabled: style != DanmakuStrokeStyle.none,
      strokeWidth: switch (style) {
        DanmakuStrokeStyle.heavy => 3.5,
        DanmakuStrokeStyle.outline => DanmakuFilterConfig.defaults.strokeWidth,
        _ => config.strokeWidth,
      },
    )));
  }

  void resetDanmakuStyleDefaults() {
    _danmakuStyle = defaultDanmakuPresentationStyle;
    unawaited(updateDanmakuFilter((_) => DanmakuFilterConfig.defaults));
  }

  Future<void> updateDanmakuFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) async {
    if (_disposed) return;
    await _applyDanmakuPreferences(mutate(danmakuFilterConfig), persist: true);
  }

  void _setDanmakuStyle({
    double? scrollSpeed,
    bool? scaleWithScreen,
    bool? avoidSubtitles,
    String? fontFamily,
    DanmakuStrokeStyle? strokeStyle,
    bool publish = true,
  }) {
    if (_disposed) return;
    _danmakuStyle = (
      scrollSpeed: scrollSpeed ?? _danmakuStyle.scrollSpeed,
      scaleWithScreen: scaleWithScreen ?? _danmakuStyle.scaleWithScreen,
      avoidSubtitles: avoidSubtitles ?? _danmakuStyle.avoidSubtitles,
      fontFamily: fontFamily ?? _danmakuStyle.fontFamily,
      strokeStyle: strokeStyle ?? _danmakuStyle.strokeStyle,
    );
    if (publish) unawaited(updateDanmakuFilter((config) => config));
  }

  Future<void> _loadDanmakuPreferences() async {
    final store = _danmakuBindingCache;
    if (store is! DiskDanmakuBindingStore) return;
    final initialFilter = danmakuFilterConfig;
    final initialStyle = _danmakuStyle;
    await store.load();
    if (_disposed || !identical(initialFilter, danmakuFilterConfig) ||
        initialStyle != _danmakuStyle) {
      return;
    }
    final saved = store.danmakuPreferences;
    if (saved == null) return;
    final speed = saved['scrollSpeed'];
    final family = saved['fontFamily'];
    final style = DanmakuStrokeStyle.values
        .where((value) => value.name == saved['strokeStyle'])
        .firstOrNull;
    _setDanmakuStyle(
      scrollSpeed: speed is num && speed.isFinite
          ? speed.toDouble().clamp(0.5, 2.0)
          : null,
      scaleWithScreen: saved['scaleWithScreen'] is bool
          ? saved['scaleWithScreen'] as bool
          : null,
      avoidSubtitles: saved['avoidSubtitles'] is bool
          ? saved['avoidSubtitles'] as bool
          : null,
      fontFamily: family is String && family.isNotEmpty ? family : null,
      strokeStyle: style == DanmakuStrokeStyle.none ? null : style,
      publish: false,
    );
    final config = DanmakuFilterConfig.fromJson(saved);
    await _applyDanmakuPreferences(
      style == DanmakuStrokeStyle.none && !saved.containsKey('strokeEnabled')
          ? config.copyWith(strokeEnabled: false)
          : config,
      persist: false,
    );
  }

  Future<void> _applyDanmakuPreferences(
    DanmakuFilterConfig config, {
    required bool persist,
  }) async {
    final pipeline = danmakuPipeline;
    final Future<void> applied;
    if (pipeline is VelaDanmakuPipeline) {
      applied = pipeline.updateFilter(config, presentationStyle: _danmakuStyle);
      _danmakuSources = pipeline.currentSources;
      _densityBuckets = pipeline.currentDensityBuckets;
    } else {
      _fallbackDanmakuFilter = config;
      applied = pipeline.updateFilter(config);
    }
    final store = _danmakuBindingCache;
    final saved = persist && store is DiskDanmakuBindingStore
        ? store.saveDanmakuPreferences({
            ...config.toJson(),
            'scrollSpeed': _danmakuStyle.scrollSpeed,
            'scaleWithScreen': _danmakuStyle.scaleWithScreen,
            'avoidSubtitles': _danmakuStyle.avoidSubtitles,
            'fontFamily': _danmakuStyle.fontFamily,
            'strokeStyle': _danmakuStyle.strokeStyle.name,
          })
        : null;
    _danmakuSettingsChanges.value++;
    await applied;
    await saved;
  }

  Future<void> sendDanmaku({
    required String text,
    DanmakuMode mode = DanmakuMode.scrollRtl,
    int colorArgb = 0xFFFFFFFF,
    double fontSize = 25.0,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final episodeKey =
        _currentIdentity?.episodeKey ?? _currentItem?.id ?? 'default-session';
    final res = await danmakuPipeline.sendComment(
      DanmakuSendRequest(
        episodeKey: episodeKey,
        timestamp: interpolatedPosition,
        text: trimmed,
        mode: mode,
        colorArgb: colorArgb,
        fontSize: fontSize,
      ),
    );
    pushToast(
      res.persistedLocally ? '弹幕已发送（本地已保存）' : '弹幕已发送',
      subtitle: trimmed,
      kind: VelaToastKind.success,
    );
  }

  Future<void> adjustSourceOffset(String sourceId, Duration delta) async {
    final source = _danmakuSources.where((s) => s.sourceId == sourceId).firstOrNull;
    if (source == null) return;
    await danmakuPipeline.setSourceOffset(sourceId, source.offset + delta);
  }

  Future<void> toggleSourceEnabled(String sourceId, bool enabled) =>
      danmakuPipeline.setSourceEnabled(sourceId, enabled);

  void _maybePersistProgress() {
    if (!_mediaVisible || _currentItem == null) return;
    final now = DateTime.now();
    if (now.difference(_lastHistoryPersistAt) < const Duration(seconds: 5)) {
      return;
    }
    unawaited(_persistCurrentWatchProgress(force: false));
  }

  Future<void> _persistCurrentWatchProgress({required bool force}) async {
    final item = _currentItem;
    if (item == null || !_currentItemIsOpen) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastHistoryPersistAt) < const Duration(seconds: 5)) {
      return;
    }
    _lastHistoryPersistAt = now;
    final previous = historyStore.findByLocator(item.locator);
    final identity = _currentIdentity;
    final position = _pendingInheritedPosition ?? _playbackState.position;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : (_pendingInheritedDuration ?? Duration.zero);
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
    await historyStore.upsert(
      RecentWatchEntry(
        locator: item.locator,
        displayTitle: item.displayTitle,
        episodeKey: identity?.episodeKey ?? previous?.episodeKey ?? item.id,
        lastPosition: position,
        duration: duration,
        lastOpenedAt: now,
        lastSlot: activeSlotSpec.customSlotId == null ? activeSlot : 0,
        partialHash16Mb: identity?.partialFileHash16Mb ??
            previous?.partialHash16Mb,
        bangumiSubjectId: identity?.series.bangumiId,
        seriesKey: identity?.series.seriesKey,
        episodeNumber: identity?.episodeNumber,
      ),
    );
  }

  String formatDiagnosticsReport(double uiFps) {
    final buf = StringBuffer()
      ..writeln('=== Vela Stage 1 M3 · Plan B Vulkan wid + Flutter ===')
      ..writeln('time: ${DateTime.now().toIso8601String()}')
      ..writeln('uptime: ${_uptime.elapsed.inSeconds}s')
      ..writeln('数据目录: $dataDirDisplay')
      ..writeln('wid: ${_nativeWid ?? 'null'}')
      ..writeln('uiTickerFps: ${uiFps.toStringAsFixed(1)}')
      ..writeln('activeSlot: $activeSlot (${activeSlotSpec.name})')
      ..writeln('lastSwitchMs: ${lastSwitchMs ?? 'n/a'}')
      ..write(enhancementCoordinator.formatDiagnostics())
      ..writeln('filterAttached: ${qualityEngine.isFilterAttached}')
      ..writeln('filterFailed: ${qualityEngine.isFilterFailed}')
      ..writeln('libmpv: ${runtimeConfig.resolveLibmpvPath() ?? 'NOT FOUND'}')
      ..writeln(
        'gpuAdapters: ${_gpuAdapters.isEmpty ? 'n/a' : _gpuAdapters.map((a) => a.label).join(' | ')}',
      )
      ..writeln(
        'effectiveHwdec: ${_effectiveHwdec.isEmpty ? runtimeConfig.defaultHwdec : _effectiveHwdec}',
      )
      ..writeln('planBLog: ${p.join(Directory.systemTemp.path, 'vela_planb.log')}')
      ..writeln('mpvLogLevel: ${runtimeConfig.mpvLogLevel.name}')
      ..writeln(
        'animejanai.conf: ${enhancementCoordinator.redactDiagnostics(runtimeConfig.animejanaiConfPath)} '
        '(exists=${runtimeConfig.confExists})',
      )
      ..writeln('--- telemetry ---')
      ..writeln('vo = ${_telemetry.vo}')
      ..writeln('current-vo = ${_telemetry.currentVo}')
      ..writeln('gpu-api = ${_telemetry.gpuApi}')
      ..writeln('hwdec = ${_telemetry.hwdec}')
      ..writeln('hwdec-current = ${_telemetry.hwdecCurrent}')
      ..writeln('video-sync = ${_telemetry.videoSync}')
      ..writeln('interpolation = ${_telemetry.interpolation}')
      ..writeln(
        'estimated-vf-fps = ${_telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a'}',
      )
      ..writeln('frame-drop-count = ${_telemetry.frameDropCount}')
      ..writeln('decoder-frame-drop-count = ${_telemetry.decoderFrameDropCount}')
      ..writeln(
        'output = ${_telemetry.outputWidth}x${_telemetry.outputHeight}',
      )
      ..writeln(
        'subtitleGuard = ${playerBackend is LibmpvPlanBPlayerBackend ? (playerBackend as LibmpvPlanBPlayerBackend).appliedSubtitleGuardOptions : "n/a"}',
      )
      ..writeln(
        'danmakuRenderer = ${usesMpvDanmaku ? "mpv (uosc_danmaku OSD)" : "flutter overlay"}',
      )
      ..writeln('mpvDanmakuScriptReady = $mpvDanmakuScriptReady')
      ..writeln('mpvDanmakuCount = $mpvDanmakuCount')
      ..writeln(
        'danmakuStyle = ${danmakuScaleWithScreen ? "screen-scaled" : "fixed"} · font=${(danmakuFontScale * 100).round()}% · speed=${danmakuScrollSpeed.toStringAsFixed(2)}x · avoidSubs=$danmakuAvoidSubtitles · colored=${danmakuFilterConfig.showColored}',
      )
      ..writeln(
        'danmuServers = ${runtimeConfig.danmuServers.map((s) => s.url).join(', ')}',
      )
      ..writeln(
        'danmuLastServer = ${danmakuPipeline is VelaDanmakuPipeline ? (danmakuPipeline as VelaDanmakuPipeline).lastMatchedServerUrl : "n/a"}',
      )
      ..writeln(
        'danmuLastLabel = ${danmakuPipeline is VelaDanmakuPipeline ? (danmakuPipeline as VelaDanmakuPipeline).lastMatchedLabel : "n/a"}',
      )
      ..writeln(
        'danmuSidecarLog = ${danmakuPipeline is VelaDanmakuPipeline ? (danmakuPipeline as VelaDanmakuPipeline).sidecarLogPath : "n/a"}',
      )
      ..writeln('danmuSidecarError = $danmakuSidecarError')
      ..writeln('vf = ${enhancementCoordinator.redactDiagnostics(_telemetry.vf)}')
      ..writeln('--- logs (${_logs.length}) ---');
    for (final entry in _logs) {
      buf.writeln(
        enhancementCoordinator.redactDiagnostics(
          '[${entry.level.name}] ${entry.prefix}: ${entry.message}',
        ),
      );
    }
    return buf.toString();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _wakeLock.dispose();
    final startupService = _startupService;
    if (startupService is LocalStartupService) startupService.dispose();
    _selfUpdate?.dispose();
    _dismissEmptyStartup = null;
    _danmakuAutoLoad.dispose();
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.timelineChanges.removeListener(_refreshBurstPeaks);
    }
    _burstPeaks.dispose();
    _danmakuBlockRuleStore.dispose();
    _danmakuSettingsChanges.dispose();
    _playbackPreferences.dispose();
    _sleepTimer.dispose();
    _secondarySubtitleTrackId.dispose();
    _hwdecPolicy.dispose();
    _aspectPreset.dispose();
    _chapterRetry?.cancel();
    _chapters.dispose();
    _activeChapter.dispose();
    _skipSuggestion.dispose();
    _holdCompareTimer?.cancel();
    _holdCompareLifecycle?.dispose();
    _holdCompare.dispose();
    _subDelaySeconds.dispose();
    final audioShutdown = audioCoordinator.dispose();
    _toast.dispose();
    unawaited(_persistCurrentWatchProgress(force: true));
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _titleMatcher.dispose();
    final searchClient = _bangumiSearchClient;
    if (searchClient is HttpBangumiSearchClient) {
      searchClient.close();
    }
    _displayInfo.dispose();
    _playbackPositionNotifier.dispose();
    _telemetryNotifier.dispose();
    _openingMediaNotifier.dispose();
    _windowBoundsDebounce?.cancel();
    _startupSurfaceHost?.onGeometrySettled = null;
    _startupSurfaceHost?.onCloseRequested = null;
    enhancementCoordinator.dispose();
    if (_updateShutdown != null) {
      final host = playerBackend.surfaceHost;
      if (host is Win32PlanBSurfaceHost) {
        unawaited(_updateShutdown!.then(
          (_) => host.dispose(),
          onError: (Object _) => host.dispose(),
        ));
      }
      super.dispose();
      return;
    }
    unawaited(danmakuPipeline.dispose());
    // A backend being initialized may still acquire its native resources.
    // Release them after that attempt has left the initialization path.
    void disposeBackend() {
      unawaited(qualityEngine.dispose());
      unawaited(audioShutdown.then((_) => playerBackend.dispose()));
    }
    final warmup = _backendWarmup;
    if (warmup == null || _initialized) {
      disposeBackend();
    } else {
      unawaited(warmup.whenComplete(disposeBackend));
    }
    super.dispose();
  }
}

/// Convenience helper for building production Windows controller dependencies.
VelaPlayerController createDesktopVelaController(
  VelaRuntimeConfig config, {
  AppSettingsStore? settingsStore,
  StartupBatchScheduler? scheduleStartupBatch,
}) {
  final surfaceHost = Win32PlanBSurfaceHost();
  final backend = LibmpvPlanBPlayerBackend(
    surfaceHost: surfaceHost,
    mpvDanmakuEnabled: config.usesMpvDanmaku,
    danmuApiEndpoint: config.danmuApiEndpoint,
    danmuApiServersSpec: config.danmuApiServersSpec,
    mpvLogFile: config.mpvLogFile,
  );
  final quality = AnimeJaNaiQualityEngine(backend: backend);
  final managedStore = ManagedRuntimeStore();
  final enhancement = VelaEnhancementService(
    qualityEngine: quality,
    managedStore: managedStore,
  );
  late final VelaPlayerController controller;
  final enhancementInstaller = EnhancementInstallerService(
    store: managedStore,
    readActiveSource: () => enhancement.preferences.runtimeSource,
    readByorBound: () => enhancement.preferences.hasByorRoot,
    readProxyOverride: () => enhancement.preferences.proxyOverride,
    onInstallActivated: () => controller.enhancementCoordinator.refreshAfterManagedInstall(),
    onBeforeUninstall: () => controller.enhancementCoordinator.prepareForManagedUninstall(),
  );
  final history = LocalWatchHistoryStore();
  final media = LocalFileMediaSourceProvider(
    historyStore: history,
    defaultDirectory: config.defaultMediaDir,
  );
  final blockRuleStore = DanmakuBlockRuleStore();
  final settings = settingsStore ?? AppSettingsStore();
  final danmaku = VelaDanmakuPipeline(
    blockRuleStore: blockRuleStore,
    runtimeSettings: settings,
    sidecarClient: DanmuApiSidecarClient(
      baseEndpoint: config.danmuApiEndpoint,
      launcherPath: config.danmuApiLauncherPath,
      serverEndpoints: config.danmuServers,
    ),
  );
  controller = VelaPlayerController(
    runtimeConfig: config,
    playerBackend: backend,
    qualityEngine: quality,
    danmakuPipeline: danmaku,
    danmakuBlockRuleStore: blockRuleStore,
    mediaProvider: media,
    identityResolver: media,
    historyStore: history,
    settingsStore: settings,
    scheduleStartupBatch: scheduleStartupBatch,
    danmakuBindingCache: DiskDanmakuBindingStore(),
    droppedFilesStream: surfaceHost.droppedFilesStream,
    bangumiSearchClient: HttpBangumiSearchClient(),
    enhancementService: enhancement,
    enhancementInstaller: enhancementInstaller,
  );
  return controller;
}

/// Offline default: display metadata still works (manual overrides + filename
/// fallback) when no network adapter was injected.
class _SilentBangumiSearchClient implements BangumiSearchClient {
  const _SilentBangumiSearchClient();

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async =>
      const <BangumiSubjectCandidate>[];
}

class _PlaybackHwdecListenable implements ValueListenable<ResolvedHwdecPolicy> {
  _PlaybackHwdecListenable(
    this._policy,
    Listenable activeSlot,
    Listenable qualitySlots,
  ) : _changes = Listenable.merge([_policy, activeSlot, qualitySlots]);

  final ValueListenable<ResolvedHwdecPolicy> _policy;
  final Listenable _changes;

  @override
  ResolvedHwdecPolicy get value => _policy.value;

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => _changes.removeListener(listener);
}
