import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/bangumi_search_client.dart';
import '../media/local_file_media_source_provider.dart';
import '../platform/win32_wake_lock.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/windows_proxy_resolver.dart';
import '../startup/local_startup_service.dart';
import '../ui/vela_toast.dart';
import '../update/vela_self_update_controller.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session_coordinator.dart';
import 'display_info_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';

import 'chapter_coordinator.dart';
import 'desktop_player_factory.dart';
import 'playback_event_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'player_shutdown_coordinator.dart';
import 'player_startup_coordinator.dart';
import 'track_presentation_coordinator.dart';

export 'enhancement_coordinator.dart'
    show shouldAnnounceExperimentalResumeFallback, shouldAnnounceUnknownResumeFallback;
export 'player_startup_coordinator.dart' show MediaOpeningState;

Future<MediaEpisodeIdentity?> _identifyLocalMedia(String path) =>
    Isolate.run(() => LocalFileMediaSourceProvider.resolveLocalFileIdentity(path));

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
      invalidateBindings: ({episodeKeys = const [], seriesKeys = const [], oldBangumiId}) =>
          danmakuSessionCoordinator.invalidateAutoBindingsForSeries(
            episodeKeys: episodeKeys,
            seriesKeys: seriesKeys,
            oldBangumiId: oldBangumiId,
          ),
      onChanged: notifyListeners,
      publishToast: pushToast,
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
      restoreInheritedSlot: (entry, generation) =>
          enhancementCoordinator.restoreInheritedSlot(entry, generation),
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
      applyHwdecPolicy: () => _policy.applyHwdecPolicy(),
      restoreHwdecPolicy: () => _policy.applyHwdecPolicyIfAvailable(),
      prepareManualSwitch: () => _policy.cancelHoldCompareForSelection(),
      persistWatchProgress: () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      enforceSpeedLock: ({announce = false}) => _policy.enforceSpeedLock(announce: announce),
      setStatusMessage: (message) => _statusMessage = message,
      publishToast: pushToast,
    );
    _policy = EnhancementPlaybackPolicy(
      enhancement: enhancementCoordinator,
      playerBackend: playerBackend,
      audioCoordinator: _audioCoordinator,
      settings: _settingsStore,
      preferences: _playbackPreferences,
      readPlayback: () => _playbackState,
      blocked: () => busy,
      hasCurrentMedia: _hasCurrentMedia,
      minimized: () => windowState.isMinimized,
      readGeneration: () => _mediaSessionGeneration,
      serialize: _serializeMediaTransition,
      notifyListeners: notifyListeners,
      pushToast: pushToast,
    );
    _stage = PlaybackStageCoordinator(
      playerBackend: playerBackend,
      isDisposed: () => _disposed,
      isInitialized: () => initialized,
      isCurrent: _isCurrentMediaSession,
      readGeneration: () => _mediaSessionGeneration,
      readPlayback: () => _playbackState,
      preferences: _playbackPreferences,
      notifyListeners: notifyListeners,
      cancelHoldCompare: cancelHoldCompare,
      saveBounds: () {
        if (!_shutdown.closing) systemWatchAidsCoordinator.scheduleWindowBoundsSave();
      },
      closeWindow: closeWindow,
    );
    _chapters = ChapterCoordinator(
      playerBackend: playerBackend,
      readGeneration: () => _mediaSessionGeneration,
      hasCurrentMedia: _hasCurrentMedia,
      serialize: _serializeMediaTransition,
      preferences: _playbackPreferences,
      pushToast: pushToast,
      readPlayback: () => _playbackState,
      readOpeningUri: () => _backendOpeningUri,
      seekTo: seekTo,
    );
    _tracks = TrackPresentationCoordinator(
      playerBackend: playerBackend,
      readGeneration: () => _mediaSessionGeneration,
      hasCurrentMedia: _hasCurrentMedia,
      serialize: _serializeMediaTransition,
      preferences: _playbackPreferences,
      pushToast: pushToast,
      enableLocalFontProbe: this.enableLocalFontProbe,
      settings: _settingsStore,
      audioCoordinator: _audioCoordinator,
      isDisposed: () => _disposed,
      isInitialized: () => initialized,
      isCurrent: _isCurrentMediaSession,
      isOpen: () => _currentItemIsOpen,
      readItem: () => _currentItem,
      readPlayback: () => _playbackState,
      readOpeningGeneration: () => _backendOpeningGeneration,
      openingFailed: () => _backendOpeningError != null,
      updatePreference: _updatePlaybackPreference,
      readEngineProperty: readEngineProperty,
    );
    _events = PlaybackEventCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      audioCoordinator: _audioCoordinator,
      systemWatchAidsCoordinator: systemWatchAidsCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      policy: _policy,
      readDanmaku: () => danmakuSessionCoordinator,
      playbackQueueCoordinator: playbackQueueCoordinator,
      chapters: _chapters,
      tracks: _tracks,
      stage: _stage,
      droppedFiles: _droppedFilesStream,
      handleDroppedPaths: handleDroppedPaths,
      notifyListeners: notifyListeners,
      maybeRunSleepTimer: _maybeRunSleepTimer,
      finishOpening: _finishOpening,
      openingError: (error) => _backendOpeningError = error,
      readGeneration: () => _mediaSessionGeneration,
      openingGeneration: () => _backendOpeningGeneration,
      openingUri: () => _backendOpeningUri,
      startPosition: () => _backendStartPosition,
      isOpen: () => _currentItemIsOpen,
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
    _startup = PlayerStartupCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      audioCoordinator: _audioCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      policy: _policy,
      stage: _stage,
      danmaku: danmakuSessionCoordinator,
      events: _events,
      settings: _settingsStore,
      preferences: _playbackPreferences,
      opening: _openingMediaNotifier,
      loadHistory: historyStore.load,
      enqueue: (paths) => playbackQueueCoordinator.enqueueLocalPaths(paths, expandFolders: true),
      shuttingDown: () => _shutdown.updating,
      notifyListeners: notifyListeners,
      calibrate: _calibrateRuntimePreferences,
      setStatus: (message) => _statusMessage = message,
      startupService: startupService,
      scheduleStartupBatch: scheduleStartupBatch,
    );
    _shutdown = PlayerShutdownCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      settings: _settingsStore,
      audioCoordinator: _audioCoordinator,
      systemWatchAidsCoordinator: systemWatchAidsCoordinator,
      danmakuSessionCoordinator: danmakuSessionCoordinator,
      playbackQueueCoordinator: playbackQueueCoordinator,
      enhancement: enhancementCoordinator,
      policy: _policy,
      stage: _stage,
      chapters: _chapters,
      startup: _startup,
      readTransition: () => _mediaTransition,
      advance: _advanceMediaSession,
      finishOpening: _finishOpening,
      markClosed: () => _currentItemIsOpen = false,
      busy: () => busy,
      readDrain: () => drainHomeCoverJobsBeforeShutdown,
    );
  }

  late final EnhancementPlaybackPolicy _policy;
  late final PlaybackStageCoordinator _stage;
  late final ChapterCoordinator _chapters;
  late final TrackPresentationCoordinator _tracks;
  late final PlaybackEventCoordinator _events;
  late final PlayerStartupCoordinator _startup;
  late final PlayerShutdownCoordinator _shutdown;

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

  final AppSettingsStore _settingsStore;
  late final AudioCoordinator _audioCoordinator;
  AudioCoordinator get audioCoordinator => _audioCoordinator;
  final Future<void> Function()? _onRequestAppExit;

  /// The home shelf can finish releasing its active decoder before shutdown.
  AsyncCallback? drainHomeCoverJobsBeforeShutdown;
  String Function()? readThumbnailDiagnostics;

  VelaSelfUpdateController get selfUpdate => _shutdown.selfUpdate;
  final Stream<List<String>>? _droppedFilesStream;

  late final EnhancementCoordinator _enhancementCoordinator;

  EnhancementCoordinator get enhancementCoordinator => _enhancementCoordinator;

  /// Monotonic media-session fence. Bumped by `openMediaItem` and
  /// `closeCurrentMedia`; async enhancement probes compare their captured
  /// token so a late range read can never write into a newer session.
  int _mediaSessionGeneration = 0;
  Future<void>? _mediaTransition;
  int? _backendOpeningGeneration;
  String? _backendOpeningUri;
  String? _backendOpeningError;
  Duration _backendStartPosition = Duration.zero;
  bool _currentItemIsOpen = false;
  final ValueNotifier<MediaOpeningState> _openingMediaNotifier =
      ValueNotifier<MediaOpeningState>(const MediaOpeningState());

  ValueListenable<MediaOpeningState> get openingMediaNotifier =>
      _openingMediaNotifier;

  PlaybackState get _playbackState => _events.playback;
  bool get _mediaVisible => _stage.mediaVisible;
  MediaItem? _currentItem;
  MediaEpisodeIdentity? _currentIdentity;

  final _playbackPreferences = ValueNotifier(PlaybackPreferences.defaults);
  String _statusMessage = '正在初始化 Plan B 引擎…';
  final _toast = ValueNotifier<VelaToastMessage?>(null);
  int _toastSequence = 0;
  bool _disposed = false;

  bool get initialized => _startup.initialized;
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
  String? get initError => _startup.initError;

  int? get nativeWid => _startup.nativeWid;
  PlaybackState get playbackState => _playbackState;
  ValueListenable<PlaybackState> get playbackPositionListenable =>
      _events.position;
  bool _diagnosticsVisible = false;
  bool get diagnosticsVisible => _diagnosticsVisible;

  void setDiagnosticsVisible(bool visible) {
    if (_disposed || visible == _diagnosticsVisible) return;
    _diagnosticsVisible = visible;
    notifyListeners();
  }

  void observeTelemetry(bool observed) => _events.observeTelemetry(observed);

  PlaybackTelemetry get telemetry => _events.telemetry;
  ValueListenable<PlaybackTelemetry> get telemetryListenable =>
      _events.telemetryListenable;
  WindowStateSnapshot get windowState => _stage.windowState;

  /// Bumped whenever the native window settled a move/resize; the shell uses
  /// it to force one fresh stage-rect sync (channel races can leave a stale
  /// offset even when the logical rect looks unchanged).
  int get windowGeometryRevision => _stage.windowGeometryRevision;
  List<QualitySlotSpec> get qualitySlots => enhancementCoordinator.qualitySlots;
  int get activeSlot => enhancementCoordinator.activeSlot;
  int? get lastSwitchMs => enhancementCoordinator.lastSwitchMs;
  AutoTuneRecommendation? get recommendation => enhancementCoordinator.recommendation;
  MediaItem? get currentItem => _currentItem;
  MediaEpisodeIdentity? get currentIdentity => _currentIdentity;
  List<DanmakuSourceInfo> get danmakuSources => danmakuSessionCoordinator.danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets => danmakuSessionCoordinator.densityBuckets;
  ValueListenable<int> get logsRevisionListenable => _events.logsRevisionListenable;
  List<BackendLogEntry> get recentLogs => _events.recentLogs;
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
      displayInfoCoordinator.homeMetadataRevisionListenable;

  int get homeMetadataRevision => displayInfoCoordinator.homeMetadataRevision;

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

  Future<bool> rebindRecentSeriesBangumi(
    RecentWatchEntry entry,
    BangumiSubjectCandidate candidate,
  ) => displayInfoCoordinator.rebindRecentSeriesBangumi(entry, candidate);

  Future<bool> restoreRecentSeriesAutoBangumi(RecentWatchEntry entry) =>
      displayInfoCoordinator.restoreRecentSeriesAutoBangumi(entry);

  String displayIdentityKeyFor(String rawPath) =>
      displayInfoCoordinator.displayIdentityKeyFor(rawPath);

  Future<void> setManualMediaDisplayTitle(String identityKey, String? customTitle) =>
      displayInfoCoordinator.setManualMediaDisplayTitle(identityKey, customTitle);

  Future<String> readEngineProperty(String name) async {
    return await playerBackend.getEngineProperty(name) ?? '';
  }

  Future<String?> readSubtitleSelection() => _tracks.readSubtitleSelection();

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
        systemWatchAidsCoordinator.sleepTimerRunning || _shutdown.updating) {
      return null;
    }
    return playbackQueueCoordinator.buildCompletedEndState();
  }

  ValueListenable<PlaybackPreferences> get playbackPreferencesNotifier =>
      _playbackPreferences;

  ValueListenable<String?> get secondarySubtitleTrackIdNotifier =>
      _tracks.secondarySubtitleTrackIdNotifier;
  ValueListenable<List<MediaChapter>> get chaptersListenable => _chapters.chaptersListenable;
  ValueListenable<MediaChapter?> get activeChapterListenable => _chapters.activeChapterListenable;
  ValueListenable<ChapterSkipSuggestion?> get skipSuggestionListenable =>
      _chapters.skipSuggestionListenable;
  ValueListenable<HoldCompareState> get holdCompareListenable => _policy.comparison;
  ValueListenable<double> get subDelaySecondsListenable => _tracks.subDelaySecondsListenable;
  ValueListenable<double> get audioDelaySecondsListenable =>
      audioCoordinator.delaySecondsNotifier;
  ValueListenable<SleepTimerAction> get sleepTimerNotifier => systemWatchAidsCoordinator.sleepTimerNotifier;

  ValueListenable<VideoAspectPreset> get videoAspectPresetNotifier =>
      _stage.aspect;
  late final ValueListenable<ResolvedHwdecPolicy> hwdecPolicyNotifier =
      _policy.hwdecPolicyNotifier;

  bool get autoNextEnabled => systemWatchAidsCoordinator.sleepTimerNotifier.value == SleepTimerAction.off &&
      !systemWatchAidsCoordinator.sleepTimerRunning && !_shutdown.updating &&
      _playbackPreferences.value.autoPlayNextEpisode;

  Future<void> setSleepTimerAction(SleepTimerAction action) async {
    if (_disposed || _shutdown.updating) return;
    systemWatchAidsCoordinator.setSleepTimerAction(action);
  }

  /// Whether >1.0x playback stays unlocked while an enhancement slot is
  /// active. Persisted in `vela_settings.json`, defaults to locked.
  bool get allowSpeedWithEnhancement => _policy.allowSpeedWithEnhancement;
  bool get speedLocked => _policy.speedLocked;

  /// Loads UI preferences. Deliberately separate from [initialize] so the
  /// Plan B surface/VO startup order stays unchanged.
  Future<void> loadPlaybackUiSettings() async {
    final danmakuLoad = danmakuSessionCoordinator.loadPreferences();
    await _settingsStore.load();
    if (_disposed) return;
    _calibrateRuntimePreferences();
    _playbackPreferences.value = _settingsStore.playbackPreferences;
    _policy.loadSpeedPreference();
    await _policy.applyHwdecPolicyIfAvailable();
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
    _policy.loadSpeedPreference();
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
    await _policy.applyHwdecPolicyIfAvailable();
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
    _stage.pauseIfMinimized();
    final save = _settingsStore.setPlaybackPreferences(preferences);
    try {
      await _policy.applyHwdecPolicy();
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
    if (!_disposed && enabled) _chapters.updateSelection(_playbackState);
  }

  Future<void> setScreenshotIncludeSubtitles(bool include) =>
      _updatePlaybackPreference(
        (current) => current.copyWith(screenshotIncludeSubtitles: include),
      );

  Future<void> setSubtitleScale(double scale) => _tracks.setSubtitleScale(scale);

  Future<void> setSubtitleVerticalPos(int pos) => _tracks.setSubtitleVerticalPos(pos);

  Future<void> setAutoLoadSiblingFonts(bool enabled) =>
      _tracks.setAutoLoadSiblingFonts(enabled);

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

  Future<void> setVideoAspectPreset(VideoAspectPreset preset) =>
      _stage.setVideoAspectPreset(preset);

  Future<void> setAllowSpeedWithEnhancement(bool enabled) =>
      _policy.setAllowSpeedWithEnhancement(enabled);

  QualitySlotSpec get activeSlotSpec => enhancementCoordinator.activeSlotSpec;

  /// Computes smooth current playback position at display refresh rate.
  Duration get interpolatedPosition => _events.interpolatedPosition;

  /// [dismissEmptyStartup] defers native initialization for an empty shell.
  /// It returns true if it removed a startup overlay that was still visible.
  Future<void> initialize({
    List<String> startupArgs = const <String>[],
    bool Function()? dismissEmptyStartup,
  }) => _startup.initialize(
    startupArgs: startupArgs,
    dismissEmptyStartup: dismissEmptyStartup,
  );

  void dispatchForwardedLaunch(SingleInstanceLaunchPayload payload) =>
      _startup.dispatchForwardedLaunch(payload);

  Future<void> ensureBackendWarmedUp() => _startup.ensureBackendWarmedUp();

  Future<void> ensureHistoryLoaded() => _startup.ensureHistoryLoaded();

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
  Future<void> syncStageBounds(Rect logicalRect, double devicePixelRatio) =>
      _stage.syncStageBounds(logicalRect, devicePixelRatio);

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
    await _tracks.attachDroppedTracks(subtitlePaths, audioPaths, generation);
  }

  Future<void> openRecentEntry(RecentWatchEntry entry) =>
      playbackQueueCoordinator.openRecentEntry(entry);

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
    _stage.cancelReassert();
    _chapters.cancelRetry();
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

  Future<void> _openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
  }) async {
    if (_disposed || enhancementCoordinator.busy || _shutdown.updating || _shutdown.closing) {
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
      displayTitle: DisplayInfoCoordinator.openingTitle(item),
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
        _currentItem = item;
        _currentItemIsOpen = false;
        _events.publish(PlaybackState(
          status: PlaybackStatus.opening,
          currentUri: item.locator,
          rate: _playbackState.rate,
          volume: _playbackState.volume,
          isMuted: _playbackState.isMuted,
        ));
        notifyListeners();
        _chapters.reset();
        _tracks.resetSelection();
        _currentIdentity = item.episodeIdentity;
        displayInfoCoordinator.reset();
        initialDisplayKey = displayInfoCoordinator.prime(item.locator, identity: item.episodeIdentity);
        _statusMessage = '正在打开 ${DisplayInfoCoordinator.openingTitle(item)}…';

        identity = _resolveOpeningIdentity(item).then<MediaEpisodeIdentity?>(
          (value) => value, onError: (Object _) => null,
        );
        if (localQueue == null) {
          playlist = playbackQueueCoordinator.findLocalPlaylist(item, localProvider);
        }
        if (localProvider != null) {
          unawaited(_tracks.discoverOpeningSubtitles(localProvider, item.locator, generation));
        }
        danmakuSessionCoordinator.onMediaOpening();

        final host = playerBackend.surfaceHost;
        if (host is Win32PlanBSurfaceHost) {
          await _stage.reveal(generation);
        }
        if (!_isCurrentMediaSession(generation)) return;
        if (!_startup.initialized) await ensureBackendWarmedUp();
        if (!_isCurrentMediaSession(generation)) return;
        if (!_startup.initialized) throw StateError(_startup.initError ?? '播放器初始化失败');
        if (host is! Win32PlanBSurfaceHost) {
          await _stage.reveal(generation);
          if (!_isCurrentMediaSession(generation)) return;
        }

        final slot = recent != null ? enhancementCoordinator.resumeSlotFor(recent) : preferredSlot;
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

        _events.syncClock(Duration.zero, reset: true);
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
        await _tracks.resetEngineDelays(generation);
        if (!_isCurrentMediaSession(generation)) return;
        await _tracks.prepareSubtitlePresentation(item, generation);
        if (!_isCurrentMediaSession(generation)) return;
        await playerBackend.open(request);
        if (!_isCurrentMediaSession(generation)) return;
        final playbackError = _backendOpeningError;
        if (playbackError != null) throw StateError(playbackError);
        opened = true;
        _currentItemIsOpen = true;
        _maybeRunSleepTimer();
        unawaited(_chapters.load(generation, retryIfEmpty: true));
        _finishOpening();
        await _tracks.restoreSeriesTracks(generation);
        if (!_isCurrentMediaSession(generation)) return;

        if (host is Win32PlanBSurfaceHost) {
          await _stage.reassert(host, generation);
          if (!_isCurrentMediaSession(generation)) return;
        }

        if (!enhancementControlled) {
          await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
          if (!_isCurrentMediaSession(generation)) return;
        }
        _policy.enforceSpeedLock();
        await enhancementCoordinator.applyAfterOpen();
        if (_isCurrentMediaSession(generation)) _policy.enforceSpeedLock();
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
      unawaited(enhancementCoordinator.refreshRecommendation(telemetry));
      notifyListeners();
    } catch (_) {
      if (!_isCurrentMediaSession(generation)) return;
      final title = DisplayInfoCoordinator.openingTitle(item);
      pushToast('打开媒体失败', subtitle: title, kind: VelaToastKind.error);
      if (!_isCurrentMediaSession(generation)) return;
      if (!opened && identical(_currentItem, item)) {
        _stage.hide();
        _currentItem = null;
        _events.publish(const PlaybackState(status: PlaybackStatus.idle));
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

  void _onDisplayBackfill(MediaDisplayInfo info, String rawPath) {
    final id = displayInfoCoordinator.matchingSubjectId(info);
    if (id != null) playbackQueueCoordinator.confirmBangumiIdentity(id);
    if (info.source == DisplayTitleSource.bangumiMatched ||
        info.source == DisplayTitleSource.manualOverride) {
      unawaited(danmakuSessionCoordinator.retryWithDisplayInfo(info: info, rawPath: rawPath));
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
    _events.resetCompletion();
    _events.syncClock(Duration.zero);
    await playerBackend.seek(Duration.zero, exact: true);
    if (!_playbackState.isPlaying) {
      await playerBackend.play();
    }
    notifyListeners();
  }

  /// Returns to the opaque empty home state and hides Plan B `VideoHostWindow`.
  Future<void> closeCurrentMedia() => _returnHome(preserveQueue: false);

  Future<void> _returnHome({required bool preserveQueue}) {
    if (_disposed || _shutdown.updating) return Future<void>.value();
    systemWatchAidsCoordinator.onMediaClosed();
    unawaited(setSleepTimerAction(SleepTimerAction.off));
    _policy.cancelHoldCompareForMediaEnd();
    final generation = _advanceMediaSession();
    danmakuSessionCoordinator.onMediaClosing(generation);
    _chapters.reset();
    _tracks.resetDelay();
    _finishOpening();
    return _serializeMediaTransition(() => _closeCurrentMedia(generation, preserveQueue));
  }

  Future<void> _closeCurrentMedia(int generation, bool preserveQueue) async {
    if (!_isCurrentMediaSession(generation)) return;
    enhancementCoordinator.resetRangeRetry();
    _events.resetCompletion();
    playbackQueueCoordinator.resetInheritance();
    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    playbackQueueCoordinator.clearPendingInheritance();
    if (!_isCurrentMediaSession(generation)) return;
    if (_startup.initialized) {
      await playerBackend.stop();
      await _tracks.clearPresentation();
    }
    if (!_isCurrentMediaSession(generation)) return;
    _events.syncClock(Duration.zero, reset: true);
    await danmakuPipeline.clear();
    if (!_isCurrentMediaSession(generation)) return;
    await _stage.leavePip(generation);
    if (!_isCurrentMediaSession(generation)) return;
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
    await _stage.syncHome(generation);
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

  Future<void> jumpToChapter(int chapterIndex) =>
      _chapters.jumpToChapter(chapterIndex);

  Future<void> previousChapter() =>
      _chapters.previousChapter();

  Future<void> nextChapter() =>
      _chapters.nextChapter();

  Future<void> skipCurrentChapterSegment() =>
      _chapters.skipCurrentChapterSegment();

  void dismissCurrentSkipSuggestion() =>
      _chapters.dismissCurrentSkipSuggestion();

  void handleHoldCompareKeyDown() =>
      _policy.handleHoldCompareKeyDown();

  void handleHoldCompareKeyUp() =>
      _policy.handleHoldCompareKeyUp();

  void cancelHoldCompare() =>
      _policy.cancelHoldCompare();

  Future<void> adjustSubDelay(double deltaSeconds) =>
      _tracks.adjustSubDelay(deltaSeconds);

  Future<void> setSubDelay(double seconds) =>
      _tracks.setSubDelay(seconds);

  Future<void> resetSubDelay() =>
      _tracks.resetSubDelay();

  Future<void> adjustAudioDelay(double deltaSeconds) =>
      _tracks.adjustAudioDelay(deltaSeconds);

  Future<String?> captureScreenshot() {
    final generation = _mediaSessionGeneration;
    return systemWatchAidsCoordinator.captureScreenshot(
      includeSubtitles: _playbackPreferences.value.screenshotIncludeSubtitles,
      copyToClipboard: _playbackPreferences.value.screenshotCopyToClipboard,
      isCurrent: () => _hasCurrentMedia(generation),
      serialize: _serializeMediaTransition,
    );
  }

  Future<void> cycleQualitySlot() =>
      _policy.cycleQualitySlot();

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

  Future<void> cycleAudioTrack() =>
      _tracks.cycleAudioTrack();

  Future<void> cycleSubtitleTrack() =>
      _tracks.cycleSubtitleTrack();

  Future<void> setSecondarySubtitleTrack(String? trackId) =>
      _tracks.setSecondarySubtitleTrack(trackId);

  Future<void> togglePlayPause() => playerBackend.togglePlayPause();

  Future<void> seekTo(Duration pos, {bool exact = false}) async {
    playbackQueueCoordinator.markManualSeek();
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.markPlaybackSeek();
    _events.syncClock(pos);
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
      _policy.announceSpeedLock();
    }
    await audioCoordinator.setPlaybackRate(clamped);
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.setPlaybackRate(clamped);
    _events.syncClock(interpolatedPosition, rate: clamped);
  }

  Future<void> setVolume(double volume) => audioCoordinator.setVolume(volume);

  Future<void> toggleMute() => audioCoordinator.toggleMute();

  Future<void> selectTrack(TrackType type, String id) =>
      _tracks.selectTrack(type, id);

  Future<void> toggleFullscreen() =>
      _stage.toggleFullscreen();

  Future<void> togglePictureInPicture() =>
      _stage.togglePictureInPicture();

  Future<void> beginWindowDrag() =>
      _stage.beginWindowDrag();

  Future<void> minimizeWindow() =>
      _stage.minimizeWindow();

  Future<void> toggleMaximizeWindow() =>
      _stage.toggleMaximizeWindow();

  Future<void> closeWindow() =>
      _shutdown.closeWindow();

  void _maybeRunSleepTimer() {
    if (_playbackState.status != PlaybackStatus.completed) return;
    final generation = _mediaSessionGeneration;
    systemWatchAidsCoordinator.onMediaCompleted(
      persistProgress: () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      canStart: () => !_shutdown.closing && !_shutdown.updating &&
          _hasCurrentMedia(generation) &&
          _playbackState.status == PlaybackStatus.completed &&
          _playbackState.currentUri == _backendOpeningUri,
      canFinish: () => !_shutdown.closing,
      releasePlayback: _shutdown.releaseForSleep,
      quitApp: _onRequestAppExit ?? closeWindow,
    );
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

  String get displayDiagnostics => _events.displayDiagnostics;

  String formatDiagnosticsReport(double uiFps) => _events.formatDiagnosticsReport(
    uiFps,
    dataDirDisplay: dataDirDisplay,
    nativeWid: nativeWid,
    downloadSource: _settingsStore.downloadSourceDiagnostics,
    thumbnailDiagnostics: readThumbnailDiagnostics?.call(),
  );

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _events.dispose();
    _shutdown.dispose();
    drainHomeCoverJobsBeforeShutdown = null;
    _tracks.dispose();
    _playbackPreferences.dispose();
    _toast.dispose();
    displayInfoCoordinator.dispose();
    _openingMediaNotifier.dispose();
    super.dispose();
  }
}

/// Convenience helper for building production Windows controller dependencies.
VelaPlayerController createDesktopVelaController(
  VelaRuntimeConfig config, {
  AppSettingsStore? settingsStore,
  StartupBatchScheduler? scheduleStartupBatch,
}) {
  late final VelaPlayerController controller;
  final defaults = DesktopPlayerFactory.createDefault(
    config,
    settingsStore: settingsStore,
    onInstallActivated: () => controller.enhancementCoordinator.refreshAfterManagedInstall(),
    onBeforeUninstall: () => controller.enhancementCoordinator.prepareForManagedUninstall(),
  );
  controller = VelaPlayerController(
    runtimeConfig: config,
    playerBackend: defaults.backend,
    qualityEngine: defaults.quality,
    danmakuPipeline: defaults.danmaku,
    danmakuBlockRuleStore: defaults.blockRuleStore,
    mediaProvider: defaults.media,
    identityResolver: defaults.media,
    historyStore: defaults.history,
    settingsStore: defaults.settings,
    scheduleStartupBatch: scheduleStartupBatch,
    danmakuBindingCache: defaults.bindingCache,
    droppedFilesStream: defaults.surfaceHost.droppedFilesStream,
    bangumiSearchClient: defaults.search,
    enhancementService: defaults.enhancement,
    enhancementInstaller: defaults.installer,
  );
  return controller;
}
