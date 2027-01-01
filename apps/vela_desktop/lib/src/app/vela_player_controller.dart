import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'danmaku_session/index.dart'
    show DanmakuBlockRuleStore, DanmakuSessionCoordinator, DanmakuStrokeStyle, DanmuAnimeSearchResult, DanmuEpisodeInfo, VelaDanmakuPipeline;
import '../media/bangumi/index.dart';
import 'stream_play/index.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../storage/index.dart';
import 'danmaku_session/search_index.dart' show VelaToastKind;
import '../update/index.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'desktop_library.dart';
import 'display_info_coordinator.dart';
import 'multi_source_playback_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'playback_orchestrator/sleep_recovery.dart';
import 'series_preference_coordinator.dart';
import 'stream_controller_actions.dart';
import 'system_watch_aids_coordinator.dart';

import 'chapter_coordinator.dart';
import 'desktop_player_factory.dart';
import 'playback_event_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'playback_session.dart';
import 'player_shutdown_coordinator.dart';
import 'player_startup_coordinator.dart';
import 'track_presentation_coordinator.dart';
import 'workspace_library_coordinator.dart';

export 'enhancement_coordinator.dart'
    show shouldAnnounceExperimentalResumeFallback, shouldAnnounceUnknownResumeFallback;
export 'multi_source_playback_coordinator.dart'
    show MultiSourcePlaybackOutcome, MultiSourcePlaybackResult, MultiSourceSessionSnapshot;
export 'player_startup_coordinator.dart' show MediaOpeningState;
export 'workspace_library_coordinator.dart'
    show EpisodePlaybackPlan, RemoteAdapterFactory, WorkspaceScanSummary;

const kVelaTestBridgeEnabled = bool.fromEnvironment('VELA_TEST_BRIDGE');

/// Top-level application coordinator sitting strictly on top of `vela_core`
/// contracts. Keeps all widgets free of `MethodChannel`, `HWND`, or `libmpv`.
class VelaPlayerController extends ChangeNotifier with StreamControllerActions {
  static SleepRecovery<VelaPlayerController> createSleepRecovery(
    VelaRuntimeConfig config, {
    AppSettingsStore? settingsStore, StartupBatchScheduler? scheduleStartupBatch,
    VelaPlayerController Function()? create,
  }) => DesktopPlayerFactory.createSleepRecovery<VelaPlayerController>(
    create: create ?? () => createDesktopVelaController(
      config, settingsStore: settingsStore, scheduleStartupBatch: scheduleStartupBatch),
    watchAids: (player) => player.systemWatchAidsCoordinator,
  );

  VelaPlayerController({
    required this.runtimeConfig,
    required this.playerBackend,
    required QualityProfileEngine qualityEngine,
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this.identityResolver,
    required LocalWatchHistoryStore historyStore,
    this.library,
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
    LibraryCatalogRepository? catalogRepository,
    CredentialStore? credentialStore,
    VelaDataDir? dataDir,
    RecentThumbCache? thumbCache,
    LocalLibraryScanner? localScanner,
    HeroBackdropBuilder? heroBackdropBuilder,
    RemoteAdapterFactory? remoteAdapterFactory,
    ExternalSubtitleMountCallback? externalSubtitleMount,
    int Function()? watchElapsedMs,
    DateTime Function()? nowUtc,
    StreamPartitionBinding? streamPartitionBinding,
    StreamRuleHttpClient? streamHttpClient,
    StreamPlayLeaseFactory? streamLeaseFactory,
    StreamTransport? streamTransport,
    StreamAddressPolicy streamAddressPolicy = const StreamAddressPolicy.desktop(),
    StreamOpenBudgetConfig streamBudgetConfig = const StreamOpenBudgetConfig(),
    DateTime Function()? streamClock,
    StreamIdentityResolver? streamIdentityResolver,
    StreamWebViewSniffer? streamWebViewSniffer,
  }) : enableLocalFontProbe = enableLocalFontProbe ??
           !(kDebugMode && Platform.environment.containsKey('FLUTTER_TEST')),
       _settingsStore = settingsStore ?? AppSettingsStore(persistToDisk: false) {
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
        generation: _session.generation,
        item: _session.currentItem,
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
    _session = PlaybackSession(
      library: library,
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      mediaProvider: mediaProvider,
      identityResolver: identityResolver,
      audioCoordinator: _audioCoordinator,
      systemWatchAidsCoordinator: systemWatchAidsCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      settings: _settingsStore,
      playbackPreferences: _playbackPreferences,
      historyStore: historyStore,
      danmakuPipeline: danmakuPipeline,
      danmakuBindingCache: danmakuBindingCache,
      danmakuAutoLoad: danmakuAutoLoad,
      danmakuBlockRuleStore: danmakuBlockRuleStore,
      bangumiSearchClient: bangumiSearchClient,
      titleMatcher: titleMatcher,
      enableLocalFontProbe: this.enableLocalFontProbe,
      droppedFiles: _droppedFilesStream,
      notifyListeners: notifyListeners,
      pushToast: pushToast,
      dismissToast: dismissToast,
      seekTo: seekTo,
      readEngineProperty: readEngineProperty,
      updatePlaybackPreference: _updatePlaybackPreference,
      setStatus: (message) => _statusMessage = message,
      startupService: startupService,
      scheduleStartupBatch: scheduleStartupBatch,
      calibrateRuntimePreferences: _calibrateRuntimePreferences,
      onRequestAppExit: _onRequestAppExit,
      readDrain: () => kVelaTestBridgeEnabled
          ? _qaDrain()
          : drainHomeCoverJobsBeforeShutdown,
      catalogRepository: catalogRepository,
      credentialStore: credentialStore,
      dataDir: dataDir,
      thumbCache: thumbCache,
      localScanner: localScanner,
      heroBackdropBuilder: heroBackdropBuilder,
      remoteAdapterFactory: remoteAdapterFactory,
      externalSubtitleMount: externalSubtitleMount,
      watchElapsedMs: watchElapsedMs,
      nowUtc: nowUtc,
      streamPartitionBinding: streamPartitionBinding,
      streamHttpClient: streamHttpClient,
      streamLeaseFactory: streamLeaseFactory,
      streamTransport: streamTransport,
      streamAddressPolicy: streamAddressPolicy,
      streamBudgetConfig: streamBudgetConfig,
      streamClock: streamClock,
      streamIdentityResolver: streamIdentityResolver,
      streamWebViewSniffer: streamWebViewSniffer,
    );
    displayInfoCoordinator = _session.displayInfoCoordinator;
    playbackQueueCoordinator = _session.playbackQueueCoordinator;
    danmakuSessionCoordinator = _session.danmakuSessionCoordinator;
  }

