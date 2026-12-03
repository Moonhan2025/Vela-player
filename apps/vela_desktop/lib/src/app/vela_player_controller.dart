import 'dart:async';
import 'dart:convert';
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
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/bangumi_search_client.dart';
import '../media/local_file_media_source_provider.dart';
import '../playback/gpu_compat.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/managed_runtime_store.dart';
import '../quality/windows_proxy_resolver.dart';
import '../ui/slot_labels.dart';
import '../ui/vela_toast.dart';
import '../update/vela_self_update_controller.dart';
import '../update/windows_update_handoff.dart';
import 'app_settings_store.dart';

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
    required this.qualityEngine,
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this.identityResolver,
    required this.historyStore,
    AppSettingsStore? settingsStore,
    Stream<List<String>>? droppedFilesStream,
    BangumiSearchClient? bangumiSearchClient,
    BangumiTitleMatcher? titleMatcher,
    DanmakuBindingCacheStore? danmakuBindingCache,
    DanmakuAutoLoadCoordinator? danmakuAutoLoad,
    VelaEnhancementService? enhancementService,
    EnhancementInstallerService? enhancementInstaller,
    this._screenshotDirectory,
    this._screenshotFallbackDirectory,
  }) : _settingsStore = settingsStore ?? AppSettingsStore(persistToDisk: false),
       // ignore: prefer_initializing_formals
       _droppedFilesStream = droppedFilesStream,
       _bangumiSearchClient = bangumiSearchClient,
       _canSearchBangumi = bangumiSearchClient != null || titleMatcher != null,
       // ignore: prefer_initializing_formals
       _enhancementService = enhancementService,
       // ignore: prefer_initializing_formals
       _enhancementInstaller = enhancementInstaller,
       _titleMatcher = titleMatcher ??
           BangumiTitleMatcher(
             client: bangumiSearchClient ?? const _SilentBangumiSearchClient(),
             overrideStore: historyStore,
           ),
       _danmakuBindingCache =
           danmakuBindingCache ?? InMemoryDanmakuBindingCacheStore() {
    _danmakuAutoLoad = danmakuAutoLoad ??
        DanmakuAutoLoadCoordinator(bindingCache: _danmakuBindingCache);
    _enhancementStatus = ValueNotifier<EnhancementStatus>(
      _enhancementService?.status ?? EnhancementStatus.initial,
    );
    _enhancementDownloadState = ValueNotifier<EnhancementDownloadTaskState>(
      _enhancementInstaller?.downloadState.value ??
          EnhancementDownloadTaskState.idle,
    );
    _managedRuntimeState = ValueNotifier<ManagedRuntimeSnapshot>(
      _enhancementInstaller?.runtimeState.value ??
          ManagedRuntimeSnapshot.initial,
    );
    _enhancementInstaller?.downloadState.addListener(
      _syncEnhancementDownloadState,
    );
    _enhancementInstaller?.runtimeState.addListener(
      _syncManagedRuntimeState,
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
  final QualityProfileEngine qualityEngine;
  final DanmakuPipeline danmakuPipeline;
  final MediaSourceProvider mediaProvider;
  final MediaIdentityResolver identityResolver;
  final LocalWatchHistoryStore historyStore;
  final AppSettingsStore _settingsStore;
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

  /// Optional M5a enhancement runtime service. When absent (legacy tests and
  /// headless wiring) every enhancement method is a safe no-op.
  final VelaEnhancementService? _enhancementService;

  /// Optional M5b managed runtime download & release installer service.
  final EnhancementInstallerService? _enhancementInstaller;

  /// Live enhancement status. Deliberately a standalone [ValueNotifier]:
  /// status flips must never call [notifyListeners] or the whole playback
  /// stage (and the Plan B host sync) would rebuild.
  late final ValueNotifier<EnhancementStatus> _enhancementStatus;

  /// Live managed download progress and runtime snapshot. Updated via `.value`
  /// only; never calls [notifyListeners].
  late final ValueNotifier<EnhancementDownloadTaskState>
  _enhancementDownloadState;
  late final ValueNotifier<ManagedRuntimeSnapshot> _managedRuntimeState;
  Timer? _enhancementRangeRetry;
  int _enhancementRangeRetryAttempt = 0;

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
  List<QualitySlotSpec> _slots = <QualitySlotSpec>[
    AnimeJaNaiQualityEngine.passthroughSlot,
  ];
  int _activeSlot = 0;
  int? _lastSwitchMs;
  AutoTuneRecommendation? _recommendation;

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
  bool _busy = false;
  bool _mediaVisible = false;
  bool _danmakuVisible = true;
  DanmakuPresentationStyle _danmakuStyle = defaultDanmakuPresentationStyle;
  DanmakuFilterConfig _fallbackDanmakuFilter = DanmakuFilterConfig.defaults;
  final _danmakuSettingsChanges = ValueNotifier<int>(0);
  Future<void>? _danmakuPreferencesLoad;
  List<String> _localPlaylist = const <String>[];
  int _localPlaylistIndex = -1;
  final _playbackPreferences = ValueNotifier(PlaybackPreferences.defaults);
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
  final _audioDelaySeconds = ValueNotifier(0.0);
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
  int _enhancementHwdecLocks = 0;
  int _qualityTransitions = 0;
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
  Future<void>? _pendingDanmakuLoad;

  // Monotonic phase-locked clock for silky 120Hz+ danmaku interpolation.
  final Stopwatch _playbackStopwatch = Stopwatch()..start();
  final PlaybackClockPll _clockPll = PlaybackClockPll();

  bool get initialized => _initialized;
  bool get busy => _busy || _openingMediaNotifier.value.isOpening;
  bool get mediaVisible => _mediaVisible;

  /// Last danmu_api sidecar launch/probe error, empty when healthy.
  String get danmakuSidecarError {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.sidecarLastError : '';
  }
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
  /// Live M5a enhancement status for the capsule / control center / i-T page.
  /// Updated through `.value` only; never triggers [notifyListeners].
  ValueNotifier<EnhancementStatus> get enhancementStatus => _enhancementStatus;

  /// Live M5b managed download task progress; updated via `.value` only.
  ValueNotifier<EnhancementDownloadTaskState> get enhancementDownloadState =>
      _enhancementDownloadState;

  /// Live M5b managed runtime snapshot; updated via `.value` only.
  ValueNotifier<ManagedRuntimeSnapshot> get managedRuntimeState =>
      _managedRuntimeState;

  static const ValueListenable<List<EnhancementChainOption>>
      _emptyChainOptions =
      _ControllerConstantValueListenable<List<EnhancementChainOption>>(
    <EnhancementChainOption>[],
  );
  static const ValueListenable<EnhancementSlotBindings> _defaultSlotBindings =
      _ControllerConstantValueListenable<EnhancementSlotBindings>(
    EnhancementSlotBindings.defaults,
  );

  /// Available AnimeJaNai chains across managed and BYOR runtimes; updates
  /// via `ValueNotifier` without rebuilding the stage.
  ValueListenable<List<EnhancementChainOption>>
      get availableChainOptionsNotifier =>
          _enhancementService?.availableChainOptionsNotifier ??
          _emptyChainOptions;

  /// Persisted chain bindings for the three configurable enhancement cards.
  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier =>
      _enhancementService?.slotBindingsNotifier ?? _defaultSlotBindings;

  /// Redacted download-proxy mode the M5b installer resolved last, or `null`
  /// when no managed installer exists (BYOR-only / legacy setups). The value
  /// never carries a proxy host or port, only the `direct|system|custom` kind.
  DiagnosticProxyMode? get enhancementProxyMode =>
      _enhancementInstaller?.lastResolvedProxyMode;

  /// Exposed for tests and diagnostics wiring; `null` in legacy setups.
  VelaEnhancementService? get enhancementService => _enhancementService;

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
  List<QualitySlotSpec> get qualitySlots => _slots;
  int get activeSlot => _activeSlot;
  int? get lastSwitchMs => _lastSwitchMs;
  AutoTuneRecommendation? get recommendation => _recommendation;
  MediaItem? get currentItem => _currentItem;
  MediaEpisodeIdentity? get currentIdentity => _currentIdentity;
  List<DanmakuSourceInfo> get danmakuSources => _danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets => _densityBuckets;
  List<BackendLogEntry> get recentLogs => List<BackendLogEntry>.unmodifiable(_logs);
  List<RecentWatchEntry> get recentWatch => historyStore.entries;

  /// Read-only snapshot of the same-folder natural-order queue built by
  /// [_refreshLocalPlaylist]. The drawer reuses this snapshot so there is no
  /// second queue state in the UI layer.
  PlaybackQueue localQueueSnapshot() {
    if (_localPlaylist.isEmpty) {
      return const PlaybackQueue.empty();
    }
    final entries = <PlaybackQueueEntry>[
      for (final path in _localPlaylist)
        PlaybackQueueEntry(
          item: MediaItem(
            id: path,
            providerId: mediaProvider.providerId,
            kind: mediaProvider.kind,
            displayTitle: p.basename(path),
            locator: path,
          ),
          localPath: path,
          duration: historyStore.findByLocator(path)?.duration,
        ),
    ];
    final index = _localPlaylistIndex >= 0 &&
            _localPlaylistIndex < entries.length
        ? _localPlaylistIndex
        : -1;
    return PlaybackQueue(entries: entries, currentIndex: index);
  }

  /// Resume/progress lookup for a queue locator (delegates to history).
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      historyStore.findByLocator(locator);

  /// Immutable display-metadata map keyed by identityKey. Updated exclusively
  /// through this listenable (never through [notifyListeners]).
  ValueListenable<Map<String, MediaDisplayInfo>> get displayInfoListenable =>
      _displayInfo;

  /// Reuses the playback matcher's series cache and serial queue for home cards.
  Future<MediaDisplayInfo?> resolveRecentDisplayInfo(RecentWatchEntry entry) async {
    if (_disposed || !_canSearchBangumi) return null;
    return _titleMatcher.resolve(
      identityKey: entry.episodeKey,
      rawPathOrFileName: entry.locator,
      seriesFolderKey: _seriesFolderKeyFor(entry.locator),
    );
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
    if (!_mediaVisible || _playbackState.status != PlaybackStatus.completed) {
      return null;
    }
    return PlaybackEndState.completed(queue: localQueueSnapshot());
  }

  ValueListenable<PlaybackPreferences> get playbackPreferencesNotifier =>
      _playbackPreferences;
  ValueListenable<List<MediaChapter>> get chaptersListenable => _chapters;
  ValueListenable<MediaChapter?> get activeChapterListenable => _activeChapter;
  ValueListenable<ChapterSkipSuggestion?> get skipSuggestionListenable =>
      _skipSuggestion;
  ValueListenable<HoldCompareState> get holdCompareListenable => _holdCompare;
  ValueListenable<double> get subDelaySecondsListenable => _subDelaySeconds;
  ValueListenable<double> get audioDelaySecondsListenable => _audioDelaySeconds;

  ValueListenable<VideoAspectPreset> get videoAspectPresetNotifier =>
      _aspectPreset;
  ValueListenable<ResolvedHwdecPolicy> get hwdecPolicyNotifier => _hwdecPolicy;

  bool get autoNextEnabled => _playbackPreferences.value.autoPlayNextEpisode;

  /// Whether >1.0x playback stays unlocked while an enhancement slot is
  /// active. Persisted in `vela_settings.json`, defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  /// Single source of truth for the speed lock: any active slot != 0 counts
  /// as enhancement (first version, no per-tier distinction).
  bool get speedLocked => SpeedLockPolicy.isLocked(
        activeSlot: _activeSlot,
        allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
      );

  /// Loads UI preferences. Deliberately separate from [initialize] so the
  /// Plan B surface/VO startup order stays unchanged.
  Future<void> loadPlaybackUiSettings() async {
    final danmakuLoad = _danmakuPreferencesLoad ??= _loadDanmakuPreferences();
    await _settingsStore.load();
    if (_disposed) return;
    _playbackPreferences.value = _settingsStore.playbackPreferences;
    _allowSpeedWithEnhancement = _settingsStore.allowSpeedWithEnhancement;
    await _applyHwdecPolicyIfAvailable();
    if (_disposed) return;
    notifyListeners();
    await danmakuLoad;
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
      enhancementActive: _enhancementHwdecLocks > 0 || qualityEngine.activeSlot != 0,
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

  // Lock before a slot command or filter rebuild can start using CUDA.
  Future<T> _withEnhancementHwdec<T>(
    bool mayActivate,
    Future<T> Function() action, {
    bool publishGlobally = true,
  }) async {
    _qualityTransitions++;
    if (mayActivate) _enhancementHwdecLocks++;
    try {
      if (mayActivate) await _applyHwdecPolicy();
      return await action();
    } finally {
      if (mayActivate) _enhancementHwdecLocks--;
      await _applyHwdecPolicyIfAvailable(publishGlobally: publishGlobally);
      _qualityTransitions--;
    }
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
    unawaited(playerBackend.setRate(1.0));
    if (announce) _announceSpeedLock(publishGlobally: publishGlobally);
  }

  /// Once-per-session conservative drop warning when the user allowed speed
  /// with enhancement and telemetry crosses the threshold at >1x.
  void _maybeWarnSpeedDrops(PlaybackTelemetry t) {
    if (!SpeedLockPolicy.shouldWarnSpeedDrops(
      activeSlot: _activeSlot,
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

  QualitySlotSpec get activeSlotSpec {
    for (final s in _slots) {
      if (s.slotIndex == _activeSlot) return s;
    }
    return AnimeJaNaiQualityEngine.passthroughSlot;
  }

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
    if (startupArgs.isNotEmpty) {
      return _startupOpen ??= _openStartupPaths(startupArgs);
    }
    if (dismissEmptyStartup != null && _backendWarmup == null) {
      _dismissEmptyStartup = dismissEmptyStartup;
      return _startupSetup ??= _prepareStartup();
    }
    return ensureBackendWarmedUp();
  }

  /// Shares backend and initial filter setup between idle warm-up and opens.
  Future<void> ensureBackendWarmedUp() {
    if (_disposed || _updateShutdown != null) return Future<void>.value();
    return _backendWarmup ??= _warmUpBackend();
  }

  Future<void> _openStartupPaths(List<String> paths) async {
    try {
      await handleDroppedPaths(paths);
    } catch (error) {
      _reportInitializationError(error);
    }
  }

  Future<void> _prepareStartup() async {
    try {
      _subscribeForStartup();
      await historyStore.load();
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
            effectiveState.volume != prev.volume ||
            effectiveState.isMuted != prev.isMuted ||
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

    _subs.add(
      playerBackend.logStream.listen((entry) {
        if (_disposed) return;
        if (_enhancementService != null) {
          if (entry.message.contains('No Chains Activated') ||
              entry.message.toLowerCase().contains('no chains activated')) {
            unawaited(_handleEnhancementLog(entry));
          } else if (entry.prefix == 'vf' &&
              entry.message.startsWith(
                'Disabling filter aji because it has failed',
              )) {
            unawaited(_handleAjiFilterDisabled());
          }
        }
        if (entry.level.index >= runtimeConfig.mpvLogLevel.index) {
          _logs.add(entry);
          if (_logs.length > 300) {
            _logs.removeRange(0, _logs.length - 300);
          }
          notifyListeners();
        }
      }),
    );

    _subs.add(
      qualityEngine.activeSlotStream.listen((slot) {
        if (_disposed) return;
        final changed = _activeSlot != slot;
        _activeSlot = slot;
        if (_qualityTransitions == 0) {
          unawaited(_applyHwdecPolicyIfAvailable());
          if (changed) notifyListeners();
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
      _nativeWid = await host.acquireNativeHandle();
      if (_disposed) return;
      _windowState = host.currentWindowState;

      final enhancement = _enhancementService;
      QualityRuntimeConfig? qualityConfig;
      if (enhancement != null) {
        await enhancement.load();
        if (_disposed) return;
        // `queryGpuAdapters` only exists on the real Win32 host; keep any
        // adapter list injected before `initialize` (tests / headless).
        if (_gpuAdapters.isNotEmpty) {
          enhancement.updateGpuAdapters(_gpuAdapters);
        }
        // BYOR-bound runtime wins over the legacy `vela_runtime.json` root;
        // the old config stays untouched and keeps serving danmu_api.
        qualityConfig = await enhancement.prepareRuntimeConfig();
        if (_disposed) return;
      }
      qualityConfig ??= runtimeConfig.toQualityRuntimeConfig();
      if (qualityConfig != null) {
        _slots = await qualityEngine.loadProfile(qualityConfig);
        if (_disposed) return;
        final engine = qualityEngine;
        if (engine is AnimeJaNaiQualityEngine &&
            qualityConfig.ajiDllPath.isNotEmpty &&
            File(qualityConfig.ajiDllPath).existsSync()) {
          await engine.attachInitialFilter(initialSlot: 0);
          if (_disposed) return;
        }
      }
      if (enhancement != null) {
        await _withEnhancementHwdec(
          _mayActivateEnhancement(enhancement),
          enhancement.refreshPreflight,
        );
        if (_disposed) return;
        _publishEnhancementStatus(enhancement.status);
        _slots = qualityEngine.availableSlots;
        _activeSlot = qualityEngine.activeSlot;
      }
      final installer = _enhancementInstaller;
      if (installer != null) {
        await installer.initialize();
        if (_disposed) return;
        _syncEnhancementDownloadState();
        _syncManagedRuntimeState();
      }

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
      await _danmakuBindingCache.put(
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
    if (_disposed || _busy) return;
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

  /// Handles files dropped onto the window or passed via CLI arguments.
  Future<void> handleDroppedPaths(List<String> rawPaths) async {
    if (_disposed || rawPaths.isEmpty) return;
    String? firstVideo;
    final danmakuPaths = <String>[];
    final subtitlePaths = <String>[];
    final audioPaths = <String>[];

    for (final raw in rawPaths) {
      final cleaned = raw.trim();
      if (cleaned.isEmpty) continue;
      if (LocalFileMediaSourceProvider.isSupportedVideoPath(cleaned)) {
        firstVideo ??= cleaned;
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
    if (firstVideo != null) {
      final pending = openMediaItem(_localPlaybackItem(firstVideo));
      final openedGeneration = _mediaSessionGeneration;
      await pending;
      // A busy controller can decline the video open without changing media.
      if (openedGeneration == generation) return;
      generation = openedGeneration;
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
  Future<void> openRecentEntry(RecentWatchEntry entry) =>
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

  Future<void> removeRecentEntry(String locator) async {
    await historyStore.remove(locator);
    notifyListeners();
  }

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => _openMediaItem(item, preferredSlot: preferredSlot, showToast: showToast);

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && generation == _mediaSessionGeneration;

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
  }) async {
    if (_disposed || _busy || _updateShutdown != null || _windowClose != null) {
      return;
    }
    cancelHoldCompare();
    final generation = ++_mediaSessionGeneration;
    _openingMediaNotifier.value = MediaOpeningState(
      isOpening: true,
      displayTitle: item.displayTitle,
      phaseLabel: '正在打开',
    );
    _enhancementRangeRetry?.cancel();
    _enhancementRangeRetryAttempt = 0;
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
        playlist = _findLocalPlaylist(item, localProvider);
        if (localProvider != null) {
          unawaited(_discoverOpeningSubtitles(localProvider, item.locator, generation));
        }
        final pipeline = danmakuPipeline;
        if (pipeline is VelaDanmakuPipeline && pipeline.canQuerySidecar) {
          unawaited(pipeline.ensureSidecarAvailable());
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
        final enhancementService = _enhancementService;
        final enhancementControlled =
            enhancementService != null &&
            _mayActivateEnhancement(enhancementService);
        if (enhancementControlled && qualityEngine.activeSlot != 0) {
          final park = await _withEnhancementHwdec(
            false,
            () => qualityEngine.switchSlot(0),
          );
          if (!_isCurrentMediaSession(generation)) return;
          if (park.succeeded) _activeSlot = park.targetSlot;
        }

        final engine = qualityEngine;
        if (engine is AnimeJaNaiQualityEngine) engine.clearFilterFailure();
        _backendOpeningGeneration = generation;
        _backendOpeningUri = request.uri;
        _backendOpeningError = null;
        _backendStartPosition = request.startPosition;
        await _resetEngineDelays(generation);
        if (!_isCurrentMediaSession(generation)) return;
        await playerBackend.open(request);
        if (!_isCurrentMediaSession(generation)) return;
        final playbackError = _backendOpeningError;
        if (playbackError != null) throw StateError(playbackError);
        opened = true;
        _currentItemIsOpen = true;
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
          if (slot != null && slot != _activeSlot) {
            var blockedByRange = false;
            if (slot != 0) {
              final range = await _readSourceRange();
              if (!_isCurrentMediaSession(generation)) return;
              if (!range.unknown &&
                  EnhancementRangePolicy.evaluate(
                        width: range.width,
                        height: range.height,
                        fps: range.fps,
                      ) ==
                      EnhancementRangeStatus.outOfRange) {
                blockedByRange = true;
                final requestedPreset = _presetForSlotSpec(
                  _slots.firstWhere(
                    (s) => s.slotIndex == slot,
                    orElse: () => activeSlotSpec,
                  ),
                );
                await _bypassOutOfRangeEnhancement(
                  requestedPreset: requestedPreset,
                );
                if (!_isCurrentMediaSession(generation)) return;
              }
            }
            if (!blockedByRange) {
              final result = await _withEnhancementHwdec(
                slot != 0,
                () => qualityEngine.switchSlot(slot),
              );
              if (!_isCurrentMediaSession(generation)) return;
              if (result.succeeded) _activeSlot = result.targetSlot;
            }
          } else {
            var blockedByRange = false;
            if (_activeSlot != 0) {
              final range = await _readSourceRange();
              if (!_isCurrentMediaSession(generation)) return;
              if (!range.unknown &&
                  EnhancementRangePolicy.evaluate(
                        width: range.width,
                        height: range.height,
                        fps: range.fps,
                      ) ==
                      EnhancementRangeStatus.outOfRange) {
                blockedByRange = true;
                await _bypassOutOfRangeEnhancement();
                if (!_isCurrentMediaSession(generation)) return;
              }
            }
            if (!blockedByRange) {
              if (engine is AnimeJaNaiQualityEngine) {
                await engine.reassertAfterMediaOpen();
              }
              if (!_isCurrentMediaSession(generation)) return;
            }
          }
        }
        _enforceSpeedLock();
        await _applyEnhancementAfterOpen();
        if (_isCurrentMediaSession(generation)) _enforceSpeedLock();
      });

      if (!opened || !_isCurrentMediaSession(generation)) return;
      if (showToast) {
        pushToast('正在播放', subtitle: item.displayTitle, kind: VelaToastKind.info);
      }
      final resolvedIdentity = await identity;
      final paths = await playlist;
      if (!_isCurrentMediaSession(generation)) return;
      _currentIdentity = resolvedIdentity;
      _localPlaylistIndex = paths?.indexOf(item.locator.replaceAll('\\', '/')) ?? -1;
      _localPlaylist = _localPlaylistIndex < 0 ? const <String>[] : paths!;
      _alignDisplayInfoToResolvedIdentity(item, initialDisplayKey!);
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

  /// Opens one entry of the same-folder queue snapshot by index. Reuses the
  /// existing `openMediaItem` path instead of introducing a second queue.
  Future<void> playLocalQueueIndex(int index) async {
    if (_busy ||
        index < 0 ||
        index >= _localPlaylist.length ||
        index == _localPlaylistIndex) {
      return;
    }
    final provider = mediaProvider;
    if (provider is! LocalFileMediaSourceProvider) return;
    await openMediaItem(provider.createLocalPlaybackItem(_localPlaylist[index]));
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
    if (_busy || _localPlaylist.isEmpty) return;
    final target = _localPlaylistIndex + delta;
    if (target < 0 || target >= _localPlaylist.length) return;
    final provider = mediaProvider;
    if (provider is! LocalFileMediaSourceProvider) return;
    await openMediaItem(
      provider.createLocalPlaybackItem(_localPlaylist[target]),
      showToast: !silent,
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
        await _danmakuBindingCache.put(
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
          if (matchedMeta != null &&
              matchedMeta.bangumiId != null &&
              matchedMeta.bangumiId! > 0) {
            final seriesStore = _seriesBindingStore;
            if (seriesStore != null &&
                seriesKey.isNotEmpty &&
                seriesStore.getSeries(seriesKey)?.isManual != true) {
              final resolvedTitle = (matchedMeta.bangumiTitle ?? '').trim();
              unawaited(
                seriesStore.putSeries(
                  DanmakuSeriesBinding(
                    seriesKey: seriesKey,
                    bangumiId: matchedMeta.bangumiId!,
                    bangumiTitle: resolvedTitle.isNotEmpty
                        ? resolvedTitle
                        : matchedMeta.label,
                    serverUrl: matchedMeta.serverUrl,
                    serverLabel: matchedMeta.serverLabel,
                    updatedAt: DateTime.now(),
                    isManual: false,
                  ),
                ),
              );
            }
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

  Future<void> _refreshRecommendation() async {
    final w = _telemetry.outputWidth > 0 ? _telemetry.outputWidth : 1920;
    final h = _telemetry.outputHeight > 0 ? _telemetry.outputHeight : 1080;
    _recommendation = await qualityEngine.recommendSlotForDevice(
      sourceWidth: w,
      sourceHeight: h,
      sourceFps: 23.976,
    );
    if (!_disposed) notifyListeners();
  }

  /// Returns to the opaque empty home state and hides Plan B `VideoHostWindow`.
  Future<void> closeCurrentMedia() {
    if (_disposed) return Future<void>.value();
    cancelHoldCompare();
    final generation = ++_mediaSessionGeneration;
    _resetChapterState();
    _subDelaySeconds.value = 0;
    _audioDelaySeconds.value = 0;
    _finishOpening();
    _danmakuAutoLoad.cancelActive();
    return _serializeMediaTransition(() => _closeCurrentMedia(generation));
  }

  Future<void> _closeCurrentMedia(int generation) async {
    if (!_isCurrentMediaSession(generation)) return;
    _enhancementRangeRetry?.cancel();
    _enhancementRangeRetryAttempt = 0;
    _completionLatched = false;
    _danmakuLoadStartedForCurrentItem = false;
    _danmakuAutoLoad.cancelActive();
    _localDanmakuHintShown = false;
    await _persistCurrentWatchProgress(force: true);
    if (!_isCurrentMediaSession(generation)) return;
    if (_initialized) await playerBackend.stop();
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
    if (_enhancementService != null) {
      // Awaited so a fast close→open sequence cannot let the closed-state
      // status overwrite the freshly opened media envelope.
      await _handleEnhancementMediaClosed();
    }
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
      _switchQualitySlot(slotIndex, publishGlobally: true);

  Future<void> _switchQualitySlot(
    int slotIndex, {
    required bool publishGlobally,
  }) async {
    if (_disposed || _busy) return;
    _busy = true;
    _statusMessage = '正在切换画质槽位 $slotIndex…';
    if (publishGlobally) notifyListeners();
    try {
      cancelHoldCompare();
      await _holdCompareTransition;
      if (_disposed) return;
      if (slotIndex != 0) {
        final range = await _readSourceRange();
        if (!range.unknown) {
          final rangeStatus = EnhancementRangePolicy.evaluate(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (rangeStatus == EnhancementRangeStatus.outOfRange) {
            final requestedPreset = _presetForSlotSpec(
              _slots.firstWhere(
                (s) => s.slotIndex == slotIndex,
                orElse: () => activeSlotSpec,
              ),
            );
            await _bypassOutOfRangeEnhancement(
              requestedPreset: requestedPreset,
              publishGlobally: publishGlobally,
            );
            _publishToast(
              EnhancementStatus.sourceOutOfRangeMessage,
              subtitle:
                  '${range.width}×${range.height} @ ${range.fps.toStringAsFixed(1)} fps（支持短边 540–1080 且 ≤31 fps）',
              kind: VelaToastKind.warning,
              publishGlobally: publishGlobally,
            );
            _enforceSpeedLock();
            final bypassBackend = playerBackend;
            if (bypassBackend is LibmpvPlanBPlayerBackend) {
              await bypassBackend.pollTelemetry();
            }
            return;
          }
        }
      }
      final result = await _withEnhancementHwdec(
        slotIndex != 0,
        () => qualityEngine.switchSlot(slotIndex),
        publishGlobally: publishGlobally,
      );
      if (_disposed) return;
      _lastSwitchMs = result.elapsedMs;
      if (result.succeeded) {
        _activeSlot = result.targetSlot;
        final spec = activeSlotSpec;
        final primaryLabel = qualitySlotPrimaryLabel(spec);
        _publishToast(
          '已切换画质：$primaryLabel',
          subtitle:
              '${result.elapsedMs} ms${result.rebuiltFilterChain ? " · 已自愈重建" : ""}',
          kind: VelaToastKind.success,
          publishGlobally: publishGlobally,
        );
        if (_activeSlot != 0) {
          final preset = _presetForSlotSpec(spec);
          _enhancementStatus.value = _buildUpdatedEnhancementStatus(
            activation: EnhancementActivation.active,
            requestedPreset: preset,
            effectivePreset: preset,
            resolvedSlot: _activeSlot,
          );
        } else {
          _enhancementStatus.value = _buildUpdatedEnhancementStatus(
            activation: EnhancementActivation.ready,
            requestedPreset: EnhancementPreset.s0Passthrough,
            effectivePreset: EnhancementPreset.s0Passthrough,
            resolvedSlot: 0,
          );
        }
        // Explicit user switch: converge to 1.0x if the new slot locks speed
        // and announce once (the lock toast supersedes the switch toast).
        _enforceSpeedLock(announce: true, publishGlobally: publishGlobally);
        await _persistCurrentWatchProgress(force: true);
      } else {
        _publishToast(
          '画质槽位切换失败',
          subtitle: result.errorMessage ?? '未知错误',
          kind: VelaToastKind.error,
          publishGlobally: publishGlobally,
        );
      }
      final backend = playerBackend;
      if (backend is LibmpvPlanBPlayerBackend) {
        await backend.pollTelemetry();
      }
    } finally {
      _busy = false;
      if (!_disposed && publishGlobally) notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // M5a enhancement runtime (BYOR / NVIDIA native-first)
  // ---------------------------------------------------------------------------

  /// Toggles enhancement. Disabling always converges the engine to S0.
  Future<void> setEnhancementEnabled(bool enabled) async {
    final service = _enhancementService;
    if (_disposed || _busy || service == null) return;
    _busy = true;
    notifyListeners();
    try {
      if (enabled &&
          _mediaVisible &&
          service.rangeStatus == EnhancementRangeStatus.unknown) {
        final range = await _readSourceRange();
        if (_disposed) return;
        if (!range.unknown) {
          await service.handleMediaOpened(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (_disposed) return;
        }
      }
      final status = await _withEnhancementHwdec(
        enabled &&
            service.preferences.preset.requiresRuntime &&
            service.rangeStatus != EnhancementRangeStatus.outOfRange,
        () => service.setEnabled(enabled),
      );
      if (_disposed) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
      _statusMessage = enabled ? status.headline : '增强已关闭 · 原画直通';
      _enforceSpeedLock(announce: status.isActive);
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Selects S0–S3 and hot-switches through the quality engine.
  Future<void> setEnhancementPreset(EnhancementPreset preset) async {
    final service = _enhancementService;
    if (_disposed || _busy || service == null) return;
    _busy = true;
    notifyListeners();
    try {
      if (service.preferences.enabled &&
          preset.requiresRuntime &&
          _mediaVisible &&
          service.rangeStatus == EnhancementRangeStatus.unknown) {
        final range = await _readSourceRange();
        if (_disposed) return;
        if (!range.unknown) {
          await service.handleMediaOpened(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (_disposed) return;
        }
      }
      final status = await _withEnhancementHwdec(
        service.preferences.enabled &&
            preset.requiresRuntime &&
            service.rangeStatus != EnhancementRangeStatus.outOfRange,
        () => service.setPreset(preset),
      );
      if (_disposed) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
      if (status.isActive) {
        pushToast(
          '${preset.displayName} 已启用',
          subtitle: status.detail,
          kind: VelaToastKind.success,
        );
      } else if (status.isBypassed || status.needsSetup) {
        pushToast(
          status.headline,
          subtitle: status.detail,
          kind: VelaToastKind.warning,
          duration: const Duration(seconds: 6),
        );
      }
      _enforceSpeedLock(announce: status.isActive);
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Opens the BYOR directory picker, binds the runtime and re-runs preflight.
  Future<void> importEnhancementRuntime() async {
    final service = _enhancementService;
    if (_disposed || _busy || service == null) return;
    _busy = true;
    notifyListeners();
    try {
      final status = await _withEnhancementHwdec(
        _mayActivateEnhancement(service),
        service.pickAndImportRuntime,
      );
      if (_disposed || status == null) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
      await _enhancementInstaller?.refreshState();
      if (_disposed) return;
      if (status.preflight.blockingItems.isEmpty) {
        pushToast(
          '增强运行时已导入',
          subtitle: status.runtimeRootDisplay,
          kind: VelaToastKind.success,
        );
      } else {
        pushToast(
          '增强运行时已绑定，但仍有缺件',
          subtitle: status.detail,
          kind: VelaToastKind.warning,
          duration: const Duration(seconds: 6),
        );
      }
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Removes the BYOR binding and restores S0 passthrough.
  Future<void> removeEnhancementRuntime() async {
    final service = _enhancementService;
    if (_disposed || _busy || service == null) return;
    _busy = true;
    notifyListeners();
    try {
      final status = await service.removeRuntime();
      if (_disposed) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
      await _enhancementInstaller?.refreshState();
      if (_disposed) return;
      pushToast(
        '已移除增强运行时绑定',
        subtitle: '已恢复 S0 原画直通',
        kind: VelaToastKind.info,
      );
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// 「一键重新检测」: re-inspects the BYOR runtime and returns the structured
  /// preflight report. Deliberately never calls [notifyListeners] — the status
  /// ValueNotifier alone updates the capsule / i-T page.
  Future<EnhancementPreflightResult> refreshEnhancementPreflight() async {
    final service = _enhancementService;
    if (service == null) return EnhancementStatus.initial.preflight;
    final result = await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      service.refreshPreflight,
    );
    if (_disposed) return result;
    _publishEnhancementStatus(service.status);
    _syncQualityStateFromEngine();
    return result;
  }

  // ---------------------------------------------------------------------------
  // M5b managed runtime download, versioned store & source switching
  // ---------------------------------------------------------------------------

  Future<void> startManagedRuntimeInstall({required bool includeRife}) async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.startInstall(includeRife: includeRife);
    await _syncAfterManagedMutation(installer);
  }

  Future<void> installManagedRifeAddon() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.installRifeAddon();
    await _syncAfterManagedMutation(installer);
  }

  Future<void> pauseManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.pause();
  }

  Future<void> resumeManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.resume();
    await _syncAfterManagedMutation(installer);
  }

  Future<void> cancelManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.cancel();
  }

  Future<void> switchEnhancementRuntimeSource(
    EnhancementRuntimeSource source,
  ) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    final status = await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      () => service.switchRuntimeSource(source),
    );
    if (_disposed) return;
    _publishEnhancementStatus(status);
    _syncQualityStateFromEngine();
    _enforceSpeedLock(announce: status.isActive);
    await _enhancementInstaller?.refreshState();
  }

  Future<void> uninstallManagedRuntime() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    if (installer.onBeforeUninstall == null) {
      await _enhancementService?.prepareForManagedUninstall();
    }
    await installer.uninstall();
    if (_disposed) return;
    final service = _enhancementService;
    if (service != null) {
      _publishEnhancementStatus(service.status);
      _syncQualityStateFromEngine();
    }
  }

  Future<void> clearEnhancementDownloadCache() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.clearCache();
  }

  Future<void> setEnhancementProxyOverride(String rawProxy) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    final status = await service.setProxyOverride(rawProxy);
    if (_disposed) return;
    _publishEnhancementStatus(status);
    await _enhancementInstaller?.refreshState();
  }

  /// Binds a configurable enhancement card ([slot]) to [optionId] (`null`
  /// restores the runtime default) without rebuilding the playback stage.
  Future<void> setSlotBinding(
    EnhancementConfigurableSlot slot,
    String? optionId,
  ) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      () => service.setSlotBinding(slot, optionId),
    );
    if (_disposed) return;
    _syncQualityStateFromEngine();
    final status = service.status;
    _publishEnhancementStatus(status);
    _enforceSpeedLock(announce: status.isActive);
  }

  Future<void> _syncAfterManagedMutation(
    EnhancementInstallerService installer,
  ) async {
    if (_disposed) return;
    final service = _enhancementService;
    if (service == null) return;
    if (installer.downloadState.value.phase ==
            EnhancementDownloadPhase.completed &&
        installer.onInstallActivated == null) {
      await _withEnhancementHwdec(
        _mayActivateEnhancement(service),
        service.refreshAfterManagedInstall,
      );
    }
    if (_disposed) return;
    _publishEnhancementStatus(service.status);
    _syncQualityStateFromEngine();
    await installer.refreshState();
  }

  void _syncEnhancementDownloadState() {
    if (_disposed) return;
    final installer = _enhancementInstaller;
    if (installer != null) {
      _enhancementDownloadState.value = installer.downloadState.value;
    }
  }

  void _syncManagedRuntimeState() {
    if (_disposed) return;
    final installer = _enhancementInstaller;
    if (installer != null) {
      _managedRuntimeState.value = installer.runtimeState.value;
    }
  }

  void _publishEnhancementStatus(EnhancementStatus status) {
    if (_disposed) return;
    _enhancementStatus.value = status;
  }

  void _syncQualityStateFromEngine() {
    _slots = qualityEngine.availableSlots;
    _activeSlot = qualityEngine.activeSlot;
  }

  bool _mayActivateEnhancement(VelaEnhancementService service) =>
      service.preferences.enabled && service.preferences.preset.requiresRuntime;

  /// Maps a slot's semantic tier (falling back to capability flags for custom
  /// slots) to the equivalent [EnhancementPreset].
  EnhancementPreset _presetForSlotSpec(QualitySlotSpec spec) {
    if (spec.slotIndex == 0 || (!spec.usesUpscale && !spec.usesRife)) {
      return EnhancementPreset.s0Passthrough;
    }
    return switch (spec.tier) {
      QualityTier.flagship => EnhancementPreset.s1UpscaleRife,
      QualityTier.upscaleOnly => EnhancementPreset.s2AjiBalanced,
      QualityTier.interpolationOnly => EnhancementPreset.s3RifeOnly,
      _ when spec.usesUpscale && spec.usesRife =>
        EnhancementPreset.s1UpscaleRife,
      _ when spec.usesRife => EnhancementPreset.s3RifeOnly,
      _ => EnhancementPreset.s2AjiBalanced,
    };
  }

  /// Builds an updated [EnhancementStatus] preserving the runtime/preflight
  /// facts of the current status while overriding the activation outcome.
  EnhancementStatus _buildUpdatedEnhancementStatus({
    required EnhancementActivation activation,
    required EnhancementPreset requestedPreset,
    required EnhancementPreset effectivePreset,
    required int resolvedSlot,
    EnhancementBypassReason? bypassReason,
  }) {
    final current = _enhancementStatus.value;
    return EnhancementStatus(
      enabled: activation != EnhancementActivation.disabled,
      requestedPreset: requestedPreset,
      effectivePreset: effectivePreset,
      activation: activation,
      gpuTier: current.gpuTier,
      runtimeSource: current.runtimeSource,
      gpuLabel: current.gpuLabel,
      runtimeRootDisplay: current.runtimeRootDisplay,
      preflight: current.preflight,
      resolvedSlot: resolvedSlot,
      bypassReason: bypassReason,
    );
  }

  /// Converges the engine to S0 and publishes a bypassed status when an active
  /// enhancement slot cannot be supported by an out-of-range source.
  Future<void> _bypassOutOfRangeEnhancement({
    EnhancementPreset? requestedPreset,
    bool publishGlobally = true,
  }) async {
    final service = _enhancementService;
    if (service != null && _mayActivateEnhancement(service)) {
      final status = await _withEnhancementHwdec(
        false,
        service.bypassOutOfRange,
        publishGlobally: publishGlobally,
      );
      if (_disposed) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
      return;
    }
    final preset = requestedPreset ?? _presetForSlotSpec(activeSlotSpec);
    await _withEnhancementHwdec(
      false,
      () => qualityEngine.switchSlot(0),
      publishGlobally: publishGlobally,
    );
    if (_disposed) return;
    _activeSlot = 0;
    _enhancementStatus.value = _buildUpdatedEnhancementStatus(
      activation: EnhancementActivation.bypassed,
      requestedPreset: preset,
      effectivePreset: EnhancementPreset.s0Passthrough,
      resolvedSlot: 0,
      bypassReason: EnhancementBypassReason.sourceOutOfRange,
    );
  }

  /// Applies the source envelope right after `open` and hot-mounts the
  /// requested preset when the source fits. Silent: no toasts on any open
  /// path, and status flips only touch the enhancement ValueNotifier.
  Future<void> _applyEnhancementAfterOpen() async {
    final service = _enhancementService;
    if (service == null || _disposed) return;
    final generation = _mediaSessionGeneration;
    final item = _currentItem;
    if (item == null) return;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    final evaluatedRange = EnhancementRangePolicy.evaluate(
      width: range.width,
      height: range.height,
      fps: range.fps,
    );
    final mayActivate =
        _mayActivateEnhancement(service) &&
        evaluatedRange != EnhancementRangeStatus.outOfRange;
    final status = await _withEnhancementHwdec(
      mayActivate,
      () => service.handleMediaOpened(
        width: range.width,
        height: range.height,
        fps: range.fps,
      ),
    );
    if (_isStaleEnhancementProbe(generation, item)) return;
    _publishEnhancementStatus(status);
    _syncQualityStateFromEngine();
    if (evaluatedRange == EnhancementRangeStatus.outOfRange &&
        (_activeSlot != 0 || !status.isBypassed)) {
      await _bypassOutOfRangeEnhancement();
    }
    _enforceSpeedLock();
    if (range.unknown) {
      _scheduleEnhancementRangeRetry();
    }
  }

  bool _isStaleEnhancementProbe(int generation, MediaItem item) {
    return _disposed ||
        generation != _mediaSessionGeneration ||
        !identical(_currentItem, item);
  }

  static const List<int> _rangeRetryDelaysMs = <int>[600, 800, 1000, 1500];

  void _scheduleEnhancementRangeRetry() {
    _enhancementRangeRetry?.cancel();
    if (_enhancementRangeRetryAttempt >= _rangeRetryDelaysMs.length) return;
    final delayMs = _rangeRetryDelaysMs[_enhancementRangeRetryAttempt++];
    _enhancementRangeRetry = Timer(Duration(milliseconds: delayMs), () {
      _enhancementRangeRetry = null;
      if (!_disposed && _currentItem != null) {
        unawaited(_retryEnhancementRange());
      }
    });
  }

  Future<void> _retryEnhancementRange() async {
    final service = _enhancementService;
    if (service == null || _disposed) return;
    final item = _currentItem;
    if (item == null) return;
    final generation = _mediaSessionGeneration;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    if (range.unknown) {
      _scheduleEnhancementRangeRetry();
      return;
    }
    final evaluatedRange = EnhancementRangePolicy.evaluate(
      width: range.width,
      height: range.height,
      fps: range.fps,
    );
    final mayActivate =
        _mayActivateEnhancement(service) &&
        evaluatedRange != EnhancementRangeStatus.outOfRange;
    final status = await _withEnhancementHwdec(
      mayActivate,
      () => service.handleMediaOpened(
        width: range.width,
        height: range.height,
        fps: range.fps,
      ),
    );
    if (_isStaleEnhancementProbe(generation, item)) return;
    final previousSlot = _activeSlot;
    _publishEnhancementStatus(status);
    _syncQualityStateFromEngine();
    if (evaluatedRange == EnhancementRangeStatus.outOfRange &&
        (_activeSlot != 0 || !status.isBypassed)) {
      await _bypassOutOfRangeEnhancement();
    }
    _enforceSpeedLock();
    if (_activeSlot != previousSlot) {
      notifyListeners();
    }
  }

  Future<void> _handleAjiFilterDisabled() async {
    final service = _enhancementService;
    if (_disposed || !_mediaVisible || service == null) return;
    final item = _currentItem;
    if (item == null) return;
    final generation = _mediaSessionGeneration;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    if (!range.unknown &&
        EnhancementRangePolicy.evaluate(
              width: range.width,
              height: range.height,
              fps: range.fps,
            ) ==
            EnhancementRangeStatus.outOfRange) {
      await _bypassOutOfRangeEnhancement();
      if (_isStaleEnhancementProbe(generation, item)) return;
      _enforceSpeedLock();
      notifyListeners();
    }
  }

  Future<void> _handleEnhancementLog(BackendLogEntry entry) async {
    final service = _enhancementService;
    if (_disposed) return;
    if (service != null) {
      final status = await service.handleBackendLog(entry);
      if (_disposed) return;
      _publishEnhancementStatus(status);
      _syncQualityStateFromEngine();
    }
    if (_activeSlot != 0 && !_enhancementStatus.value.isBypassed) {
      await _bypassOutOfRangeEnhancement();
      pushToast(
        EnhancementStatus.sourceOutOfRangeMessage,
        subtitle: '检测到超分滤镜未激活链，已安全回落原画',
        kind: VelaToastKind.warning,
      );
    }
    _enforceSpeedLock();
    notifyListeners();
  }

  Future<void> _handleEnhancementMediaClosed() async {
    final service = _enhancementService;
    if (service == null || _disposed) return;
    final status = await service.handleMediaClosed();
    if (_disposed) return;
    _publishEnhancementStatus(status);
  }

  /// Reads the source envelope from mpv: `width` / `height` / `container-fps`
  /// first, then `video-params/*` / `video-params` JSON / `fps` as fallbacks.
  /// Returns `unknown: true` when the metadata is not available yet.
  Future<({int width, int height, double fps, bool unknown})>
  _readSourceRange() async {
    int parseInt(String? raw) => int.tryParse((raw ?? '').trim()) ?? 0;
    double parseDouble(String? raw) =>
        double.tryParse((raw ?? '').trim()) ?? 0;

    var width = parseInt(await playerBackend.getEngineProperty('width'));
    var height = parseInt(await playerBackend.getEngineProperty('height'));
    var fps = parseDouble(
      await playerBackend.getEngineProperty('container-fps'),
    );

    if (width <= 0) {
      width = parseInt(await playerBackend.getEngineProperty('video-params/w'));
    }
    if (height <= 0) {
      height = parseInt(await playerBackend.getEngineProperty('video-params/h'));
    }

    if (width <= 0 || height <= 0 || fps <= 0) {
      final raw = await playerBackend.getEngineProperty('video-params');
      if (raw != null && raw.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            if (width <= 0) width = _jsonNumber(decoded['w']).toInt();
            if (height <= 0) height = _jsonNumber(decoded['h']).toInt();
            if (fps <= 0) {
              fps = _jsonNumber(decoded['container-fps']);
              if (fps <= 0) fps = _jsonNumber(decoded['fps']);
            }
          }
        } catch (_) {
          // Malformed video-params: treat as unknown below.
        }
      }
    }

    if (fps <= 0) {
      fps = parseDouble(await playerBackend.getEngineProperty('fps'));
    }
    if (fps <= 0 && qualityEngine.activeSlot == 0) {
      fps = parseDouble(
        await playerBackend.getEngineProperty('estimated-vf-fps'),
      );
    }

    return (
      width: width,
      height: height,
      fps: fps,
      unknown: width <= 0 || height <= 0 || fps <= 0,
    );
  }

  static double _jsonNumber(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim()) ?? 0;
    return 0;
  }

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
      activeSlotIndex: _activeSlot,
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
        final result = await _withEnhancementHwdec(
          target != 0,
          () => qualityEngine.switchSlot(target),
          publishGlobally: false,
        );
        if (_disposed) return;
        if (result.succeeded) {
          _activeSlot = result.targetSlot;
          _holdCompareApplied = target == 0;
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
    _audioDelaySeconds.value = 0;
    for (final property in const ['sub-delay', 'audio-delay']) {
      if (!_isCurrentMediaSession(generation)) return;
      try {
        await playerBackend.setEngineProperty(property, '0');
      } catch (_) {
        // Delay overrides are optional on alternate backends.
      }
    }
  }

  Future<void> adjustSubDelay(double deltaSeconds) => _adjustDelay(
    deltaSeconds,
    seconds: _subDelaySeconds,
    limit: 30,
    property: 'sub-delay',
    label: '字幕延迟',
  );

  Future<void> adjustAudioDelay(double deltaSeconds) => _adjustDelay(
    deltaSeconds,
    seconds: _audioDelaySeconds,
    limit: 10,
    property: 'audio-delay',
    label: '音轨延迟',
  );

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
    final slots = qualityEngine.availableSlots.map((slot) => slot.slotIndex).toList()
      ..sort();
    if (slots.isEmpty) return;
    final active = _holdCompare.value.savedSlotIndex ?? _activeSlot;
    final next = slots.firstWhere((slot) => slot > active, orElse: () => slots.first);
    if (next != active) {
      await _switchQualitySlot(next, publishGlobally: false);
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
      await selectTrack(type, id);
    });
  }

  Future<void> togglePlayPause() => playerBackend.togglePlayPause();

  Future<void> seekTo(Duration pos, {bool exact = false}) async {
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
    final clamped = SpeedLockPolicy.clampRate(
      rate,
      activeSlot: _activeSlot,
      allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
    );
    if (clamped != rate) {
      _announceSpeedLock(publishGlobally: publishGlobally);
    }
    await playerBackend.setRate(clamped);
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

  Future<void> setVolume(double volume) => playerBackend.setVolume(volume);

  Future<void> toggleMute() =>
      playerBackend.setMuted(!_playbackState.isMuted);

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

  Future<void> selectTrack(TrackType type, String id) async {
    final item = _currentItem;
    final generation = _mediaSessionGeneration;
    if (item != null &&
        (!_currentItemIsOpen || _backendOpeningGeneration != generation)) {
      return;
    }
    final remember = item != null && type != TrackType.video;
    final track = _playbackState.tracks
        .where((track) => track.type == type && track.id == id)
        .firstOrNull;
    if (remember) _manuallySelectedTracks.add(type);
    await playerBackend.selectTrack(type, id);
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
    _windowBoundsDebounce?.cancel();
    cancelHoldCompare();
    ++_mediaSessionGeneration;
    await _holdCompareTransition;
    _danmakuAutoLoad.cancelActive();
    _finishOpening();
    await _saveWindowBounds();
    try {
      await _enhancementInstaller?.cancel();
    } catch (_) {
      // Never block window close if installer cancellation throws.
    }
    await _persistCurrentWatchProgress(force: true);
    await playerBackend.surfaceHost.closeWindow();
  }

  Future<List<String>> _updateProtectedPaths() async {
    final enhancement = _enhancementService;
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

  Future<void> _releasePlaybackForUpdate() async {
    cancelHoldCompare();
    _resetChapterState();
    await _backendWarmup;
    await _mediaTransition;
    await _enhancementInstaller?.cancel();
    await _persistCurrentWatchProgress(force: true);
    await playerBackend.stop();
    await danmakuPipeline.dispose();
    await qualityEngine.dispose();
    await playerBackend.dispose();
  }

  void toggleDanmakuVisible() {
    _danmakuVisible = !_danmakuVisible;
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
    await historyStore.upsert(
      RecentWatchEntry(
        locator: item.locator,
        displayTitle: item.displayTitle,
        episodeKey: _currentIdentity?.episodeKey ?? previous?.episodeKey ?? item.id,
        lastPosition: _playbackState.position,
        duration: _playbackState.duration,
        lastOpenedAt: now,
        lastSlot: _activeSlot,
        partialHash16Mb: _currentIdentity?.partialFileHash16Mb ??
            previous?.partialHash16Mb,
      ),
    );
  }

  String _redactEnhancementText(String raw) {
    final service = _enhancementService;
    if (service == null) return raw;
    return service.sanitizeForDiagnostics(raw);
  }

  String _enhancementDiagnosticsBlock() {
    final status = _enhancementStatus.value;
    final service = _enhancementService;
    final overlay = service == null
        ? 'n/a'
        : '${VelaDataDir.current().displayPath}/vela_enhancement.conf';
    final buf = StringBuffer()
      ..writeln('enhancementEnabled: ${status.enabled}')
      ..writeln(
        'enhancementPreset: ${status.requestedPreset.name} '
        '(${status.requestedPreset.shortLabel})',
      )
      ..writeln('enhancementActivation: ${status.activation.name}')
      ..writeln(
        'enhancementEffective: ${status.effectivePreset.shortLabel} · '
        'slot=${status.resolvedSlot ?? 'n/a'}',
      )
      ..writeln(
        'enhancementGpu: '
        '${status.gpuLabel.isEmpty ? 'n/a' : status.gpuLabel} · '
        'tier=${status.gpuTier.name}',
      )
      ..writeln(
        'enhancementRuntime: '
        '${status.runtimeRootDisplay.isEmpty ? '未绑定' : status.runtimeRootDisplay}',
      )
      ..writeln('enhancementSource: ${status.runtimeSource.name}')
      ..writeln('enhancementOverlay: $overlay')
      ..writeln(
        'enhancementPreflight: '
        '${_redactEnhancementText(status.preflight.summary)}',
      )
      ..writeln('enhancementDetail: ${_redactEnhancementText(status.detail)}');
    final installer = _enhancementInstaller;
    if (installer != null) {
      buf
        ..writeln(
          'enhancementProxyMode: ${installer.lastResolvedProxyMode.name}',
        )
        ..writeln(
          'managedRuntimeKind: ${_managedRuntimeState.value.kind.name}',
        );
    }
    return buf.toString();
  }

  String formatDiagnosticsReport(double uiFps) {
    final buf = StringBuffer()
      ..writeln('=== Vela Stage 1 M3 · Plan B Vulkan wid + Flutter ===')
      ..writeln('time: ${DateTime.now().toIso8601String()}')
      ..writeln('uptime: ${_uptime.elapsed.inSeconds}s')
      ..writeln('数据目录: $dataDirDisplay')
      ..writeln('wid: ${_nativeWid ?? 'null'}')
      ..writeln('uiTickerFps: ${uiFps.toStringAsFixed(1)}')
      ..writeln('activeSlot: $_activeSlot (${activeSlotSpec.name})')
      ..writeln('lastSwitchMs: ${_lastSwitchMs ?? 'n/a'}')
      ..write(_enhancementDiagnosticsBlock())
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
        'animejanai.conf: ${_redactEnhancementText(runtimeConfig.animejanaiConfPath)} '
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
      ..writeln('vf = ${_redactEnhancementText(_telemetry.vf)}')
      ..writeln('--- logs (${_logs.length}) ---');
    for (final entry in _logs) {
      buf.writeln(
        _redactEnhancementText(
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
    _selfUpdate?.dispose();
    _dismissEmptyStartup = null;
    _danmakuAutoLoad.dispose();
    _danmakuSettingsChanges.dispose();
    _playbackPreferences.dispose();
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
    _audioDelaySeconds.dispose();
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
    _enhancementRangeRetry?.cancel();
    _enhancementStatus.dispose();
    _enhancementInstaller?.downloadState.removeListener(
      _syncEnhancementDownloadState,
    );
    _enhancementInstaller?.runtimeState.removeListener(
      _syncManagedRuntimeState,
    );
    _enhancementInstaller?.dispose();
    _enhancementDownloadState.dispose();
    _managedRuntimeState.dispose();
    unawaited(danmakuPipeline.dispose());
    // A backend being initialized may still acquire its native resources.
    // Release them after that attempt has left the initialization path.
    void disposeBackend() {
      unawaited(qualityEngine.dispose());
      unawaited(playerBackend.dispose());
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
VelaPlayerController createDesktopVelaController(VelaRuntimeConfig config) {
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
    onInstallActivated: () async {
      await controller._withEnhancementHwdec(
        controller._mayActivateEnhancement(enhancement),
        enhancement.refreshAfterManagedInstall,
      );
    },
    onBeforeUninstall: () async {
      await enhancement.prepareForManagedUninstall();
    },
  );
  final history = LocalWatchHistoryStore();
  final media = LocalFileMediaSourceProvider(
    historyStore: history,
    defaultDirectory: config.defaultMediaDir,
  );
  final danmaku = VelaDanmakuPipeline(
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
    mediaProvider: media,
    identityResolver: media,
    historyStore: history,
    settingsStore: AppSettingsStore(),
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

class _ControllerConstantValueListenable<T> implements ValueListenable<T> {
  const _ControllerConstantValueListenable(this._value);

  final T _value;

  @override
  T get value => _value;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}
