import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../media/local_file_media_source_provider.dart';
import '../media/local_library/hero_backdrop_builder.dart';
import '../media/local_library/local_library_scanner.dart';
import '../media/recent_thumb_cache.dart';
import '../media/remote/auth/playback_auth_session.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../startup/local_startup_service.dart';
import '../storage/credentials/credential_store.dart';
import '../ui/vela_toast.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'chapter_coordinator.dart';
import 'danmaku_session_coordinator.dart';
import 'desktop_library.dart';
import 'display_info_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'identity_evidence_sink.dart';
import 'multi_source_playback_coordinator.dart';
import 'playback_event_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'player_shutdown_coordinator.dart';
import 'player_startup_coordinator.dart';
import 'series_preference_coordinator.dart';
import 'system_watch_aids_coordinator.dart';
import 'track_presentation_coordinator.dart';
import 'workspace_library_coordinator.dart';

Future<MediaEpisodeIdentity?> _identifyLocalMedia(String path) =>
    Isolate.run(() => LocalFileMediaSourceProvider.resolveLocalFileIdentity(path));

typedef _OpeningWork = ({
  Future<MediaEpisodeIdentity?> identity,
  Future<List<String>>? playlist,
  String? initialDisplayKey,
});

typedef _MultiSourceOpenContext = ({
  PlaybackQueue queue,
  bool Function() isCurrentOperation,
  MediaOpenRequest preResolvedRequest,
  LogicalEpisodeKey logicalEpisode,
  SourceItemRef sourceRef,
  int startPositionMs,
  void Function(int generation) onGenerationAssigned,
  SeriesPreference? preloadedPreference,
  bool suppressFailureUi,
});