  WorkspaceLibraryCoordinator get workspaceLibrary => _session.workspaceLibraryCoordinator;
  SeriesPreferenceCoordinator get seriesPreference => _session.seriesPreferenceCoordinator;
  OfflineSession? get offlineSession => _session.sourceChapters.session;
  MultiSourcePlaybackCoordinator get multiSourcePlayback => _session.multiSourcePlaybackCoordinator;

  final DesktopLibrary? library;

  @visibleForTesting
  Future<void> shutdownForUpdate() => _shutdown.shutdownPlaybackForUpdate();

  late final PlaybackSession _session;
  @override
  PlaybackSession get streamPlaybackSession => _session;
  EnhancementPlaybackPolicy get _policy => _session.policy;
  PlaybackStageCoordinator get _stage => _session.stage;
  ChapterCoordinator get _chapters => _session.chapters;
  TrackPresentationCoordinator get _tracks => _session.tracks;
  PlaybackEventCoordinator get _events => _session.events;
  PlayerStartupCoordinator get _startup => _session.startup;
  PlayerShutdownCoordinator get _shutdown => _session.shutdown;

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
  AppSettingsStore get settingsStore => _settingsStore;
  Future<void> setOsdSubtitleOcclusion({required bool visible, required int occludedHeightPx}) => _tracks.setOsdSubtitleOcclusion(visible: visible, occludedHeightPx: occludedHeightPx, generation: _session.generation);
  late final AudioCoordinator _audioCoordinator;
  AudioCoordinator get audioCoordinator => _audioCoordinator;
  final Future<void> Function()? _onRequestAppExit;

  /// The home shelf can finish releasing its active decoder before shutdown.
  AsyncCallback? drainHomeCoverJobsBeforeShutdown;

  // Keep the shelf's replaceable drain and the QA listener independent.
  // No per-controller QA field in normal AOT builds.
  static final _qaShutdown = Expando<AsyncCallback>();
  int get qaPlaybackGeneration => _session.generation;
  void attachQaShutdown(AsyncCallback close) {
    if (kVelaTestBridgeEnabled) _qaShutdown[this] = close;
  }

  AsyncCallback? _qaDrain() {
    final close = _qaShutdown[this];
    final covers = drainHomeCoverJobsBeforeShutdown;
    if (close == null) return covers;
    return () async {
      await Future.wait([close(), if (covers != null) covers()]);
    };
  }

  String Function()? readThumbnailDiagnostics;

  VelaSelfUpdateController get selfUpdate => _shutdown.selfUpdate;
  final Stream<List<String>>? _droppedFilesStream;

  late final EnhancementCoordinator _enhancementCoordinator;

  EnhancementCoordinator get enhancementCoordinator => _enhancementCoordinator;

  ValueListenable<MediaOpeningState> get openingMediaNotifier => _session.openingMediaNotifier;

  PlaybackState get _playbackState => _events.playback;
  bool get _mediaVisible => _stage.mediaVisible;

  final _playbackPreferences = ValueNotifier(PlaybackPreferences.defaults);
  String _statusMessage = '正在初始化 Plan B 引擎…';
  final _toast = ValueNotifier<VelaToastMessage?>(null);
  int _toastSequence = 0;
  bool _disposed = false;

