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
import '../startup/local_startup_service.dart';
import '../startup/startup_timing.dart';
import '../ui/vela_toast.dart';
import '../update/vela_self_update_controller.dart';
import '../update/windows_update_handoff.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session_coordinator.dart';
import 'display_info_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';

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
    required QualityProfileEngine qualityEngine,
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this.identityResolver,
    required LocalWatchHistoryStore historyStore,
    AppSettingsStore? settingsStore,
    SingleInstanceStartupService? startupService,
    StartupBatchScheduler? scheduleStartupBatch,
    bool? enableLocalFontProbe,
    this._droppedFilesStream,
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
    Future<void> Function()? onRequestSystemSleep,
    Directory? screenshotDirectory,
    Directory? screenshotFallbackDirectory,
  }) : enableLocalFontProbe = enableLocalFontProbe ??
           !(kDebugMode && Platform.environment.containsKey('FLUTTER_TEST')),
       _settingsStore = settingsStore ?? AppSettingsStore(persistToDisk: false) {
    displayInfoCoordinator = DisplayInfoCoordinator(
      historyStore: historyStore,
      searchClient: bangumiSearchClient,
      titleMatcher: titleMatcher,
      readMedia: () => (item: _currentItem, identity: _currentIdentity),
      onBackfill: _onDisplayBackfill,
    );
    playbackQueueCoordinator = PlaybackQueueCoordinator(
      historyStore: historyStore,
      mediaProvider: mediaProvider,
      readSession: () => (
        generation: _mediaSessionGeneration,
        item: _currentItem,
        identity: _currentIdentity,
        playback: _playbackState,
        visible: _mediaVisible,
        open: _currentItemIsOpen,
      ),
      hasCurrentMedia: _hasCurrentMedia,
      openMedia: _openMediaItem,
      isOpeningBlocked: () => _disposed || enhancementCoordinator.busy,
      attachDroppedFiles: _attachDroppedFiles,
      writeIdentity: (identity) => _currentIdentity = identity,
      onConfirmedIdentity: (identity) => danmakuSessionCoordinator.onConfirmedIdentity(identity),
      autoResume: () => _playbackPreferences.value.autoResumeLastPosition,
      seekToInheritedPosition: (position) => playerBackend.seek(position, exact: true),
      restoreInheritedSlot: _restoreInheritedSlot,
      readPersistableSlot: () => activeSlotSpec.customSlotId == null ? activeSlot : 0,
      skipNonMainFeatureOnAutoNext: () =>
          _playbackPreferences.value.skipNonMainFeatureOnAutoNext,
      onChanged: notifyListeners,
    );
    // Created before the system watch aids so the audio-device-disconnect
    // policy can route its safe fallback through the same coordinator.
    _audioCoordinator = audioCoordinator ?? AudioCoordinator(
      playerBackend: playerBackend,
      persistToDisk: _settingsStore.persistToDisk,
      onToast: (message) => pushToast(message),
    );
    systemWatchAidsCoordinator = SystemWatchAidsCoordinator(
      playerBackend: playerBackend,
      settingsStore: _settingsStore,
      publishToast: pushToast,
      wakeLock: wakeLock,
      requestSystemSleep: onRequestSystemSleep,
      screenshotDirectory: screenshotDirectory,
      screenshotFallbackDirectory: screenshotFallbackDirectory,
      audioCoordinator: _audioCoordinator,
      pausePlayback: () async {
        if (_playbackState.isPlaying) await playerBackend.pause();
      },
      readPlaybackPreferences: () => _playbackPreferences.value,
      readIsPlaying: () => _playbackState.isPlaying,
      publishActionToast: (title, {subtitle, kind = VelaToastKind.info,
          required actionLabel, required onAction}) =>
          pushToast(
            title,
            subtitle: subtitle,
            kind: kind,
            actionLabel: actionLabel,
            onAction: onAction,
          ),
    );
    danmakuSessionCoordinator = DanmakuSessionCoordinator(
      runtimeConfig: runtimeConfig,
      playerBackend: playerBackend,
      danmakuPipeline: danmakuPipeline,
      mediaProvider: mediaProvider,
      readSession: () => (
        generation: _mediaSessionGeneration,
        item: _currentItem,
        identity: _currentIdentity,
        playback: _playbackState,
        visible: _mediaVisible,
      ),
      readDisplayInfo: displayInfoCoordinator.infoForItem,
      readInterpolatedPosition: () => interpolatedPosition,
      seekTo: seekTo,
      onConfirmedBangumi: playbackQueueCoordinator.confirmBangumiIdentity,
      publishToast: pushToast,
      onChanged: notifyListeners,
      persistToDisk: _settingsStore.persistToDisk,
      bindingCache: danmakuBindingCache,
      autoLoad: danmakuAutoLoad,
      blockRuleStore: danmakuBlockRuleStore,
    );
    _startupService = startupService ?? LocalStartupService(
      (paths) => playbackQueueCoordinator.enqueueLocalPaths(paths, expandFolders: true),
      scheduleBatch: scheduleStartupBatch,
    );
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
      restoreHwdecPolicy: _applyHwdecPolicyIfAvailable,
      prepareManualSwitch: _cancelHoldCompareForSelection,
      persistWatchProgress: () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      enforceSpeedLock: _enforceSpeedLock,
      setStatusMessage: (message) => _statusMessage = message,
      publishToast: pushToast,
    );
  }

  late final PlaybackQueueCoordinator playbackQueueCoordinator;
  late final DisplayInfoCoordinator displayInfoCoordinator;
  late final SystemWatchAidsCoordinator systemWatchAidsCoordinator;
  late final DanmakuSessionCoordinator danmakuSessionCoordinator;

  final VelaRuntimeConfig runtimeConfig;
  final PlayerBackend playerBackend;
  QualityProfileEngine get qualityEngine => enhancementCoordinator.qualityEngine;
  final DanmakuPipeline danmakuPipeline;
  DanmakuBlockRuleStore get danmakuBlockRuleStore => danmakuSessionCoordinator.danmakuBlockRuleStore;
  ValueListenable<List<DanmakuBurstPeak>> get burstPeaksNotifier => danmakuSessionCoordinator.burstPeaksNotifier;
  Future<void> jumpToNextDanmakuBurst() => danmakuSessionCoordinator.jumpToNextDanmakuBurst();

  final MediaSourceProvider mediaProvider;
  // Fake-clock widget tests use synthetic paths and cannot await filesystem
  // events. File integration tests opt in explicitly.
  final bool enableLocalFontProbe;
  final MediaIdentityResolver identityResolver;
  LocalWatchHistoryStore get historyStore => playbackQueueCoordinator.historyStore;
  HomeShelfCoordinator<RecentWatchEntry> get homeShelf => playbackQueueCoordinator.homeShelf;

  late final SingleInstanceStartupService _startupService;
  final AppSettingsStore _settingsStore;
  late final AudioCoordinator _audioCoordinator;
  AudioCoordinator get audioCoordinator => _audioCoordinator;
  final Future<void> Function()? _onRequestAppExit;
  VelaSelfUpdateController? _selfUpdate;
  Future<void>? _updateShutdown;

  /// The home shelf can finish releasing its active decoder before shutdown.
  AsyncCallback? drainHomeCoverJobsBeforeShutdown;
  String Function()? readThumbnailDiagnostics;

  VelaSelfUpdateController get selfUpdate => _selfUpdate ??= VelaSelfUpdateController(
    settings: _settingsStore,
    windows: WindowsUpdateHandoff(readProtectedPaths: _updateProtectedPaths),
    shutdownPlayback: _shutdownPlaybackForUpdate,
  );
  final Stream<List<String>>? _droppedFilesStream;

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
  Win32PlanBSurfaceHost? _startupSurfaceHost;
  Future<void>? _windowClose;
  final ValueNotifier<MediaOpeningState> _openingMediaNotifier =
      ValueNotifier<MediaOpeningState>(const MediaOpeningState());

  ValueListenable<MediaOpeningState> get openingMediaNotifier =>
      _openingMediaNotifier;

  final Stopwatch _uptime = Stopwatch()..start();
  final List<BackendLogEntry> _logs = <BackendLogEntry>[];
  final _logsRevision = ValueNotifier<int>(0);
  final _homeMetadataRevision = ValueNotifier<int>(0);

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

  bool _initialized = false;
  bool _startupPrepared = false;
  Future<void>? _initialHistoryLoadFuture;
  Future<void>? _startupSetup;
  Future<void>? _backendWarmup;
  Future<List<GpuAdapterInfo>>? _startupAdapters;
  Future<void>? _startupOpen;
  bool Function()? _dismissEmptyStartup;
  bool _mediaVisible = false;
  final _playbackPreferences = ValueNotifier(PlaybackPreferences.defaults);
  final _secondarySubtitleTrackId = ValueNotifier<String?>(null);
  final _chapters = ValueNotifier<List<MediaChapter>>(const []);
  final _activeChapter = ValueNotifier<MediaChapter?>(null);
  final _skipSuggestion = ValueNotifier<ChapterSkipSuggestion?>(null);
  final _dismissedChapterIndices = <int>{};
  final _autoSkippedChapterIndices = <int>{};
  Timer? _chapterRetry;
  Timer? _stageReassert;
  String? _chapterJson;
  Duration? _chapterDuration;

  static const _holdComparePolicy = HoldCompareStateMachine();
  final _holdCompare = ValueNotifier(HoldCompareState.initial);
  Timer? _holdCompareTimer;
  AppLifecycleListener? _holdCompareLifecycle;
  Future<void>? _holdCompareTransition;
  bool _holdCompareApplied = false;

  final _subDelaySeconds = ValueNotifier(0.0);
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
  String? _initError;
  bool _disposed = false;

  Rect? _lastStageRect;
  double? _lastStageDpr;

  // Monotonic phase-locked clock for silky 120Hz+ danmaku interpolation.
  final Stopwatch _playbackStopwatch = Stopwatch()..start();
  final PlaybackClockPll _clockPll = PlaybackClockPll();

  bool get initialized => _initialized;
  bool get busy => enhancementCoordinator.busy || _openingMediaNotifier.value.isOpening;
  bool get mediaVisible => _mediaVisible;

  SidecarLifecycle? get sidecarLifecycle => danmakuSessionCoordinator.sidecarLifecycle;
  String get danmakuSidecarError => danmakuSessionCoordinator.danmakuSidecarError;
  bool get danmakuVisible => danmakuSessionCoordinator.danmakuVisible;
  bool get usesMpvDanmaku => danmakuSessionCoordinator.usesMpvDanmaku;
  bool get mpvDanmakuScriptReady => danmakuSessionCoordinator.mpvDanmakuScriptReady;
  int get mpvDanmakuCount => danmakuSessionCoordinator.mpvDanmakuCount;
  double get danmakuOpacity => danmakuSessionCoordinator.danmakuOpacity;
  double get danmakuDisplayArea => danmakuSessionCoordinator.danmakuDisplayArea;
  double get danmakuFontScale => danmakuSessionCoordinator.danmakuFontScale;
  double get danmakuScrollSpeed => danmakuSessionCoordinator.danmakuScrollSpeed;
  bool get danmakuScaleWithScreen => danmakuSessionCoordinator.danmakuScaleWithScreen;
  bool get danmakuAvoidSubtitles => danmakuSessionCoordinator.danmakuAvoidSubtitles;
  bool get danmakuBold => danmakuSessionCoordinator.danmakuBold;
  String get danmakuFontFamily => danmakuSessionCoordinator.danmakuFontFamily;
  DanmakuStrokeStyle get danmakuStrokeStyle => danmakuSessionCoordinator.danmakuStrokeStyle;
  Listenable get danmakuSettingsChanges => danmakuSessionCoordinator.danmakuSettingsChanges;
  Map<String, DanmakuAlignmentResult> get danmakuAlignmentResults => danmakuSessionCoordinator.danmakuAlignmentResults;

  bool get hasPreviousLocalEpisode => playbackQueueCoordinator.hasPreviousLocalEpisode;
  bool get hasNextLocalEpisode => playbackQueueCoordinator.hasNextLocalEpisode;
  String? get previousLocalEpisodeTitle => playbackQueueCoordinator.previousLocalEpisodeTitle;
  String? get nextLocalEpisodeTitle => playbackQueueCoordinator.nextLocalEpisodeTitle;


  DanmakuFilterConfig get danmakuFilterConfig => danmakuSessionCoordinator.danmakuFilterConfig;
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
  int get danmakuSearchPromptVersion => danmakuSessionCoordinator.danmakuSearchPromptVersion;
  String get suggestedSearchKeyword => danmakuSessionCoordinator.suggestedSearchKeyword;
  bool get lastSearchPromptAuto => danmakuSessionCoordinator.lastSearchPromptAuto;
  String? get initError => _initError;

  int? get nativeWid => _nativeWid;
  PlaybackState get playbackState => _playbackState;
  ValueListenable<PlaybackState> get playbackPositionListenable =>
      _playbackPositionNotifier;
  bool _diagnosticsVisible = false;
  bool get diagnosticsVisible => _diagnosticsVisible;

  void setDiagnosticsVisible(bool visible) {
    if (_disposed || visible == _diagnosticsVisible) return;
    _diagnosticsVisible = visible;
    notifyListeners();
  }

  void observeTelemetry(bool observed) {
    final backend = playerBackend;
    if (!_disposed && backend is PlaybackTelemetryControl) {
      backend.setTelemetryObserved(observed);
    }
  }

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
  List<DanmakuSourceInfo> get danmakuSources => danmakuSessionCoordinator.danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets => danmakuSessionCoordinator.densityBuckets;
  ValueListenable<int> get logsRevisionListenable => _logsRevision;
  List<BackendLogEntry> get recentLogs => List<BackendLogEntry>.unmodifiable(_logs);
  List<RecentWatchEntry> get recentWatch => historyStore.entries;

  ValueListenable<PlaybackQueue> get queueListenable => playbackQueueCoordinator.queueListenable;

  PlaybackQueue localQueueSnapshot() => playbackQueueCoordinator.localQueueSnapshot();

  RecentWatchEntry? recentEntryForLocator(String locator) =>
      playbackQueueCoordinator.recentEntryForLocator(locator);


  ValueListenable<Map<String, MediaDisplayInfo>> get displayInfoListenable =>
      displayInfoCoordinator.displayInfoListenable;

  bool get canInspectRecentBangumi => displayInfoCoordinator.canInspectRecentBangumi;

  Future<MediaDisplayInfo?> resolveRecentDisplayInfo(
    RecentWatchEntry entry, {
    Completer<void>? coverInspection,
  }) => displayInfoCoordinator.resolveRecentDisplayInfo(
    entry, coverInspection: coverInspection,
  );

  Future<BangumiSubjectLookup?> lookupRecentBangumiSubject(
    int id, {
    required Future<void> abortTrigger,
  }) => displayInfoCoordinator.lookupRecentBangumiSubject(id, abortTrigger: abortTrigger);

  ValueListenable<int> get homeMetadataRevisionListenable =>
      _homeMetadataRevision;

  int get homeMetadataRevision => _homeMetadataRevision.value;

  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {
    Future<void>? abortTrigger,
  }) => displayInfoCoordinator.searchBangumiAnime(
    keyword,
    abortTrigger: abortTrigger,
  );

  ManualBangumiSeriesBinding? manualBangumiBindingForRecent(
    RecentWatchEntry entry,
  ) => historyStore.findManualBangumiBindingForEntry(entry);

  /// Reveals [locator] in the native file manager (`explorer.exe /select,...`
  /// on Windows) or pushes a friendly error toast if the file no longer exists.
  Future<bool> openContainingFolder(
    String locator, {
    Future<bool> Function(String path)? revealInFolder,
  }) async {
    if (_disposed) return false;
    final trimmed = locator.trim();
    if (trimmed.isEmpty) {
      pushToast('文件不存在或已移动', kind: VelaToastKind.error);
      return false;
    }
    final file = File(trimmed);
    if (!await file.exists()) {
      if (!_disposed) {
        pushToast('文件不存在或已移动', kind: VelaToastKind.error);
      }
      return false;
    }
    final absPath = file.absolute.path;
    final nativePath = Platform.isWindows
        ? p.windows.normalize(absPath)
        : absPath;
    if (revealInFolder != null) {
      try {
        final ok = await revealInFolder(nativePath);
        if (!ok && !_disposed) {
          pushToast('无法打开文件所在目录', kind: VelaToastKind.error);
        }
        return ok;
      } catch (_) {
        if (!_disposed) {
          pushToast('无法打开文件所在目录', kind: VelaToastKind.error);
        }
        return false;
      }
    }
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', <String>['/select,$nativePath']);
        return true;
      }
      if (Platform.isMacOS) {
        await Process.start('open', <String>['-R', nativePath]);
        return true;
      }
      if (Platform.isLinux) {
        await Process.start('xdg-open', <String>[file.parent.absolute.path]);
        return true;
      }
      return false;
    } catch (_) {
      if (!_disposed) {
        pushToast('无法打开文件所在目录', kind: VelaToastKind.error);
      }
      return false;
    }
  }

  /// Persists a manual series-scoped Bangumi binding for [entry]'s series,
  /// updates all matching series watch-history records, invalidates stale
  /// automatic danmaku bindings, and triggers immediate home cover refresh.
  Future<bool> rebindRecentSeriesBangumi(
    RecentWatchEntry entry,
    BangumiSubjectCandidate candidate,
  ) async {
    if (_disposed || candidate.id <= 0) return false;
    final cn = candidate.nameCn.trim();
    final orig = candidate.name.trim();
    if (cn.isEmpty && orig.isEmpty) return false;
    final scopeKey = LocalWatchHistoryStore.primaryScopeKeyForEntry(entry);
    if (scopeKey.isEmpty) return false;

    final beforeEntries = historyStore.entriesInSameSeries(entry);
    final binding = ManualBangumiSeriesBinding(
      seriesScopeKey: scopeKey,
      bangumiSubjectId: candidate.id,
      bangumiChineseTitle: cn,
      bangumiOriginalTitle: orig,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl),
      updatedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
    );
    await historyStore.applyManualBangumiBinding(entry, binding);
    displayInfoCoordinator.onManualBangumiBindingChanged();
    await _invalidateSeriesDanmakuBindings(beforeEntries, entry);
    if (_disposed) return false;

    _homeMetadataRevision.value++;
    notifyListeners();
    pushToast(
      '已修正番剧匹配',
      subtitle: binding.displayTitle,
      kind: VelaToastKind.success,
    );
    return true;
  }

  /// Removes any manual series-scoped Bangumi binding for [entry]'s series,
  /// clears cached Bangumi metadata & auto danmaku bindings, and triggers
  /// fresh automatic backfill.
  Future<bool> restoreRecentSeriesAutoBangumi(RecentWatchEntry entry) async {
    if (_disposed) return false;
    final beforeEntries = historyStore.entriesInSameSeries(entry);
    await historyStore.clearManualBangumiBindingForEntry(entry);
    displayInfoCoordinator.onManualBangumiBindingChanged();
    await _invalidateSeriesDanmakuBindings(beforeEntries, entry);
    if (_disposed) return false;

    _homeMetadataRevision.value++;
    notifyListeners();
    pushToast(
      '已恢复自动匹配',
      subtitle: '正在重新匹配番剧信息',
      kind: VelaToastKind.info,
    );
    return true;
  }

  Future<void> _invalidateSeriesDanmakuBindings(
    List<RecentWatchEntry> entries,
    RecentWatchEntry anchor,
  ) async {
    final effectiveEntries =
        entries.isEmpty ? <RecentWatchEntry>[anchor] : entries;
    final folderKey = DisplayInfoCoordinator.seriesFolderKeyFor(anchor.locator);
    final episodeKeys = <String>{
      for (final e in effectiveEntries) ...[
        if (e.episodeKey.trim().isNotEmpty) e.episodeKey.trim(),
        if (e.locator.trim().isNotEmpty) e.locator.trim(),
      ],
    };
    final seriesKeys = <String>{
      if (folderKey != null && folderKey.isNotEmpty) folderKey,
      if (anchor.titleClaims.cleanSeriesTitle.trim().isNotEmpty)
        anchor.titleClaims.cleanSeriesTitle.trim(),
      for (final e in effectiveEntries) ...[
        if (e.seriesKey != null && e.seriesKey!.trim().isNotEmpty)
          e.seriesKey!.trim(),
        if (e.titleClaims.cleanSeriesTitle.trim().isNotEmpty)
          e.titleClaims.cleanSeriesTitle.trim(),
        if (e.bangumiChineseTitle != null &&
            e.bangumiChineseTitle!.trim().isNotEmpty)
          e.bangumiChineseTitle!.trim(),
        if (e.episodeKey.trim().isNotEmpty) e.episodeKey.trim(),
      ],
    };
    final oldBangumiIds = <int>{
      for (final e in effectiveEntries)
        if (e.bangumiSubjectId != null && e.bangumiSubjectId! > 0)
          e.bangumiSubjectId!,
    };
    await danmakuSessionCoordinator.invalidateAutoBindingsForSeries(
      episodeKeys: episodeKeys,
      seriesKeys: seriesKeys,
      oldBangumiId: oldBangumiIds.isEmpty ? null : oldBangumiIds.first,
    );
    for (final extraId in oldBangumiIds.skip(1)) {
      await danmakuSessionCoordinator.invalidateAutoBindingsForSeries(
        oldBangumiId: extraId,
      );
    }
  }

  String displayIdentityKeyFor(String rawPath) =>
      displayInfoCoordinator.displayIdentityKeyFor(rawPath);

  Future<void> setManualMediaDisplayTitle(String identityKey, String? customTitle) =>
      displayInfoCoordinator.setManualMediaDisplayTitle(identityKey, customTitle);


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
  void requestDisplayInfoForPaths(List<String> rawPaths) =>
      displayInfoCoordinator.requestDisplayInfoForPaths(rawPaths);


  /// Terminal state for the active entry, `null` while playback is running.
  PlaybackEndState? get playbackEndState {
    if (!_currentItemIsOpen || !_mediaVisible ||
        _openingMediaNotifier.value.isOpening ||
        _playbackState.status != PlaybackStatus.completed ||
        systemWatchAidsCoordinator.sleepTimerRunning || _updateShutdown != null) {
      return null;
    }
    return playbackQueueCoordinator.buildCompletedEndState();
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
  ValueListenable<SleepTimerAction> get sleepTimerNotifier => systemWatchAidsCoordinator.sleepTimerNotifier;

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

  bool get autoNextEnabled => systemWatchAidsCoordinator.sleepTimerNotifier.value == SleepTimerAction.off &&
      !systemWatchAidsCoordinator.sleepTimerRunning && _updateShutdown == null &&
      _playbackPreferences.value.autoPlayNextEpisode;

  Future<void> setSleepTimerAction(SleepTimerAction action) async {
    if (_disposed || _updateShutdown != null) return;
    systemWatchAidsCoordinator.setSleepTimerAction(action);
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
    final danmakuLoad = danmakuSessionCoordinator.loadPreferences();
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

  /// Fail-open hot refresh of every persisted preference layer after a
  /// `.vela-profile` import. Never rebuilds [playerBackend]: each store is
  /// re-read from disk and the in-memory snapshots are republished, so a
  /// single corrupted section can never block the remaining reloads.
  Future<void> reloadAfterProfileImport() async {
    if (_disposed) return;
    try {
      await _settingsStore.reload();
    } catch (_) {
      // Corrupted settings keep the previous in-memory preferences.
    }
    if (_disposed) return;
    _playbackPreferences.value = _settingsStore.playbackPreferences;
    _allowSpeedWithEnhancement = _settingsStore.allowSpeedWithEnhancement;
    _calibrateRuntimePreferences();
    systemWatchAidsCoordinator.onPlaybackPreferencesChanged();
    try {
      await _audioCoordinator.reload();
    } catch (_) {}
    try {
      await historyStore.load();
    } catch (_) {}
    try {
      await danmakuSessionCoordinator.loadPreferences();
    } catch (_) {}
    try {
      await enhancementCoordinator.refreshAfterManagedInstall();
    } catch (_) {}
    if (_disposed) return;
    await _applyHwdecPolicyIfAvailable();
    notifyListeners();
  }

  ValueListenable<AppRuntimePreferences> get runtimePreferencesListenable =>
      _settingsStore.runtimePreferencesListenable;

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

  Future<void> setLowMemoryMode(bool value) async {
    if (_disposed) return;
    await _settingsStore.setLowMemoryMode(value);
    final pipeline = danmakuPipeline;
    if (!_disposed && pipeline is VelaDanmakuPipeline) {
      await pipeline.refreshRuntimePreferences();
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> setLowMemoryReduceMotion(bool value) async {
    if (_disposed) return;
    await _settingsStore.setLowMemoryReduceMotion(value);
    if (!_disposed) notifyListeners();
  }

  Future<void> setSkipStartupSplash(bool value) async {
    if (_disposed) return;
    await _settingsStore.setSkipStartupSplash(value);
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
    (config) async => _setSubtitleProperty(
      'sub-fonts-dir',
      await _siblingFontsDirectory(_currentItemIsOpen ? _currentItem : null, config),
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

  Future<String> _siblingFontsDirectory(MediaItem? item, SubtitlePresentationConfig config) async {
    if (!enableLocalFontProbe || !config.autoLoadSiblingFonts || item?.kind != MediaSourceKind.localFile) {
      return '';
    }
    final parent = Directory(p.dirname(p.absolute(item!.locator)));
    try {
      // A single case-insensitive probe on Windows. Keep mixed-case
      // directory support on case-sensitive file systems.
      final candidates = Platform.isWindows
          ? [Directory(p.join(parent.path, 'Fonts'))]
          : await parent.list(followLinks: false)
              .where((e) => e is Directory && p.basename(e.path).toLowerCase() == 'fonts')
              .cast<Directory>().toList();
      for (final candidate in candidates) {
        if (!await candidate.exists()) continue;
        final physicalParent = await parent.resolveSymbolicLinks();
        final physical = await candidate.resolveSymbolicLinks();
        if (p.equals(p.join(physicalParent, p.basename(candidate.path)), physical)) {
          return p.normalize(physical).replaceAll('\\', '/');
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
      ('sub-fonts-dir', await _siblingFontsDirectory(item, config)),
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

  Future<void> _applyHwdecPolicyIfAvailable() async {
    try {
      await _applyHwdecPolicy();
    } catch (_) {
      pushToast(
        '无法恢复硬件解码设置',
        kind: VelaToastKind.error,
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
  void _enforceSpeedLock({bool announce = false}) {
    if (_disposed || !speedLocked) return;
    final rate = _playbackState.rate;
    if ((rate - 1.0).abs() < 0.001) return;
    unawaited(audioCoordinator.setPlaybackRate(1.0));
    if (announce) _announceSpeedLock();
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
      // Overlap asynchronous backend prerequisites with the brand animation.
      // Native initialization still waits for the first unmasked home frame.
      final host = playerBackend.surfaceHost;
      if (host is Win32PlanBSurfaceHost) {
        _startupAdapters ??= host.queryGpuAdapters();
      }
      unawaited(audioCoordinator.load().catchError(_reportInitializationError));
      return _startupSetup ??= _prepareStartup();
    }
    return ensureBackendWarmedUp();
  }

  void dispatchForwardedLaunch(SingleInstanceLaunchPayload payload) {
    if (_disposed) return;
    // Yield on receipt, before the 250 ms batch and any folder expansion.
    // A launch can also arrive before the startup gate mounts the shell.
    MediaOpeningState? pending;
    if (_backendWarmup == null && _startupOpen == null &&
        !_openingMediaNotifier.value.isOpening && !_mediaVisible) {
      for (final path in payload.arguments) {
        if (!LocalFileMediaSourceProvider.isSupportedVideoPath(path.trim())) continue;
        StartupTimingRecorder.instance.markForwardedMedia();
        pending = MediaOpeningState(
          isOpening: true,
          displayTitle: p.basename(path.trim()),
          phaseLabel: '正在打开',
        );
        _openingMediaNotifier.value = pending;
        if (_dismissEmptyStartup != null) unawaited(ensureBackendWarmedUp());
        break;
      }
    }
    unawaited(_openStartupPaths(payload).whenComplete(() {
      // A real open replaces the provisional state. Never clear a later open.
      if (!_disposed && pending != null &&
          identical(_openingMediaNotifier.value, pending)) {
        _openingMediaNotifier.value = const MediaOpeningState();
      }
    }));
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

  /// Coalesces concurrent startup history loads into a single disk read.
  Future<void> ensureHistoryLoaded() =>
      _initialHistoryLoadFuture ??= historyStore.load();

  Future<void> _prepareStartup() async {
    try {
      _subscribeForStartup();
      await ensureHistoryLoaded();
      if (!_disposed) notifyListeners();
    } catch (error) {
      _reportInitializationError(error);
    } finally {
      _startupPrepared = true;
    }
  }

  void _subscribeForStartup() {
    danmakuSessionCoordinator.attach();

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
        if ((state.status == PlaybackStatus.completed ||
                state.status == PlaybackStatus.error) &&
            (_backendOpeningGeneration != _mediaSessionGeneration ||
                state.currentUri != _backendOpeningUri ||
                (state.status == PlaybackStatus.completed && !_currentItemIsOpen))) {
          return;
        }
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
        systemWatchAidsCoordinator.onPlaybackActiveChanged(
          effectiveState.isPlaying &&
              _backendOpeningGeneration == _mediaSessionGeneration &&
              effectiveState.currentUri == _backendOpeningUri,
        );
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
        final bucketsChanged = danmakuSessionCoordinator.onPlaybackSample(effectiveState);
        playbackQueueCoordinator.maybePersistProgress();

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
        enhancementCoordinator.handleBackendLog(entry);
        if (!systemWatchAidsCoordinator.handleBackendLog(entry)) {
          audioCoordinator.handleBackendLog(entry);
        }
        if (entry.level.index >= runtimeConfig.mpvLogLevel.index) {
          _logs.add(entry);
          if (_logs.length > 300) {
            _logs.removeRange(0, _logs.length - 300);
          }
          _logsRevision.value++;
        }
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

      final blockRulesFuture = danmakuBlockRuleStore.load();
      await _settingsStore.load();
      if (_disposed) return;
      _calibrateRuntimePreferences();
      await Future.wait([audioCoordinator.load(), blockRulesFuture]);
      if (_disposed) return;
      _playbackPreferences.value = _settingsStore.playbackPreferences;
      final libmpvPath = runtimeConfig.resolveLibmpvPath();
      if (host is Win32PlanBSurfaceHost) {
        final adapters = await (_startupAdapters ?? host.queryGpuAdapters());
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
        mpvTargetPeak: runtimeConfig.mpvTargetPeak,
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
    String? actionLabel,
    VoidCallback? onAction,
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
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  void openManualDanmakuSearch({bool automatic = false}) =>
      danmakuSessionCoordinator.openManualDanmakuSearch(automatic: automatic);

  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) => danmakuSessionCoordinator.searchDanmakuAnime(keyword, onPartialResults: onPartialResults);

  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(String bangumiId, {String? serverUrl}) =>
      danmakuSessionCoordinator.fetchDanmakuEpisodes(bangumiId, serverUrl: serverUrl);

  Future<bool> bindDanmakuEpisode({
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
  }) => danmakuSessionCoordinator.bindDanmakuEpisode(
    episodeId: episodeId, label: label, serverUrl: serverUrl, serverLabel: serverLabel,
    bangumiId: bangumiId, bangumiTitle: bangumiTitle,
  );

  Future<void> setDanmakuDedupStrength(DanmakuDedupStrength strength) =>
      danmakuSessionCoordinator.setDanmakuDedupStrength(strength);

  DanmakuDedupStrength get danmakuDedupStrength => danmakuSessionCoordinator.danmakuDedupStrength;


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

  Future<void> handleDroppedPaths(List<String> rawPaths) =>
      playbackQueueCoordinator.handleDroppedPaths(rawPaths);

  Future<void> _attachDroppedFiles(
    List<String> danmakuPaths,
    List<String> subtitlePaths,
    List<String> audioPaths,
    int generation,
  ) async {
    await danmakuSessionCoordinator.attachLocalFiles(danmakuPaths, generation);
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
          pushToast('无法加载外挂字幕', kind: VelaToastKind.error);
        }
      }
      for (final path in audioPaths) {
        if (!_hasCurrentMedia(generation)) return;
        _manuallySelectedTracks.add(TrackType.audio);
        try {
          await playerBackend.sendEngineCommand(['audio-add', path, 'select']);
          if (!_isCurrentMediaSession(generation)) return;
          pushToast(
            '已加载外挂音轨',
            subtitle: p.basename(path),
            kind: VelaToastKind.success,
          );
        } catch (_) {
          if (!_isCurrentMediaSession(generation)) return;
          pushToast('无法加载外挂音轨', kind: VelaToastKind.error);
        }
      }
    });
  }

  Future<void> openRecentEntry(RecentWatchEntry entry) =>
      playbackQueueCoordinator.openRecentEntry(entry);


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

  Future<void> removeRecentEntry(String locator) => playbackQueueCoordinator.removeRecentEntry(locator);

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => _openMediaItem(item, preferredSlot: preferredSlot, showToast: showToast);

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && generation == _mediaSessionGeneration;

  int _advanceMediaSession() {
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) backend.cancelPendingOpen();
    _cancelStageReassert();
    _cancelChapterRetry();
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

  String _openingTitle(MediaItem item) {
    final title = item.displayTitle.trim();
    final uri = Uri.tryParse(title);
    if (uri != null && uri.hasAuthority) {
      return uri.pathSegments.isEmpty || uri.pathSegments.last.isEmpty
          ? '网络媒体'
          : uri.pathSegments.last.split(RegExp(r'[?#]')).first;
    }
    return title.split(RegExp(r'[?#]')).first;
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
    playbackQueueCoordinator.resetInheritance(hadDirectHistory: hadDirectHistory);
    playbackQueueCoordinator.clearPendingInheritance();
    final generation = _advanceMediaSession();
    unawaited(setSleepTimerAction(SleepTimerAction.off));
    _openingMediaNotifier.value = MediaOpeningState(
      isOpening: true,
      displayTitle: _openingTitle(item),
      phaseLabel: '正在打开',
    );
    enhancementCoordinator.resetRangeRetry();
    danmakuSessionCoordinator.cancelLoad();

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

        await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        if (!_isCurrentMediaSession(generation)) return;
        _completionLatched = false;
        _currentItem = item;
        _currentItemIsOpen = false;
        _playbackState = PlaybackState(
          status: PlaybackStatus.opening,
          currentUri: item.locator,
          rate: _playbackState.rate,
          volume: _playbackState.volume,
          isMuted: _playbackState.isMuted,
        );
        _playbackPositionNotifier.value = _playbackState;
        notifyListeners();
        _resetChapterState();
        _manuallySelectedTracks.clear();
        _appliedTrackMemory.clear();
        _currentIdentity = item.episodeIdentity;
        displayInfoCoordinator.reset();
        initialDisplayKey = displayInfoCoordinator.prime(item.locator, identity: item.episodeIdentity);
        _statusMessage = '正在打开 ${_openingTitle(item)}…';

        identity = _resolveOpeningIdentity(item).then<MediaEpisodeIdentity?>(
          (value) => value, onError: (Object _) => null,
        );
        if (localQueue == null) {
          playlist = playbackQueueCoordinator.findLocalPlaylist(item, localProvider);
        }
        if (localProvider != null) {
          unawaited(_discoverOpeningSubtitles(localProvider, item.locator, generation));
        }
        danmakuSessionCoordinator.onMediaOpening();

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
          if (!_isCurrentMediaSession(generation)) return;
          _cancelStageReassert();
          _stageReassert = Timer(const Duration(milliseconds: 350), () {
            _stageReassert = null;
            if (_isCurrentMediaSession(generation)) {
              unawaited(host.reassertStageRect());
            }
          });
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
          displayInfoCoordinator.infoForItem(item, resolvedIdentity)?.bangumiSubjectId;
      final effectiveIdentity = displayBangumiId != null &&
              displayBangumiId > 0 &&
              resolvedIdentity != null
          ? PlaybackQueueCoordinator.identityWithBangumiId(resolvedIdentity, displayBangumiId)
          : resolvedIdentity;
      _currentIdentity = effectiveIdentity;
      playbackQueueCoordinator.setLocalPlaylist(paths ?? const <String>[], item.locator);
      displayInfoCoordinator.alignResolvedIdentity(item, _currentIdentity, initialDisplayKey);
      if (!hadDirectHistory) {
        await playbackQueueCoordinator.inheritExactIdentityEvidence(
          item,
          effectiveIdentity,
          generation,
        );
        if (!_isCurrentMediaSession(generation)) return;
      }
      if (displayBangumiId != null && displayBangumiId > 0) {
        playbackQueueCoordinator.confirmBangumiIdentity(displayBangumiId);
      }
      await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
      if (!_isCurrentMediaSession(generation)) return;

      danmakuSessionCoordinator.loadForCurrent(item, generation);
      unawaited(_refreshRecommendation());
      notifyListeners();
    } catch (_) {
      if (!_isCurrentMediaSession(generation)) return;
      final title = _openingTitle(item);
      pushToast('打开媒体失败', subtitle: title, kind: VelaToastKind.error);
      if (!_isCurrentMediaSession(generation)) return;
      if (!opened && identical(_currentItem, item)) {
        _mediaVisible = false;
        _completionLatched = false;
        _currentItem = null;
        _playbackState = const PlaybackState(status: PlaybackStatus.idle);
        _playbackPositionNotifier.value = _playbackState;
        notifyListeners();
        if (_isCurrentMediaSession(generation)) {
          await _returnHome(preserveQueue: true);
        }
      }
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
  Future<void> _restoreInheritedSlot(RecentWatchEntry entry, int generation) async {
    final slot = _resumeSlotFor(entry);
    if (slot != null && slot != activeSlot && !enhancementCoordinator.controlsMediaOpen) {
      await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
    }
  }

  void _onDisplayBackfill(MediaDisplayInfo info, String rawPath) {
    _maybeConfirmBangumiFromDisplay(info);
    if (info.source == DisplayTitleSource.bangumiMatched ||
        info.source == DisplayTitleSource.manualOverride) {
      unawaited(danmakuSessionCoordinator.retryWithDisplayInfo(info: info, rawPath: rawPath));
    }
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
    playbackQueueCoordinator.confirmBangumiIdentity(subjectId);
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

  Future<void> playPreviousLocalEpisode() => playbackQueueCoordinator.playPreviousLocalEpisode();

  Future<void> playNextLocalEpisode({
    bool silent = false,
    bool respectSkipNonMainFeature = false,
  }) => playbackQueueCoordinator.playNextLocalEpisode(
    silent: silent,
    respectSkipNonMainFeature: respectSkipNonMainFeature,
  );

  Future<void> playLocalQueueIndex(int index) => playbackQueueCoordinator.playLocalQueueIndex(index);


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

  Future<void> _refreshRecommendation() =>
      enhancementCoordinator.refreshRecommendation(_telemetry);

  /// Returns to the opaque empty home state and hides Plan B `VideoHostWindow`.
  Future<void> closeCurrentMedia() => _returnHome(preserveQueue: false);

  Future<void> _returnHome({required bool preserveQueue}) {
    if (_disposed || _updateShutdown != null) return Future<void>.value();
    systemWatchAidsCoordinator.onMediaClosed();
    unawaited(setSleepTimerAction(SleepTimerAction.off));
    _cancelHoldCompareForMediaEnd();
    final generation = _advanceMediaSession();
    danmakuSessionCoordinator.onMediaClosing(generation);
    _resetChapterState();
    _subDelaySeconds.value = 0;
    _finishOpening();
    return _serializeMediaTransition(() => _closeCurrentMedia(generation, preserveQueue));
  }

  Future<void> _closeCurrentMedia(int generation, bool preserveQueue) async {
    if (!_isCurrentMediaSession(generation)) return;
    enhancementCoordinator.resetRangeRetry();
    _completionLatched = false;
    playbackQueueCoordinator.resetInheritance();
    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    playbackQueueCoordinator.clearPendingInheritance();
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
    final host = playerBackend.surfaceHost;
    if (_windowState.isPip || host.currentWindowState.isPip) {
      try {
        final stillPip = await host.togglePictureInPicture();
        if (!_disposed) {
          final updated = host.currentWindowState;
          _windowState = !stillPip && updated.isPip
              ? updated.copyWith(isPip: false)
              : updated;
        }
      } catch (_) {
        // Returning home must proceed even if PiP exit fails.
      }
      if (!_isCurrentMediaSession(generation)) return;
    }
    _mediaVisible = false;
    _currentItem = null;
    _currentItemIsOpen = false;
    displayInfoCoordinator.reset();
    if (!preserveQueue) playbackQueueCoordinator.clearQueue();
    _currentIdentity = null;
    danmakuSessionCoordinator.clearSources();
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

  Future<ManagedRootChangeResult?> pickAndChangeManagedRuntimeRoot() =>
      enhancementCoordinator.changeManagedRuntimeRoot();

  Future<ManagedRootChangeResult?> resetManagedRuntimeRootToDefault() =>
      enhancementCoordinator.resetManagedRuntimeRootToDefault();

  Future<ManagedRootChangeResult?> uninstallPreviousManagedRuntime() =>
      enhancementCoordinator.uninstallPreviousManagedRuntime();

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
      _cancelChapterRetry();
      _chapterRetry = Timer(const Duration(milliseconds: 150), () {
        _chapterRetry = null;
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
          pushToast('已自动${suggestion.label}', kind: VelaToastKind.success);
        }
      });
    } catch (_) {
      if (_hasCurrentMedia(generation)) {
        pushToast('无法${suggestion.label}', kind: VelaToastKind.error);
      }
    }
  }

  void _resetChapterState() {
    _cancelChapterRetry();
    _chapterJson = null;
    _chapterDuration = null;
    _dismissedChapterIndices.clear();
    _autoSkippedChapterIndices.clear();
    if (_chapters.value.isNotEmpty) _chapters.value = const [];
    _activeChapter.value = null;
    _skipSuggestion.value = null;
  }

  void _cancelChapterRetry() {
    _chapterRetry?.cancel();
    _chapterRetry = null;
  }

  void _cancelStageReassert() {
    _stageReassert?.cancel();
    _stageReassert = null;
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

  void _cancelHoldCompareForMediaEnd() {
    cancelHoldCompare();
    _holdCompareLifecycle?.dispose();
    _holdCompareLifecycle = null;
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
    isDelta: true,
  );

  Future<void> setSubDelay(double seconds) => _adjustDelay(
    seconds,
    seconds: _subDelaySeconds,
    limit: 30,
    property: 'sub-delay',
    label: '字幕延迟',
    isDelta: false,
  );

  Future<void> resetSubDelay() => setSubDelay(0);

  Future<void> adjustAudioDelay(double deltaSeconds) async {
    final generation = _mediaSessionGeneration;
    if (!deltaSeconds.isFinite || !_hasCurrentMedia(generation)) return;
    await audioCoordinator.adjustAudioDelay(deltaSeconds);
    if (!_hasCurrentMedia(generation)) return;
    final seconds = audioDelaySecondsListenable.value;
    final sign = seconds > 0 ? '+' : '';
    pushToast('音轨延迟 $sign${seconds.toStringAsFixed(2)} s');
  }

  Future<void> _adjustDelay(
    double value, {
    required ValueNotifier<double> seconds,
    required double limit,
    required String property,
    required String label,
    required bool isDelta,
  }) async {
    final generation = _mediaSessionGeneration;
    if (!value.isFinite || !_hasCurrentMedia(generation)) return;
    await _serializeMediaTransition(() async {
      if (!_hasCurrentMedia(generation)) return;
      final clamped = (isDelta ? seconds.value + value : value)
          .clamp(-limit, limit)
          .toDouble();
      final next = clamped == 0 ? 0.0 : clamped;
      try {
        await playerBackend.setEngineProperty(property, next.toString());
      } catch (_) {
        if (_hasCurrentMedia(generation)) {
          pushToast('无法调整$label', kind: VelaToastKind.error);
        }
        return;
      }
      if (!_hasCurrentMedia(generation)) return;
      seconds.value = next;
      final sign = next > 0 ? '+' : '';
      pushToast('$label $sign${next.toStringAsFixed(2)} s');
    });
  }

  Future<String?> captureScreenshot() {
    final generation = _mediaSessionGeneration;
    return systemWatchAidsCoordinator.captureScreenshot(
      includeSubtitles: _playbackPreferences.value.screenshotIncludeSubtitles,
      copyToClipboard: _playbackPreferences.value.screenshotCopyToClipboard,
      isCurrent: () => _hasCurrentMedia(generation),
      serialize: _serializeMediaTransition,
    );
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
    return setRate(rate.clamp(0.25, 4.0));
  }

  Future<void> resetSpeed() => _disposed
      ? Future<void>.value()
      : setRate(1.0);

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
    playbackQueueCoordinator.markManualSeek();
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
  Future<void> setRate(double rate) async {
    final clamped = speedLocked && rate > 1.0 ? 1.0 : rate;
    if (clamped != rate) {
      _announceSpeedLock();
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

  void _announceSpeedLock() {
    pushToast(
      '增强模式下倍速已锁定 1.0x',
      subtitle: '可在播放设置中允许增强时倍速',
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
    return DisplayInfoCoordinator.seriesKeyFor(item, item.episodeIdentity, fallbackTitle: title);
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
    if (_windowClose != null) return;
    systemWatchAidsCoordinator.scheduleWindowBoundsSave();
  }


  Future<void> closeWindow() => _windowClose ??= _closeWindow();

  Future<void> _closeWindow() async {
    systemWatchAidsCoordinator.onUpdateShutdown();
    final coverShutdown = drainHomeCoverJobsBeforeShutdown?.call();
    _cancelHoldCompareForMediaEnd();
    _advanceMediaSession();
    await _holdCompareTransition;
    danmakuSessionCoordinator.cancelLoad();
    _finishOpening();
    await systemWatchAidsCoordinator.saveWindowBounds();
    try {
      await cancelManagedRuntimeDownload();
    } catch (_) {
      // Never block window close if installer cancellation throws.
    }
    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    try {
      // The native host closes right after this; the sidecar must be reaped
      // (or its startup withdrawn) before the process can lose its Dart side.
      await danmakuPipeline.clear();
    } catch (_) {
      // Sidecar shutdown must never block window close.
    }
    await coverShutdown;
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
    if (_playbackState.status != PlaybackStatus.completed) return;
    final generation = _mediaSessionGeneration;
    systemWatchAidsCoordinator.onMediaCompleted(
      persistProgress: () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      canStart: () => _windowClose == null && _updateShutdown == null &&
          _hasCurrentMedia(generation) &&
          _playbackState.status == PlaybackStatus.completed &&
          _playbackState.currentUri == _backendOpeningUri,
      canFinish: () => _windowClose == null,
      releasePlayback: () {
        _currentItemIsOpen = false;
        return _updateShutdown = _releasePlaybackForUpdate(keepWindow: true);
      },
      quitApp: _onRequestAppExit ?? closeWindow,
    );
  }


  Future<void> _releasePlaybackForUpdate({bool keepWindow = false}) async {
    systemWatchAidsCoordinator.onUpdateShutdown();
    final coverShutdown = drainHomeCoverJobsBeforeShutdown?.call();
    danmakuSessionCoordinator.cancelLoad();
    _cancelHoldCompareForMediaEnd();
    _cancelStageReassert();
    _resetChapterState();
    await _backendWarmup;
    await _mediaTransition;
    _advanceMediaSession();
    final backend = playerBackend;
    final disposeBackend = keepWindow && backend is LibmpvPlanBPlayerBackend &&
        backend.surfaceHost is Win32PlanBSurfaceHost
        ? backend.disposeKeepingSurfaceHost
        : backend.dispose;
    Object? failure;
    StackTrace? failureStack;
    for (final release in <Future<void> Function()>[
      () async { await _holdCompareTransition; },
      () async { await coverShutdown; },
      cancelManagedRuntimeDownload,
      () async {
        try {
          await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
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

  void toggleDanmakuVisible() => danmakuSessionCoordinator.toggleDanmakuVisible();

  void setDanmakuOpacity(double value) => danmakuSessionCoordinator.setDanmakuOpacity(value);

  void setDanmakuDisplayArea(double value) => danmakuSessionCoordinator.setDanmakuDisplayArea(value);

  void setDanmakuFontScale(double value) => danmakuSessionCoordinator.setDanmakuFontScale(value);

  void setDanmakuScrollSpeed(double value) => danmakuSessionCoordinator.setDanmakuScrollSpeed(value);

  void setDanmakuScaleWithScreen(bool value) => danmakuSessionCoordinator.setDanmakuScaleWithScreen(value);

  void setDanmakuAvoidSubtitles(bool value) => danmakuSessionCoordinator.setDanmakuAvoidSubtitles(value);

  void setDanmakuBold(bool value) => danmakuSessionCoordinator.setDanmakuBold(value);

  void setDanmakuFontFamily(String value) => danmakuSessionCoordinator.setDanmakuFontFamily(value);

  void setDanmakuStrokeStyle(DanmakuStrokeStyle value) => danmakuSessionCoordinator.setDanmakuStrokeStyle(value);

  void resetDanmakuStyleDefaults() => danmakuSessionCoordinator.resetDanmakuStyleDefaults();

  Future<void> updateDanmakuFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) => danmakuSessionCoordinator.updateDanmakuFilter(mutate);

  Future<void> sendDanmaku({
    required String text,
    DanmakuMode mode = DanmakuMode.scrollRtl,
    int colorArgb = 0xFFFFFFFF,
    double fontSize = 25.0,
  }) => danmakuSessionCoordinator.sendDanmaku(
    text: text, mode: mode, colorArgb: colorArgb, fontSize: fontSize,
  );

  Future<void> adjustSourceOffset(String sourceId, Duration delta) =>
      danmakuSessionCoordinator.adjustSourceOffset(sourceId, delta);

  Future<void> toggleSourceEnabled(String sourceId, bool enabled) =>
      danmakuSessionCoordinator.toggleSourceEnabled(sourceId, enabled);


  String get displayDiagnostics {
    final backend = playerBackend;
    return backend is LibmpvPlanBPlayerBackend
        ? backend.displayDiagnostics
        : 'unavailable';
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
      ..writeln('planBLog: ${p.join(dataDirDisplay, 'vela_planb.log')}')
      ..writeln('mpvLogLevel: ${runtimeConfig.mpvLogLevel.name}')
      ..writeln(
        'animejanai.conf: ${enhancementCoordinator.redactDiagnostics(runtimeConfig.animejanaiConfPath)} '
        '(exists=${runtimeConfig.confExists})',
      )
      ..writeln('display = $displayDiagnostics')
      ..writeln('thumbnail = ${readThumbnailDiagnostics?.call() ?? 'inactive'}')
      ..writeln('downloadSource = ${_settingsStore.downloadSourceDiagnostics}')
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
    unawaited(drainHomeCoverJobsBeforeShutdown?.call());
    drainHomeCoverJobsBeforeShutdown = null;
    systemWatchAidsCoordinator.dispose();
    final startupService = _startupService;
    if (startupService is LocalStartupService) startupService.dispose();
    _selfUpdate?.dispose();
    _dismissEmptyStartup = null;
    danmakuSessionCoordinator.dispose();
    _playbackPreferences.dispose();
    _secondarySubtitleTrackId.dispose();
    _hwdecPolicy.dispose();
    _aspectPreset.dispose();
    _cancelChapterRetry();
    _cancelStageReassert();
    _chapters.dispose();
    _activeChapter.dispose();
    _skipSuggestion.dispose();
    _holdCompareTimer?.cancel();
    _holdCompareLifecycle?.dispose();
    _holdCompare.dispose();
    _subDelaySeconds.dispose();
    final audioShutdown = audioCoordinator.dispose();
    _toast.dispose();
    _logsRevision.dispose();
    _homeMetadataRevision.dispose();
    unawaited(playbackQueueCoordinator.persistCurrentWatchProgress(force: true));
    playbackQueueCoordinator.dispose();
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    displayInfoCoordinator.dispose();
    _playbackPositionNotifier.dispose();
    _telemetryNotifier.dispose();
    _openingMediaNotifier.dispose();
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
  final settings = settingsStore ?? AppSettingsStore();
  final enhancementInstaller = EnhancementInstallerService(
    readDownloadSource: () => settings.downloadSourcePreferences,
    store: managedStore,
    readActiveSource: () => enhancement.preferences.runtimeSource,
    readByorBound: () => enhancement.preferences.hasByorRoot,
    readProxyOverride: () => enhancement.preferences.proxyOverride,
    readManagedRuntimeRoot: () => enhancement.preferences.managedRuntimeRoot,
    onManagedRuntimeRootChanged: (nextRoot) =>
        enhancement.setManagedRuntimeRoot(nextRoot),
    onRootChangedRefresh: () => enhancement.refreshAfterManagedRootChanged(),
    onInstallActivated: () => controller.enhancementCoordinator.refreshAfterManagedInstall(),
    onBeforeUninstall: () => controller.enhancementCoordinator.prepareForManagedUninstall(),
  );
  final history = LocalWatchHistoryStore();
  final media = LocalFileMediaSourceProvider(
    historyStore: history,
    defaultDirectory: config.defaultMediaDir,
  );
  final blockRuleStore = DanmakuBlockRuleStore();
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