/// Single owner of the media fence, backend transitions and episode evidence.
/// Coordinators get read-only snapshots or narrow event/command callbacks.
class PlaybackSession {
  PlaybackSession({
    required this.playerBackend,
    required this.mediaProvider,
    required this.identityResolver,
    required this.audioCoordinator,
    required this.enhancementCoordinator,
    required this.systemWatchAidsCoordinator,
    required this._playbackPreferences,
    required this.notifyListeners,
    required this.pushToast,
    required this.setStatus,
    required this._onRequestAppExit,
    required VelaRuntimeConfig runtimeConfig,
    required AppSettingsStore settings,
    required LocalWatchHistoryStore historyStore,
    this.library,
    required DanmakuPipeline danmakuPipeline,
    required bool enableLocalFontProbe,
    required Stream<List<String>>? droppedFiles,
    required Future<void> Function(Duration, {bool exact}) seekTo,
    required Future<String> Function(String) readEngineProperty,
    required Future<void> Function(PlaybackPreferences Function(PlaybackPreferences))
        updatePlaybackPreference,
    required VoidCallback calibrateRuntimePreferences,
    required AsyncCallback? Function() readDrain,
    SingleInstanceStartupService? startupService,
    StartupBatchScheduler? scheduleStartupBatch,
    BangumiSearchClient? bangumiSearchClient,
    BangumiTitleMatcher? titleMatcher,
    DanmakuBindingCacheStore? danmakuBindingCache,
    DanmakuAutoLoadCoordinator? danmakuAutoLoad,
    DanmakuBlockRuleStore? danmakuBlockRuleStore,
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
  }) {
    workspaceLibraryCoordinator = WorkspaceLibraryCoordinator(
      library: library,
      catalogRepository: catalogRepository,
      credentialStore: credentialStore,
      dataDir: dataDir,
      thumbCache: thumbCache,
      localScanner: localScanner,
      heroBackdropBuilder: heroBackdropBuilder,
      remoteAdapterFactory: remoteAdapterFactory,
      nowUtc: nowUtc,
      onSeriesPreferenceUpdated: (seriesId) =>
          seriesPreferenceCoordinator.refreshIfActive(seriesId),
    );
    displayInfoCoordinator = DisplayInfoCoordinator(
      historyStore: historyStore,
      searchClient: bangumiSearchClient,
      titleMatcher: titleMatcher,
      readMedia: () => (item: _activeEvidence?.item, identity: _activeEvidence?.identity),
      readGeneration: () => _generation,
      submitDisplay: (token, info, path) => _evidence?.backfill(token, info, path),
      correctSubject: (token, id) => _evidence?.correct(token, id),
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
        generation: _generation,
        item: _currentItem,
        identity: _currentIdentity,
        playback: _playbackState,
        visible: _mediaVisible,
        open: _currentItemIsOpen,
      ),
      hasCurrentMedia: hasCurrentMedia,
      openMedia: _openMediaItem,
      openLogicalEpisode: (episode, {required showToast, required automatic}) async {
        await multiSourcePlaybackCoordinator.openLogicalEpisode(
          episode, showToast: showToast, automatic: automatic,
        );
      },
      isOpeningBlocked: () => _disposed || shutdown.updating ||
          shutdown.closing || enhancementCoordinator.busy,
      pendingManualSwitch: () => enhancementCoordinator.pendingManualSwitch,
      allowDeferredAutoNext: () => _playbackPreferences.value.autoPlayNextEpisode &&
          systemWatchAidsCoordinator.sleepTimerNotifier.value == SleepTimerAction.off &&
          !systemWatchAidsCoordinator.sleepTimerRunning,
      attachDroppedFiles: _attachDroppedFiles,
      autoResume: () => _playbackPreferences.value.autoResumeLastPosition,
      seekToInheritedPosition: (position) {
        policy.resetDropWindow();
        multiSourcePlaybackCoordinator.markSeekDiscontinuity();
        return playerBackend.seek(position, exact: true);
      },
      restoreInheritedSlot: (entry, generation) =>
          enhancementCoordinator.restoreInheritedSlot(entry, generation),
      readPersistableSlot: () => enhancementCoordinator.activeSlotSpec.customSlotId == null
          ? enhancementCoordinator.activeSlot : 0,
      skipNonMainFeatureOnAutoNext: () =>
          _playbackPreferences.value.skipNonMainFeatureOnAutoNext,
      // The outgoing item owns admission. Its queue may already have been
      // cleared on close and its tracker may have retired on a switch.
      shouldPersistWatchProgress: () => !_currentItemIsLibrary ||
          multiSourcePlaybackCoordinator.isCurrentWatchEligible,
      onChanged: notifyListeners,
    );
    policy = EnhancementPlaybackPolicy(
      enhancement: enhancementCoordinator,
      playerBackend: playerBackend,
      audioCoordinator: audioCoordinator,
      settings: settings,
      preferences: _playbackPreferences,
      readPlayback: () => _playbackState,
      blocked: () => busy,
      hasCurrentMedia: hasCurrentMedia,
      minimized: () => stage.windowState.isMinimized,
      readGeneration: () => _generation,
      serialize: enqueue,
      notifyListeners: notifyListeners,
      pushToast: pushToast,
    );
    stage = PlaybackStageCoordinator(
      playerBackend: playerBackend,
      isDisposed: () => _disposed,
      isInitialized: () => startup.initialized,
      isCurrent: isCurrent,
      readGeneration: () => _generation,
      readPlayback: () => _playbackState,
      preferences: _playbackPreferences,
      notifyListeners: notifyListeners,
      cancelHoldCompare: policy.cancelHoldCompare,
      saveBounds: () {
        if (!shutdown.closing) systemWatchAidsCoordinator.scheduleWindowBoundsSave();
      },
      closeWindow: () => shutdown.closeWindow(),
    );
    chapters = ChapterCoordinator(
      playerBackend: playerBackend,
      readGeneration: () => _generation,
      hasCurrentMedia: hasCurrentMedia,
      serialize: enqueue,
      preferences: _playbackPreferences,
      pushToast: pushToast,
      readPlayback: () => _playbackState,
      readOpeningUri: () => _backendOpeningUri,
      seekTo: seekTo,
    );
    tracks = TrackPresentationCoordinator(
      playerBackend: playerBackend,
      readGeneration: () => _generation,
      hasCurrentMedia: hasCurrentMedia,
      serialize: enqueue,
      preferences: _playbackPreferences,
      pushToast: pushToast,
      enableLocalFontProbe: enableLocalFontProbe,
      settings: settings,
      audioCoordinator: audioCoordinator,
      isDisposed: () => _disposed,
      isInitialized: () => startup.initialized,
      isCurrent: isCurrent,
      isOpen: () => _currentItemIsOpen,
      readItem: () => _currentItem,
      readPlayback: () => _playbackState,
      readOpeningGeneration: () => _backendOpeningGeneration,
      openingFailed: () => _backendOpeningError != null,
      updatePreference: updatePlaybackPreference,
      readEngineProperty: readEngineProperty,
    );
    events = PlaybackEventCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      audioCoordinator: audioCoordinator,
      systemWatchAidsCoordinator: systemWatchAidsCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      policy: policy,
      readDanmaku: () => danmakuSessionCoordinator,
      playbackQueueCoordinator: playbackQueueCoordinator,
      chapters: chapters,
      tracks: tracks,
      stage: stage,
      droppedFiles: droppedFiles,
      handleDroppedPaths: playbackQueueCoordinator.handleDroppedPaths,
      notifyListeners: notifyListeners,
      maybeRunSleepTimer: _maybeRunSleepTimer,
      readSession: () => (
        generation: _generation,
        openingGeneration: _backendOpeningGeneration,
        uri: _backendOpeningUri,
        open: _currentItemIsOpen,
      ),
      onOpeningSample: _onOpeningSample,
      onPlaybackStateSample: (generation, state) =>
          unawaited(multiSourcePlaybackCoordinator.onPlaybackState(generation, state)),
    );
    danmakuSessionCoordinator = DanmakuSessionCoordinator(
      danmakuPipeline: danmakuPipeline,
      rememberMatchedPoster: (item, url) {
        final entry = historyStore.findByLocator(item.locator);
        if (entry != null && historyStore.findManualBangumiBindingForEntry(entry) == null) {
          workspaceLibraryCoordinator.thumbCache.rememberMatchedPoster(entry, url);
        }
      },
      mediaProvider: mediaProvider,
      readSession: () => (
        generation: _generation,
        item: _activeEvidence?.item,
        identity: _activeEvidence?.identity,
        playback: _playbackState,
        visible: _mediaVisible,
      ),
      readDisplayInfo: displayInfoCoordinator.infoForItem,
      readInterpolatedPosition: () => events.interpolatedPosition,
      seekTo: seekTo,
      publishToast: pushToast,
      publishActionToast: (
        title, {
        subtitle,
        kind = VelaToastKind.info,
        required actionLabel,
        required onAction,
      }) => pushToast(
        title,
        subtitle: subtitle,
        kind: kind,
        actionLabel: actionLabel,
        onAction: onAction,
      ),
      onChanged: notifyListeners,
      persistToDisk: settings.persistToDisk,
      bindingCache: danmakuBindingCache,
      autoLoad: danmakuAutoLoad,
      blockRuleStore: danmakuBlockRuleStore,
    );
    seriesPreferenceCoordinator = SeriesPreferenceCoordinator(
      workspaceLibrary: workspaceLibraryCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      danmakuCoordinator: danmakuSessionCoordinator,
      trackCoordinator: tracks,
      readGeneration: () => _generation,
      isCurrent: isCurrent,
    );
    multiSourcePlaybackCoordinator = MultiSourcePlaybackCoordinator(
      workspaceLibrary: workspaceLibraryCoordinator,
      preferences: () => _playbackPreferences.value,
      chapters: () => chapters.chaptersListenable.value,
      playerBackend: playerBackend,
      openWithContext: _openMediaItemWithContext,
      closeCurrentSession: closeMedia,
      pushToast: pushToast,
      localMediaProvider: mediaProvider is LocalFileMediaSourceProvider
          ? mediaProvider as LocalFileMediaSourceProvider
          : null,
      externalSubtitleMount: externalSubtitleMount,
      elapsedMs: watchElapsedMs,
      nowUtc: nowUtc,
    );
    startup = PlayerStartupCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      audioCoordinator: audioCoordinator,
      enhancementCoordinator: enhancementCoordinator,
      policy: policy,
      stage: stage,
      danmaku: danmakuSessionCoordinator,
      events: events,
      settings: settings,
      preferences: _playbackPreferences,
      opening: _openingMediaNotifier,
      publishOpening: (state) => _openingMediaNotifier.value = state,
      loadHistory: library?.ready ?? historyStore.load,
      enqueue: (paths) => playbackQueueCoordinator.enqueueLocalPaths(paths, expandFolders: true),
      shuttingDown: () => shutdown.updating || shutdown.closing,
      notifyListeners: notifyListeners,
      calibrate: calibrateRuntimePreferences,
      setStatus: setStatus,
      startupService: startupService,
      scheduleStartupBatch: scheduleStartupBatch,
    );
    shutdown = PlayerShutdownCoordinator(
      playerBackend: playerBackend,
      runtimeConfig: runtimeConfig,
      settings: settings,
      audioCoordinator: audioCoordinator,
      systemWatchAidsCoordinator: systemWatchAidsCoordinator,
      danmakuSessionCoordinator: danmakuSessionCoordinator,
      playbackQueueCoordinator: playbackQueueCoordinator,
      enhancement: enhancementCoordinator,
      policy: policy,
      stage: stage,
      chapters: chapters,
      startup: startup,
      readTransition: () => _mediaTransition,
      advance: _advanceMediaSession,
      finishOpening: _finishOpening,
      markClosed: () => _currentItemIsOpen = false,
      busy: () => busy,
      readDrain: readDrain,
      onBeforeLibraryClose: () =>
          multiSourcePlaybackCoordinator.finishActiveSession(flushRemote: true),
      closeLibrary: () async {
        await workspaceLibraryCoordinator.dispose();
        if (library != null) await library!.close();
      },
    );
  }

  late final WorkspaceLibraryCoordinator workspaceLibraryCoordinator;
  late final SeriesPreferenceCoordinator seriesPreferenceCoordinator;
  late final MultiSourcePlaybackCoordinator multiSourcePlaybackCoordinator;

  late final EnhancementPlaybackPolicy policy;
  late final PlaybackStageCoordinator stage;
  late final ChapterCoordinator chapters;
  late final TrackPresentationCoordinator tracks;
  late final PlaybackEventCoordinator events;
  late final PlayerStartupCoordinator startup;
  final DesktopLibrary? library;
  late final PlayerShutdownCoordinator shutdown;

  late final PlaybackQueueCoordinator playbackQueueCoordinator;
  late final DisplayInfoCoordinator displayInfoCoordinator;
  late final DanmakuSessionCoordinator danmakuSessionCoordinator;

  final PlayerBackend playerBackend;
  final MediaSourceProvider mediaProvider;
  final MediaIdentityResolver identityResolver;
  final AudioCoordinator audioCoordinator;
  final EnhancementCoordinator enhancementCoordinator;
  final SystemWatchAidsCoordinator systemWatchAidsCoordinator;
  final ValueNotifier<PlaybackPreferences> _playbackPreferences;
  final VoidCallback notifyListeners;
  final void Function(
    String, {
    String? subtitle,
    VelaToastKind kind,
    Duration duration,
    String? actionLabel,
    VoidCallback? onAction,
    List<({String label, VoidCallback onPressed})> actions,
  }) pushToast;
  final void Function(String) setStatus;
  final AsyncCallback? _onRequestAppExit;
  bool _disposed = false;

  /// Monotonic media-session fence. Bumped by `openMediaItem` and
  /// `closeMedia` and at shutdown. Async enhancement probes compare their captured
  /// token so a late range read can never write into a newer session.
  int _generation = 0;
  Future<void>? _mediaTransition;
  Completer<void>? _cancelMetadata;
  int? _backendOpeningGeneration;
  String? _backendOpeningUri;
  String? _backendOpeningError;
  Duration _backendStartPosition = Duration.zero;
  bool _currentItemIsOpen = false;
  bool _currentItemIsLibrary = false;
  final ValueNotifier<MediaOpeningState> _openingMediaNotifier =
      ValueNotifier<MediaOpeningState>(const MediaOpeningState());

  ValueListenable<MediaOpeningState> get openingMediaNotifier =>
      _openingMediaNotifier;

  PlaybackState get _playbackState => events.playback;
  bool get _mediaVisible => stage.mediaVisible;
  MediaItem? get _currentItem => _evidence?.item;
  IdentityEvidenceSink? _evidence;
  MediaEpisodeIdentity? get _currentIdentity => _evidence?.identity;

  // An admitted replacement immediately fences the previous media. Keep its
  // last snapshot for history, but never offer it to new binding requests.
  IdentityEvidenceSink? get _activeEvidence =>
      _evidence?.generation == _generation ? _evidence : null;

  bool get busy => enhancementCoordinator.busy || _openingMediaNotifier.value.isOpening;
  MediaItem? get currentItem => _currentItem;
  MediaEpisodeIdentity? get currentIdentity => _currentIdentity;
  int get generation => _generation;
  bool get isOpen => _currentItemIsOpen && _backendOpeningGeneration == _generation;

  /// Opens a video via native OS file picker.
  Future<void> pickAndOpenLocalVideo() async {
    if (_disposed || enhancementCoordinator.busy) return;
    final provider = mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      final generation = _generation;
      final path = await provider.pickLocalVideoPath();
      if (path != null && isCurrent(generation)) {
        await openMediaItem(provider.createLocalPlaybackItem(path));
      }
    }
  }

  Future<void> _attachDroppedFiles(
    List<String> danmakuPaths,
    List<String> subtitlePaths,
    List<String> audioPaths,
    int generation,
  ) async {
    await danmakuSessionCoordinator.attachLocalFiles(danmakuPaths, generation);
    await tracks.attachDroppedTracks(subtitlePaths, audioPaths, generation);
  }

  bool isCurrent(int generation) =>
      !_disposed && generation == _generation;

  int _advanceMediaSession() {
    final generation = ++_generation;
    _cancelMetadata?.complete();
    _cancelMetadata = null;
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) backend.cancelPendingOpen();
    stage.cancelReassert();
    chapters.cancelRetry();
    audioCoordinator.advanceMediaGeneration(generation);
    return generation;
  }

  bool hasCurrentMedia(int generation) =>
      isCurrent(generation) &&
      _currentItemIsOpen &&
      _backendOpeningGeneration == generation &&
      _playbackState.status != PlaybackStatus.idle &&
      _playbackState.status != PlaybackStatus.error;

  void _finishOpening() {
    if (_openingMediaNotifier.value.isOpening) {
      _openingMediaNotifier.value = const MediaOpeningState();
    }
  }

  void _onOpeningSample(int generation, PlaybackState state) {
    if (!isCurrent(generation)) return;
    final advanced = state.isPlaying && state.position > _backendStartPosition;
    if (advanced) library?.timing.markFirstPlayback();
    if (_currentItemIsOpen) return;
    if (state.status == PlaybackStatus.error) {
      _backendOpeningError = state.errorMessage ?? '播放引擎无法打开媒体';
      _finishOpening();
    } else if (advanced) {
      _finishOpening();
    }
  }

  /// External entry only. Install the tail before invoking any operation,
  /// including the first one, so synchronous listeners cannot bypass it.
  /// A failed command reports to its own caller without poisoning the tail.
  Future<void> enqueue(Future<void> Function() operation) {
    if (_disposed) return Future<void>.value();
    final previous = _mediaTransition;
    final settled = Completer<void>();
    _mediaTransition = settled.future;
    Future<void> run() async {
      try {
        // Even an empty queue must yield in the caller's zone. A synchronous
        // backend sample may itself trigger a seek through a chapter listener.
        await previous;
        if (!_disposed) await operation();
      } finally {
        if (identical(_mediaTransition, settled.future)) _mediaTransition = null;
        settled.complete();
      }
    }
    return run();
  }

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => _openMediaItem(item, preferredSlot: preferredSlot, showToast: showToast);

  Future<bool> _openMediaItemWithContext(
    MediaItem item, {
    required PlaybackQueue queue,
    required bool Function() isCurrentOperation,
    required MediaOpenRequest preResolvedRequest,
    required LogicalEpisodeKey logicalEpisode,
    required SourceItemRef sourceRef,
    required int startPositionMs,
    required void Function(int generation) onGenerationAssigned,
    SeriesPreference? preloadedPreference,
    int? preferredSlot,
    bool showToast = true,
    bool suppressFailureUi = false,
  }) => _openMediaItem(
    item,
    preferredSlot: preferredSlot,
    showToast: showToast,
    sourceContext: (
      queue: queue,
      isCurrentOperation: isCurrentOperation,
      preResolvedRequest: preResolvedRequest,
      logicalEpisode: logicalEpisode,
      sourceRef: sourceRef,
      startPositionMs: startPositionMs,
      onGenerationAssigned: onGenerationAssigned,
      preloadedPreference: preloadedPreference,
      suppressFailureUi: suppressFailureUi,
    ),
  );

  Future<bool> _openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
    _MultiSourceOpenContext? sourceContext,
  }) async {
    if (_disposed || enhancementCoordinator.busy || shutdown.updating || shutdown.closing) {
      return false;
    }
    final initialGeneration = _generation;
    final operationCurrent = sourceContext?.isCurrentOperation ??
        multiSourcePlaybackCoordinator.cancelPendingOpen();
    bool canOpen() => isCurrent(initialGeneration) && operationCurrent() &&
        !shutdown.updating && !shutdown.closing;
    if (library != null) {
      await startup.ensureHistoryLoaded();
      if (!canOpen()) return false;
    }
    final opening = MediaOpeningState(
      isOpening: true,
      displayTitle: DisplayInfoCoordinator.openingTitle(item),
      phaseLabel: '正在打开',
    );
    // A missing recent file is a declined request. Do not detach the
    // currently playing episode from its generation or its binding sink.
    if (recent != null) {
      // The home curtain must start on the tap, before asynchronous IO.
      _openingMediaNotifier.value = opening;
      final exists = await File(item.locator).exists();
      if (!identical(_openingMediaNotifier.value, opening)) return false;
      if (!canOpen()) {
        _finishOpening();
        return false;
      }
      if (!exists) {
        _finishOpening();
        if (!canOpen()) return false;
        pushToast('文件不存在或已移动', subtitle: item.locator, kind: VelaToastKind.error);
        return false;
      }
    }
    if (sourceContext == null && multiSourcePlaybackCoordinator.hasActiveSession) {
      await multiSourcePlaybackCoordinator.finishActiveSession(flushRemote: true);
      if (!canOpen()) return false;
    }
    policy.cancelHoldCompare();
    final hadDirectHistory =
        playbackQueueCoordinator.historyStore.findByLocator(item.locator) != null;
    playbackQueueCoordinator.resetInheritance(hadDirectHistory: hadDirectHistory);
    playbackQueueCoordinator.clearPendingInheritance();
    final generation = _advanceMediaSession();
    systemWatchAidsCoordinator.setSleepTimerAction(SleepTimerAction.off);
    if (!isCurrent(generation)) return false;
    _openingMediaNotifier.value = opening;
    if (!isCurrent(generation)) return false;
    enhancementCoordinator.resetRangeRetry();
    danmakuSessionCoordinator.cancelLoad();

    if (!isCurrent(generation)) return false;
    // Hash and sibling enumeration overlap the open, but never hold the
    // backend queue while waiting for slow storage.
    _OpeningWork? work;
    PlaybackConnectionFailure? connectionFailure;
    var opened = false;
    try {
      await enqueue(() async {
        try {
          work = await _executeOpen(
            item,
            generation,
            preferredSlot,
            recent,
            localQueue,
            sourceContext,
          );
          opened = work != null && _currentItemIsOpen && isCurrent(generation);
        } on PlaybackConnectionFailure catch (failure) {
          connectionFailure = failure;
          if (!isCurrent(generation)) return;
          if (sourceContext?.suppressFailureUi != true) {
            _reportOpenFailure(item);
          }
          if (!isCurrent(generation)) return;
          if (!_currentItemIsOpen &&
              identical(_currentItem, item) &&
              sourceContext?.suppressFailureUi != true) {
            // Already inside the queue. Never await a second queued entry.
            final recovery = _beginClose();
            await _executeClose(recovery, preserveQueue: true);
          }
        } catch (_) {
          if (!isCurrent(generation)) return;
          if (sourceContext?.suppressFailureUi != true) {
            _reportOpenFailure(item);
          }
          if (!isCurrent(generation)) return;
          if (!_currentItemIsOpen &&
              identical(_currentItem, item) &&
              sourceContext?.suppressFailureUi != true) {
            // Already inside the queue. Never await a second queued entry.
            final recovery = _beginClose();
            await _executeClose(recovery, preserveQueue: true);
          }
        }
      });
      if (connectionFailure != null && sourceContext?.suppressFailureUi == true) {
        throw connectionFailure!;
      }
      final pending = work;
      if (pending == null || !opened || !isCurrent(generation)) return false;
      if (showToast) {
        pushToast('正在播放', subtitle: item.displayTitle, kind: VelaToastKind.info);
      }
      if (!isCurrent(generation)) return true;
      // Close/dispose also release the caller (including the serial drop
      // consumer) when filesystem work outlives the episode.
      final cancelled = _cancelMetadata = Completer<void>();
      final metadata = await Future.any<(MediaEpisodeIdentity?, List<String>?)?>([
        (pending.identity, pending.playlist ?? Future<List<String>?>.value()).wait,
        cancelled.future.then((_) => null),
      ]);
      if (!isCurrent(generation) || metadata == null) return true;
      _cancelMetadata = null;
      final (resolved, siblings) = metadata;
      // The open command has left the queue. Resume/slot writes are a new
      // guarded command, never concurrent with the next open or close.
      await enqueue(() async {
        if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return;
        if (localQueue != null) {
          playbackQueueCoordinator.setQueue(localQueue, item.locator);
        } else if (sourceContext == null) {
          playbackQueueCoordinator.setLocalPlaylist(siblings ?? const [], item.locator);
        }
        if (!isCurrent(generation)) return;
        await _evidence!.resolve(resolved, pending.initialDisplayKey);
        if (!isCurrent(generation)) return;
        if (sourceContext == null) {
          final resolvedSeriesId =
              resolved?.series.librarySeriesId ?? resolved?.series.canonicalId;
          if (resolvedSeriesId != null &&
              workspaceLibraryCoordinator.currentRepository != null) {
            await seriesPreferenceCoordinator.prepareForSeries(
              seriesId: resolvedSeriesId,
              generation: generation,
              applyLive: true,
            );
          }
          if (!isCurrent(generation)) return;
        }
        await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        if (!isCurrent(generation)) return;
        danmakuSessionCoordinator.loadForCurrent(item, generation);
        unawaited(enhancementCoordinator.refreshRecommendation(events.telemetry));
        notifyListeners();
      });
      return true;
    } on PlaybackConnectionFailure {
      rethrow;
    } catch (_) {
      if (isCurrent(generation) && sourceContext?.suppressFailureUi != true) {
        _reportOpenFailure(item);
      }
      return false;
    } finally {
      if (isCurrent(generation) && identical(_openingMediaNotifier.value, opening)) {
        _finishOpening();
      }
    }
  }

  void _reportOpenFailure(MediaItem item) {
    pushToast(
      '打开媒体失败',
      subtitle: DisplayInfoCoordinator.openingTitle(item),
      kind: VelaToastKind.error,
    );
  }

  Future<_OpeningWork?> _executeOpen(
    MediaItem item,
    int generation,
    int? preferredSlot,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
    _MultiSourceOpenContext? sourceContext,
  ) async {
    final provider = mediaProvider;
    final localProvider = provider is LocalFileMediaSourceProvider &&
            item.kind == MediaSourceKind.localFile
        ? provider
        : null;
    if (!isCurrent(generation)) return null;

    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return null;
    // Activate the incoming tracker only after saving the outgoing item.
    sourceContext?.onGenerationAssigned(generation);

    if (sourceContext != null) {
      await seriesPreferenceCoordinator.prepareForSeries(
        seriesId: sourceContext.logicalEpisode.resolvedSeriesId,
        generation: generation,
        preloadedPreference: sourceContext.preloadedPreference,
        applyLive: false,
      );
    } else {
      await seriesPreferenceCoordinator.resetToGlobalDefaults(
        generation,
        applyLive: false,
      );
    }
    if (!isCurrent(generation)) return null;

    // A new file has no logical siblings. Even a failed file open must not
    // preserve the library queue through local error recovery.
    if (sourceContext == null && playbackQueueCoordinator.isLibraryQueue) {
      playbackQueueCoordinator.clearQueue();
      if (!isCurrent(generation)) return null;
    }
    _currentItemIsOpen = false;
    _evidence = IdentityEvidenceSink(
      item: item,
      inheritPlayback: sourceContext == null,
      generation: generation,
      isCurrent: isCurrent,
      queue: playbackQueueCoordinator,
      display: displayInfoCoordinator,
      danmaku: danmakuSessionCoordinator,
      enqueue: enqueue,
    );
    events.publish(PlaybackState(
      status: PlaybackStatus.opening,
      currentUri: item.locator,
      rate: _playbackState.rate,
      volume: _playbackState.volume,
      isMuted: _playbackState.isMuted,
    ));
    if (!isCurrent(generation)) return null;
    notifyListeners();
    if (!isCurrent(generation)) return null;
    chapters.reset();
    tracks.resetSelection();
    displayInfoCoordinator.reset();
    final initialDisplayKey = displayInfoCoordinator.prime(
      item.locator, identity: item.episodeIdentity,
    );
    if (!isCurrent(generation)) return null;
    setStatus('正在打开 ${DisplayInfoCoordinator.openingTitle(item)}…');

    final identity = _resolveOpeningIdentity(item).then<MediaEpisodeIdentity?>(
      (value) => value, onError: (Object _) => null,
    );
    Future<List<String>>? playlist;
    if (localQueue == null && sourceContext == null) {
      playlist = playbackQueueCoordinator.findLocalPlaylist(item, localProvider)
          .catchError((Object _) => const <String>[]);
    }
    if (localProvider != null) {
      unawaited(tracks.discoverOpeningSubtitles(localProvider, item.locator, generation));
    }
    danmakuSessionCoordinator.onMediaOpening();

    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost) {
      await stage.reveal(generation);
    }
    if (!isCurrent(generation)) return null;
    if (!startup.initialized) await startup.ensureBackendWarmedUp();
    if (!isCurrent(generation)) return null;
    if (!startup.initialized) throw StateError(startup.initError ?? '播放器初始化失败');
    if (host is! Win32PlanBSurfaceHost) {
      await stage.reveal(generation);
      if (!isCurrent(generation)) return null;
    }

    final slot = recent != null
        ? enhancementCoordinator.resumeSlotFor(recent)
        : preferredSlot;
    final resolved = sourceContext?.preResolvedRequest ??
        localProvider?.resolveLocalPlaybackStart(item) ??
        await provider.resolvePlayable(item);
    if (!isCurrent(generation)) return null;
    final preferences = _playbackPreferences.value;
    final localResume = sourceContext == null && item.kind == MediaSourceKind.localFile;
    final history = localResume ? playbackQueueCoordinator.historyStore.findByLocator(item.locator) : null;
    final request = localResume && (history != null || !preferences.autoResumeLastPosition)
        ? MediaOpenRequest(
            startPosition: Duration(milliseconds: preferences.resumeTargetMs(
              resolved.startPosition.inMilliseconds, history?.lastOpenedAt, DateTime.now(),
            )),
            uri: resolved.uri,
            headers: resolved.headers,
            autoPlay: resolved.autoPlay,
            externalSubtitles: resolved.externalSubtitles,
          )
        : resolved;
    await stage.setVideoAspectPreset(preferences.defaultAspectPreset);
    if (!isCurrent(generation)) return null;
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) {
      await backend.setPreferredTrackLanguages(
        tracks.effectiveTrackLanguagePreferences(preferences),
      );
    }
    if (!isCurrent(generation)) return null;

    events.syncClock(Duration.zero, reset: true);
    final enhancementControlled = enhancementCoordinator.controlsMediaOpen;
    if (enhancementControlled && enhancementCoordinator.qualityEngine.activeSlot != 0) {
      await enhancementCoordinator.switchEngineSlot(
        0,
        isCurrent: () => isCurrent(generation),
      );
      if (!isCurrent(generation)) return null;
    }

    enhancementCoordinator.clearFilterFailure();
    _backendOpeningGeneration = generation;
    _backendOpeningUri = request.uri;
    _backendOpeningError = null;
    _backendStartPosition = request.startPosition;
    playbackQueueCoordinator.protectResume(
      history == null || history.lastPosition <= Duration.zero ? null : request.startPosition,
    );
    await tracks.resetEngineDelays(generation);
    if (!isCurrent(generation)) return null;
    await tracks.prepareSubtitlePresentation(item, generation);
    if (!isCurrent(generation)) return null;
    if (sourceContext?.isCurrentOperation() == false) return null;
    await playerBackend.open(request);
    if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return null;
    final playbackError = _backendOpeningError;
    if (playbackError != null) throw StateError(playbackError);
    _currentItemIsLibrary = sourceContext != null;
    _currentItemIsOpen = true;
    // Publish before completion listeners can advance a short episode.
    if (sourceContext != null) {
      playbackQueueCoordinator.setQueue(sourceContext.queue, item.locator);
      if (!isCurrent(generation)) return null;
    }
    _maybeRunSleepTimer();
    unawaited(chapters.load(generation, retryIfEmpty: true));
    _finishOpening();
    if (!isCurrent(generation)) return null;
    await tracks.restoreSeriesTracks(generation);
    if (!isCurrent(generation)) return null;

    if (host is Win32PlanBSurfaceHost) {
      await stage.reassert(host, generation);
      if (!isCurrent(generation)) return null;
    }

    if (!enhancementControlled) {
      await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
      if (!isCurrent(generation)) return null;
    }
    policy.enforceSpeedLock();
    await enhancementCoordinator.applyAfterOpen();
    if (isCurrent(generation)) policy.enforceSpeedLock();
    if (sourceContext != null && isCurrent(generation)) {
      unawaited(multiSourcePlaybackCoordinator.onMediaOpened(generation));
    }
    return (identity: identity, playlist: playlist, initialDisplayKey: initialDisplayKey);
  }

  Future<MediaEpisodeIdentity?> _resolveOpeningIdentity(MediaItem item) {
    final identity = item.episodeIdentity;
    if (identity != null) {
      if (item.kind != MediaSourceKind.localFile ||
          identity.partialFileHash16Mb != null ||
          identityResolver is! LocalFileMediaSourceProvider) {
        return Future.value(identity);
      }
      // Only inspect the opened file. Keep the library's episode key, season
      // and provider evidence even if the file is unreadable or was renamed.
      return _identifyLocalMedia(item.locator).then((file) {
        final hash = file?.partialFileHash16Mb;
        if (hash == null) return identity;
        return MediaEpisodeIdentity(
          episodeKey: identity.episodeKey,
          series: identity.series,
          episodeIndex: identity.episodeIndex,
          episodeNumber: identity.episodeNumber,
          episodeTitle: identity.episodeTitle,
          dandanEpisodeId: identity.dandanEpisodeId,
          partialFileHash16Mb: hash,
        );
      }, onError: (Object _) => identity);
    }
    if (item.kind == MediaSourceKind.localFile &&
        identityResolver is LocalFileMediaSourceProvider) {
      return _identifyLocalMedia(item.locator);
    }
    return identityResolver.resolveFromItem(item);
  }

  /// Replays the current episode without tearing down the Plan B host: seek
  /// back to zero, then resume only when the engine is no longer playing.
  Future<void> replayCurrentMedia() {
    final generation = _generation;
    return enqueue(() async {
      if (!hasCurrentMedia(generation)) return;
      events.resetCompletion();
      events.syncClock(Duration.zero);
      policy.resetDropWindow();
      multiSourcePlaybackCoordinator.markSeekDiscontinuity();
      await playerBackend.seek(Duration.zero, exact: true);
      if (!hasCurrentMedia(generation)) return;
      if (!_playbackState.isPlaying) {
        await playerBackend.play();
      }
      if (isCurrent(generation)) notifyListeners();
    });
  }

  Future<void> closeMedia() {
    if (_disposed || shutdown.updating || shutdown.closing) {
      return Future<void>.value();
    }
    multiSourcePlaybackCoordinator.cancelPendingOpen();
    playbackQueueCoordinator.clearQueue();
    final generation = _beginClose();
    return enqueue(() => _executeClose(generation, preserveQueue: false));
  }

  int _beginClose() {
    final generation = _advanceMediaSession();
    systemWatchAidsCoordinator.onMediaClosed();
    systemWatchAidsCoordinator.setSleepTimerAction(SleepTimerAction.off);
    if (!isCurrent(generation)) return generation;
    policy.cancelHoldCompareForMediaEnd();
    danmakuSessionCoordinator.onMediaClosing(generation);
    multiSourcePlaybackCoordinator.captureClosingChapters();
    chapters.reset();
    tracks.resetDelay();
    if (isCurrent(generation)) _finishOpening();
    return generation;
  }

  /// Internal execution only. A rejected stop must not leave a transparent
  /// stage on the home screen. Attempt independent cleanup steps in order.
  Future<void> _executeClose(int generation, {required bool preserveQueue}) async {
    if (!isCurrent(generation)) return;
    enhancementCoordinator.resetRangeRetry();
    events.resetCompletion();
    playbackQueueCoordinator.resetInheritance();
    Object? failure;
    StackTrace? failureStack;
    for (final release in <Future<void> Function()>[
      () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      () async {
        _currentItemIsOpen = false;
      },
      () => multiSourcePlaybackCoordinator.finishActiveSession(
        flushRemote: !preserveQueue,
      ),
      if (startup.initialized) ...[
        playerBackend.stop,
        tracks.clearPresentation,
      ],
      danmakuSessionCoordinator.danmakuPipeline.clear,
    ]) {
      if (!isCurrent(generation)) return;
      try {
        await release();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (!isCurrent(generation)) return;
    await seriesPreferenceCoordinator.resetToGlobalDefaults(generation);
    if (!isCurrent(generation)) return;
    playbackQueueCoordinator.clearPendingInheritance();
    events.syncClock(Duration.zero, reset: true);
    await stage.leavePip(generation);
    if (!isCurrent(generation)) return;
    _currentItemIsOpen = false;
    _evidence = null;
    _backendOpeningGeneration = null;
    _backendOpeningUri = null;
    _backendOpeningError = null;
    if (_playbackState.status != PlaybackStatus.idle || _playbackState.currentUri != null) {
      events.publish(const PlaybackState(status: PlaybackStatus.idle));
    }
    displayInfoCoordinator.reset();
    danmakuSessionCoordinator.clearSources();
    // Awaited so a fast close→open sequence preserves the new envelope.
    try {
      await enhancementCoordinator.handleMediaClosed();
    } finally {
      if (isCurrent(generation)) {
        setStatus('已回到主页');
        notifyListeners();
        await stage.syncHome(generation);
      }
    }
    // A user close retains its error contract. Recovery already reported
    // the open failure, so a secondary cleanup error must not replace it.
    if (!preserveQueue && failure != null) {
      Error.throwWithStackTrace(failure, failureStack!);
    }
  }

  void _maybeRunSleepTimer() {
    if (_playbackState.status != PlaybackStatus.completed) return;
    final generation = _generation;
    systemWatchAidsCoordinator.onMediaCompleted(
      persistProgress: () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
      canStart: () => !shutdown.closing && !shutdown.updating &&
          hasCurrentMedia(generation) &&
          _playbackState.status == PlaybackStatus.completed &&
          _playbackState.currentUri == _backendOpeningUri,
      canFinish: () => !shutdown.closing,
      releasePlayback: shutdown.releaseForSleep,
      quitApp: _onRequestAppExit ?? shutdown.closeWindow,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _advanceMediaSession();
    stage.hide();
    _finishOpening();
    events.dispose();
    // Shutdown takes the last progress snapshot before releasing the queue.
    shutdown.dispose();
    multiSourcePlaybackCoordinator.dispose();
    seriesPreferenceCoordinator.dispose();
    unawaited(workspaceLibraryCoordinator.dispose());
    _currentItemIsOpen = false;
    _evidence = null;
    tracks.dispose();
    displayInfoCoordinator.dispose();
    _openingMediaNotifier.dispose();
  }
}