  bool get isDisposed => _disposed;
  bool get initialized => _startup.initialized;
  bool get busy => _session.busy;
  bool get mediaVisible => _mediaVisible;

  SidecarLifecycle? get sidecarLifecycle => danmakuSessionCoordinator.sidecarLifecycle;
  String get danmakuSidecarError => danmakuSessionCoordinator.danmakuSidecarError;
  bool get danmakuVisible => danmakuSessionCoordinator.danmakuVisible;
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
  MediaItem? get currentItem => _session.currentItem;
  MediaEpisodeIdentity? get currentIdentity => _session.currentIdentity;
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
    if (!_session.isOpen || !_mediaVisible ||
        openingMediaNotifier.value.isOpening ||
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
      await danmakuSessionCoordinator.reloadAfterProfileImport();
    } catch (_) {}
    try {
      await enhancementCoordinator.reloadPreferences();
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
  Future<void> ensureBackendWarmedUp() => _startup.ensureBackendWarmedUp(idle: true);
  Future<void> ensureHistoryLoaded() => _startup.ensureHistoryLoaded();
  bool get webViewPrewarmAllowed => !_disposed && !kVelaTestBridgeEnabled;
  Future<void> prewarmWebView([Future<void>? cancelled]) =>
      webViewPrewarmAllowed
          ? _startup.prewarmWebView(_session.streamWebViewSniffer.prewarm, cancelled)
          : Future<void>.value();

  void pushToast(
    String title, {
    String? subtitle,
    VelaToastKind kind = VelaToastKind.info,
    Duration duration = const Duration(milliseconds: 2800),
    String? actionLabel,
    VoidCallback? onAction,
    List<({String label, VoidCallback onPressed})> actions = const [],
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
      actions: actions,
    );
  }

  void dismissToast([String? title]) {
    if (_disposed) return;
    final current = _toast.value;
    if (current == null) return;
    if (title != null && current.title != title) return;
    _toast.value = null;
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
  Future<void> pickAndOpenLocalVideo() => _session.pickAndOpenLocalVideo();

  Future<void> handleDroppedPaths(List<String> rawPaths) =>
      playbackQueueCoordinator.handleDroppedPaths(rawPaths);

  Future<void> saveSeriesPreference(String id, SeriesPreference? pref) =>
      seriesPreference.saveSeriesPreference(id, pref);
  Future<IdentityOverride> mergeSeries({required String fromId, required String toId}) =>
      workspaceLibrary.mergeSeries(fromSeriesId: fromId, toSeriesId: toId);
  Future<void> revertIdentityOverride(String overrideId) =>
      workspaceLibrary.revertIdentityOverride(overrideId);

  /// Replays the current episode without tearing down the Plan B host: seek
  /// back to zero, then resume only when the engine is no longer playing.
  Future<void> replayCurrentMedia() => _session.replayCurrentMedia();

  /// Returns to the opaque empty home state and hides Plan B `VideoHostWindow`.
  Future<void> closeCurrentMedia() => _session.closeMedia();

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
    final generation = _session.generation;
    return systemWatchAidsCoordinator.captureScreenshot(
      includeSubtitles: _playbackPreferences.value.screenshotIncludeSubtitles,
      copyToClipboard: _playbackPreferences.value.screenshotCopyToClipboard,
      isCurrent: () => _session.hasCurrentMedia(generation),
      serialize: _session.enqueue,
    );
  }

  Future<void> cycleQualitySlot() =>
      _policy.cycleQualitySlot();

  Future<void> stepFrame({required bool forward}) {
    final generation = _session.generation;
    return _session.enqueue(() async {
      if (_session.hasCurrentMedia(generation)) {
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
    multiSourcePlayback.markSeekDiscontinuity();
    final pipeline = danmakuPipeline;
    final repaint = pipeline is VelaDanmakuPipeline ? pipeline.markPlaybackSeek : null;
    repaint?.call();
    _policy.resetDropWindow();
    await _events.seek(pos, exact: exact, onPausedRollback: repaint);
  }

  Future<void> seekBy(Duration delta) =>
      seekTo(_events.seekBase + delta);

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
    _session.dispose();
    drainHomeCoverJobsBeforeShutdown = null;
    _playbackPreferences.dispose();
    _toast.dispose();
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
    library: defaults.library,
    historyStore: defaults.history,
    settingsStore: defaults.settings,
    scheduleStartupBatch: scheduleStartupBatch,
    danmakuBindingCache: defaults.bindingCache,
    droppedFilesStream: defaults.surfaceHost.droppedFilesStream,
    bangumiSearchClient: defaults.search,
    enhancementService: defaults.enhancement,
    enhancementInstaller: defaults.installer,
    credentialStore: defaults.credentialStore,
    thumbCache: defaults.thumbCache,
  );
  return controller;
}
