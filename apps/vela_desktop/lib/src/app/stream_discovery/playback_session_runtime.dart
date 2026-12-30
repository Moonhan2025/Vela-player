import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart';
import '../danmaku_session/index.dart' show DanmakuBlockRuleStore, DanmakuSessionCoordinator;
import '../../media/bangumi/index.dart';
import '../stream_play/index.dart';
import '../../playback/libmpv_plan_b_player_backend.dart';
import '../../playback/win32_plan_b_surface_host.dart';
import '../../storage/index.dart';
import '../danmaku_session/search_index.dart' show VelaToastKind;
import '../playback_orchestrator/playback_launch_intent.dart';
import '../playback_orchestrator/stream_local_projection.dart';
import '../playback_orchestrator/resume_admission.dart';
import '../playback_orchestrator/watch_commits.dart' show StreamSourceSnapshotBinding;
import 'history_titles.dart';
import '../audio_coordinator.dart';
import '../chapter_coordinator.dart';
import '../desktop_library.dart';
import '../display_info_coordinator.dart';
import '../enhancement_coordinator.dart';
import '../identity_evidence_sink.dart';
import '../multi_source_playback_coordinator.dart';
import '../playback_event_coordinator.dart';
import '../playback_queue_coordinator.dart';
import '../playback_stage_coordinator.dart';
import '../player_shutdown_coordinator.dart';
import '../player_startup_coordinator.dart';
import '../series_preference_coordinator.dart';
import '../stream_partition_binding.dart';
import '../stream_session_binding.dart';
import '../system_watch_aids_coordinator.dart';
import '../track_presentation_coordinator.dart';
import '../workspace_library_coordinator.dart';

part 'recent_chapters.dart';
part 'media_open.dart';

Future<MediaEpisodeIdentity?> _identifyLocalMedia(String path) =>
    Isolate.run(() => LocalFileMediaSourceProvider.resolveLocalFileIdentity(path));

typedef _OpeningWork = ({Future<MediaEpisodeIdentity?> identity, Future<List<String>>? playlist, String? initialDisplayKey});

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
    this.dismissToast,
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
    required Future<void> Function(PlaybackPreferences Function(PlaybackPreferences)) updatePlaybackPreference,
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
    StreamPartitionBinding? streamPartitionBinding,
    StreamRuleHttpClient? streamHttpClient,
    StreamPlayLeaseFactory? streamLeaseFactory,
    StreamTransport? streamTransport,
    StreamAddressPolicy streamAddressPolicy = const StreamAddressPolicy.desktop(),
    StreamOpenBudgetConfig streamBudgetConfig = const StreamOpenBudgetConfig(),
    DateTime Function()? streamClock,
    StreamIdentityResolver? streamIdentityResolver,
    StreamWebViewSniffer? streamWebViewSniffer,
  }) {
    _nowUtc = nowUtc ?? () => DateTime.now().toUtc();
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
      onSeriesPreferenceUpdated: (seriesId) => seriesPreferenceCoordinator.refreshIfActive(seriesId),
    );
    if (bangumiSearchClient is HttpBangumiSearchClient) {
      _recentCatalogs = BangumiDiscoveryStore(client: bangumiSearchClient);
    }
    displayInfoCoordinator = DisplayInfoCoordinator(
      historyStore: historyStore,
      searchClient: bangumiSearchClient,
      titleMatcher: titleMatcher,
      readMedia: () => (item: _activeEvidence?.item, identity: _activeEvidence?.identity),
      readGeneration: () => _generation,
      submitDisplay: (token, info, path) => _evidence?.backfill(token, info, path),
      correctSubject: (token, id) => _evidence?.correct(token, id),
      invalidateBindings: ({episodeKeys = const [], seriesKeys = const [], oldBangumiId}) => danmakuSessionCoordinator
          .invalidateAutoBindingsForSeries(episodeKeys: episodeKeys, seriesKeys: seriesKeys, oldBangumiId: oldBangumiId),
      onChanged: notifyListeners,
      publishToast: pushToast,
    );
    playbackQueueCoordinator = PlaybackQueueCoordinator(
      historyStore: historyStore,
      mediaProvider: mediaProvider,
      watchElapsedMs: watchElapsedMs,
      readItemGeneration: () => _evidence?.generation,
      readSession: () => (
        generation: _generation,
        item: _currentItem,
        identity: _currentIdentity,
        playback: _playbackState,
        visible: _mediaVisible,
        open: _currentItemIsOpen,
      ),
      hasCurrentMedia: hasCurrentMedia,
      cancelPendingOpen: _cancelPendingSelection,
      openMedia: (item, {showToast = true, recent, localQueue}) =>
          _openMediaItem(item, showToast: showToast, recent: recent, localQueue: localQueue),
      sourceChapters: sourceChapters,
      openDroppedMedia: (item, queue, drop) {
        final full = _openMediaItem(item, localQueue: queue, drop: drop).whenComplete(() {
          if (!drop.admitted.isCompleted) drop.admitted.complete(null);
        });
        return Future.any<bool>([full, drop.replaced.future.then((_) => true)])
            .then<int?>((ok) async => ok ? await drop.admitted.future : null);
      },
      openLogicalEpisode: (episode, {required showToast, required automatic}) async {
        final revision = _launchRevision, generation = _generation;
        final handled = await streamSessionBinding.openLogicalEpisode(episode, automatic: automatic);
        if (handled || revision != _launchRevision || !isCurrent(generation)) return;
        await _openLocalLogicalEpisode(episode, showToast: showToast, automatic: automatic);
      },
      openStreamRecentEntry: _openStreamRecentEntry,
      isOpeningBlocked: () => _disposed || shutdown.updating || shutdown.closing || enhancementCoordinator.busy,
      pendingManualSwitch: () => enhancementCoordinator.pendingManualSwitch,
      allowDeferredAutoNext: () =>
          _playbackPreferences.value.autoPlayNextEpisode &&
          systemWatchAidsCoordinator.sleepTimerNotifier.value == SleepTimerAction.off &&
          !systemWatchAidsCoordinator.sleepTimerRunning,
      attachDroppedFiles: _attachDroppedFiles,
      autoResume: () => _playbackPreferences.value.autoResumeLastPosition,
      seekToInheritedPosition: (position) {
        policy.resetDropWindow();
        multiSourcePlaybackCoordinator.markSeekDiscontinuity();
        return playerBackend.seek(position, exact: true);
      },
      restoreInheritedSlot: (entry, generation) => enhancementCoordinator.restoreInheritedSlot(entry, generation),
      readPersistableSlot: () => enhancementCoordinator.activeSlotSpec.customSlotId == null ? enhancementCoordinator.activeSlot : 0,
      skipNonMainFeatureOnAutoNext: () => _playbackPreferences.value.skipNonMainFeatureOnAutoNext,
      // The outgoing item owns admission. Its queue may already have been
      // cleared on close and its tracker may have retired on a switch.
      shouldPersistWatchProgress: () => !_currentItemIsLibrary || multiSourcePlaybackCoordinator.isCurrentWatchEligible,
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
    final prefetcher = StreamNextEpisodePrefetcher(preferences: settings.runtimePreferencesListenable);
    events = PlaybackEventCoordinator(
      onStreamPrefetch: prefetcher.prefetch,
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
      onPlaybackStateSample: (generation, state) => unawaited(multiSourcePlaybackCoordinator.onPlaybackState(generation, state)),
    );
    _streamTelemetryListener = () {
      final telemetry = events.telemetry;
      if (_currentItem?.kind == MediaSourceKind.communityExtension && telemetry.outputWidth > 0 && telemetry.outputHeight > 0) {
        _streamTelemetryVideo = true;
      }
    };
    events.telemetryListenable.addListener(_streamTelemetryListener);
    danmakuSessionCoordinator = DanmakuSessionCoordinator(
      danmakuPipeline: danmakuPipeline,
      cachedSubjectYear: (id) => int.tryParse(StreamLocalBinding.verifiedYear(
          StreamLocalBinding(workspaceLibrary: workspaceLibraryCoordinator).cachedCatalog(id), id) ?? ''),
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
      publishActionToast: (title, {subtitle, kind = VelaToastKind.info, required actionLabel, required onAction}) =>
          pushToast(title, subtitle: subtitle, kind: kind, actionLabel: actionLabel, onAction: onAction),
      onChanged: notifyListeners,
      persistToDisk: settings.persistToDisk,
      readSeriesPreference: workspaceLibraryCoordinator.readResolvedPreference,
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
    final binding =
        streamPartitionBinding ??
        StreamPartitionBinding(
          repositoryResolver: () async {
            final lib = library;
            if (lib != null) {
              final resolved = await lib.resolveRepository();
              if (resolved != null) return resolved;
            }
            final repo = await workspaceLibraryCoordinator.ensureRepository();
            return repo is SqliteLibraryRepository ? repo : null;
          },
        );
    streamPartitionBindingRef = binding;
    multiSourcePlaybackCoordinator = MultiSourcePlaybackCoordinator(
      workspaceLibrary: workspaceLibraryCoordinator,
      preferences: () => _playbackPreferences.value,
      chapters: () => chapters.chaptersListenable.value,
      playerBackend: playerBackend,
      openWithContext: _openMediaItemWithContext,
      closeCurrentSession: _closeCurrentSessionForCoordinator,
      pushToast: pushToast,
      localMediaProvider: mediaProvider is LocalFileMediaSourceProvider ? mediaProvider as LocalFileMediaSourceProvider : null,
      externalSubtitleMount: externalSubtitleMount,
      elapsedMs: watchElapsedMs,
      nowUtc: nowUtc,
      resolveStreamIdentity: streamIdentityResolver ?? binding.resolveStreamIdentity,
      readStreamPartition: binding.readStreamPartition,
      writeStreamPartition: binding.writeStreamPartition,
    );
    final providedWebViewSniffer = streamWebViewSniffer;
    _ownsStreamWebViewSniffer = providedWebViewSniffer == null;
    this.streamWebViewSniffer = providedWebViewSniffer ?? MethodChannelWebViewSniffer();
    _streamWebViewChallenge = ValueNotifier<WebViewChallengeEvent?>(null);
    _streamPlayPhase = ValueNotifier<StreamPlayPhaseState?>(null);
    streamSessionBinding = StreamSessionBinding(
      readEnabledRules: () async {
        final repo = await _resolveStreamRecentRepository();
        if (repo == null) return null;
        final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
        if (latest == null) {
          // Only injected Flutter fixtures can supply rules without a saved workspace.
          if (kDebugMode && Platform.environment.containsKey('FLUTTER_TEST') &&
              streamHttpClient != null && streamLeaseFactory != null) {
            final intent = streamSessionBinding.lastIntent;
            final read = intent?.readEnabledRules;
            if (read != null) return read();
            return intent?.rules;
          }
          return null;
        }
        return [
          for (final source in StreamRuleBindingSnapshot.parseMap(latest.rules).enabledSources)
            if (source.compiled.compatible && (source.compiled.playReady || source.compiled.requiresWebview))
              source.compiled,
        ];
      },
      preferredRuleForWork: (id) async {
        final repo = await _resolveStreamRecentRepository();
        final snapshot = await repo?.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
        if (snapshot == null) return null;
        final prefs = StreamSourceSnapshotCodec.decodeMap(snapshot.rules).workPreferences;
        final rule = prefs['workPreferredRule:$id'];
        return rule is String ? rule : null;
      },
      prefetcher: prefetcher,
      skipNonMainFeatureOnAutoNext: () => _playbackPreferences.value.skipNonMainFeatureOnAutoNext,
      coordinator: multiSourcePlaybackCoordinator,
      onFeedback: (message) => pushToast(message, kind: VelaToastKind.info),
      lookupLocalEpisode: (chapter, id) => lookupLocalEpisode(chapter, id, workspaceLibraryCoordinator,
          () => _recentCatalogs?.readEpisodeCatalog(id)?.value, () => _disposed),
      preloadDanmaku: danmakuSessionCoordinator.preloadStream,
      discardDanmakuPreload: danmakuSessionCoordinator.discardStreamPreload,
      httpClient: streamHttpClient,
      leaseFactory: streamLeaseFactory,
      transport: streamTransport,
      addressPolicy: streamAddressPolicy,
      budgetConfig: streamBudgetConfig,
      clock: streamClock,
      abortUnconfirmedPlayback: _abortUnconfirmedStreamPlayback,
      webViewSniffer: this.streamWebViewSniffer,
      onWebViewChallengeChanged: _onStreamWebViewChallengeChanged,
      onPlayPhaseChanged: _onStreamPlayPhaseChanged,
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
      markClosed: _retireItem,
      busy: () => busy,
      readDrain: readDrain,
      onBeforeLibraryClose: () => multiSourcePlaybackCoordinator.finishActiveSession(flushRemote: true),
      closeLibrary: () async {
        await workspaceLibraryCoordinator.dispose();
        if (library != null) await library!.close();
      },
    );
  }

  BangumiDiscoveryStore? _recentCatalogs;
  HttpBangumiSearchClient? get streamSubjectClient => _recentCatalogs?.client;
  late final WorkspaceLibraryCoordinator workspaceLibraryCoordinator;
  late final SeriesPreferenceCoordinator seriesPreferenceCoordinator;
  late final MultiSourcePlaybackCoordinator multiSourcePlaybackCoordinator;
  late final StreamPartitionBinding streamPartitionBindingRef;
  late final StreamSessionBinding streamSessionBinding;
  late final StreamWebViewSniffer streamWebViewSniffer;
  late final bool _ownsStreamWebViewSniffer;
  late final ValueNotifier<WebViewChallengeEvent?> _streamWebViewChallenge;
  late final ValueNotifier<StreamPlayPhaseState?> _streamPlayPhase;
  late final DateTime Function() _nowUtc;

  ValueListenable<WebViewChallengeEvent?> get streamWebViewChallenge => _streamWebViewChallenge;

  ValueListenable<StreamPlayPhaseState?> get streamPlayPhase => _streamPlayPhase;

  void _onStreamPlayPhaseChanged(StreamPlayPhaseState? phase) {
    if (_disposed) return;
    if (_streamPlayPhase.value == phase) return;
    _streamPlayPhase.value = phase;
  }

  Future<void> openStreamWebViewChallenge() => streamSessionBinding.openWebViewChallengeWindow();

  Future<void> hideStreamWebViewChallenge() => streamSessionBinding.hideWebViewChallengeWindow();

  static const String _streamChallengeToastTitle = '目标站点需要手动人机验证';
  static const Duration _streamChallengeDebounce = Duration(milliseconds: 1500);
  Timer? _streamWebViewChallengeTimer;
  WebViewChallengeEvent? _pendingStreamWebViewChallenge;
  bool _streamChallengeToastShown = false;

  void _onStreamWebViewChallengeChanged(WebViewChallengeEvent? event) {
    _streamWebViewChallengeTimer?.cancel();
    _streamWebViewChallengeTimer = null;
    if (event == null) {
      _clearStreamWebViewChallenge();
      return;
    }
    _pendingStreamWebViewChallenge = event;
    _streamWebViewChallengeTimer = Timer(_streamChallengeDebounce, () {
      _streamWebViewChallengeTimer = null;
      if (_disposed) return;
      final pending = _pendingStreamWebViewChallenge;
      if (pending == null || pending.sessionId != event.sessionId || pending.url != event.url) {
        return;
      }
      final active = streamSessionBinding.activeWebViewChallenge;
      if (active == null || active.sessionId != event.sessionId) {
        _pendingStreamWebViewChallenge = null;
        return;
      }
      if (streamSessionBinding.hasActivePlayback || _mediaVisible) {
        _clearStreamWebViewChallenge();
        return;
      }
      _pendingStreamWebViewChallenge = null;
      final current = _streamWebViewChallenge.value;
      if (current != null && current.sessionId == event.sessionId && current.url == event.url) {
        return;
      }
      _streamWebViewChallenge.value = event;
      if (_streamChallengeToastShown) return;
      _streamChallengeToastShown = true;
      pushToast(
        _streamChallengeToastTitle,
        subtitle: '在独立验证窗口中完成验证后将继续播放',
        kind: VelaToastKind.warning,
        duration: const Duration(seconds: 8),
        actionLabel: '打开验证窗口',
        onAction: () => unawaited(openStreamWebViewChallenge()),
      );
    });
  }

  void _clearStreamWebViewChallenge() {
    _streamWebViewChallengeTimer?.cancel();
    _streamWebViewChallengeTimer = null;
    _pendingStreamWebViewChallenge = null;
    if (_streamWebViewChallenge.value != null) {
      _streamWebViewChallenge.value = null;
    }
    if (_streamChallengeToastShown) {
      _streamChallengeToastShown = false;
      dismissToast?.call(_streamChallengeToastTitle);
    }
  }

  late final EnhancementPlaybackPolicy policy;
  late final PlaybackStageCoordinator stage;
  late final ChapterCoordinator chapters;
  late final TrackPresentationCoordinator tracks;
  late final PlaybackEventCoordinator events;
  late final PlayerStartupCoordinator startup;
  final DesktopLibrary? library;
  late final PlayerShutdownCoordinator shutdown;

  late final PlaybackQueueCoordinator playbackQueueCoordinator;
  late final sourceChapters = SourceChapters(
    (chapter) => _openMediaItem(chapter.queue.current!.item, localQueue: chapter.queue, chapter: chapter),
    () => isOpen ? currentItem : null,
    (item) {
      final generation = _generation;
      // loadForCurrent starts its own asynchronous job and returns void.
      runZonedGuarded(
        () => danmakuSessionCoordinator.loadForCurrent(item, generation, confirmedUri: _backendOpeningUri),
        (error, _) {
          if (isCurrent(generation)) pushToast('弹幕加载失败，播放不受影响', kind: VelaToastKind.warning);
        },
      );
    },
  );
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
  })
  pushToast;
  final void Function(String title)? dismissToast;
  final void Function(String) setStatus;
  final AsyncCallback? _onRequestAppExit;
  bool _disposed = false;

  /// Monotonic media-session fence. Bumped by `openMediaItem` and
  /// `closeMedia` and at shutdown. Async enhancement probes compare their captured
  /// token so a late range read can never write into a newer session.
  int _generation = 0;
  // A selection can supersede history before either open gets a media generation.
  int get _launchRevision => playbackQueueCoordinator.selectionRevision;
  void _cancelPendingSelection() {
    if (streamSessionBinding.hasPendingOpen) return streamSessionBinding.cancelPending();
    multiSourcePlaybackCoordinator.cancelPendingOpen();
  }
  bool Function() _beginRecentOpen() {
    final revision = _launchRevision, generation = _generation;
    final attempt = streamSessionBinding.attempt;
    final current = multiSourcePlaybackCoordinator.cancelPendingOpen();
    return () => isCurrent(generation) && revision == _launchRevision && current() &&
        attempt == streamSessionBinding.attempt && !shutdown.updating && !shutdown.closing;
  }
  Future<void>? _mediaTransition;
  Completer<void>? _cancelMetadata;
  int? _backendOpeningGeneration;
  String? _backendOpeningUri;
  String? _backendOpeningError;
  Duration _backendStartPosition = Duration.zero;
  bool _currentItemIsOpen = false;
  bool _currentItemIsLibrary = false;
  bool _streamTelemetryVideo = false;
  late final VoidCallback _streamTelemetryListener;
  final ValueNotifier<MediaOpeningState> _openingMediaNotifier = ValueNotifier<MediaOpeningState>(const MediaOpeningState());

  ValueListenable<MediaOpeningState> get openingMediaNotifier => _openingMediaNotifier;

  PlaybackState get _playbackState => events.playback;
  bool get _mediaVisible => stage.mediaVisible;
  MediaItem? get _currentItem => _evidence?.item;
  IdentityEvidenceSink? _evidence;
  MediaEpisodeIdentity? get _currentIdentity => _evidence?.identity;

  // An admitted replacement immediately fences the previous media. Keep its
  // last snapshot for history, but never offer it to new binding requests.
  IdentityEvidenceSink? get _activeEvidence => _evidence?.generation == _generation ? _evidence : null;

  bool get busy => enhancementCoordinator.busy || _openingMediaNotifier.value.isOpening;
  MediaItem? get currentItem => _currentItem;
  MediaEpisodeIdentity? get currentIdentity => _currentIdentity;
  int get generation => _generation;
  bool get isOpen => _currentItemIsOpen && _backendOpeningGeneration == _generation;

  /// Opens a video via native OS file picker.
  Future<void> pickAndOpenLocalVideo() async {
    if (_disposed || enhancementCoordinator.busy) return;
    await playbackQueueCoordinator.pickAndOpenLocalVideo();
  }

  void _retireItem() {
    _currentItemIsOpen = false;
    playbackQueueCoordinator.onItemRetired();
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

  bool isCurrent(int generation) => !_disposed && generation == _generation;

  int _advanceMediaSession({bool keepDirectory = false}) {
    if (!keepDirectory) sourceChapters.clear();
    final generation = ++_generation;
    playbackQueueCoordinator.onMediaSessionAdvanced();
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
      isOpen &&
      _playbackState.status != PlaybackStatus.idle &&
      _playbackState.status != PlaybackStatus.error;

  void _finishOpening() {
    if (_openingMediaNotifier.value.isOpening) {
      _openingMediaNotifier.value = const MediaOpeningState();
    }
  }

  bool _hasVideoOutputEvidence(PlaybackState state) =>
      state.tracks.any((track) => track.type == TrackType.video) || _streamTelemetryVideo;

  void _onOpeningSample(int generation, PlaybackState state) {
    if (!isCurrent(generation)) return;
    final streamItem = _currentItem?.kind == MediaSourceKind.communityExtension;
    final advanced = state.isPlaying && state.position > _backendStartPosition;
    final verifiedStream = streamItem && advanced && _hasVideoOutputEvidence(state);
    if (advanced && (!streamItem || verifiedStream)) {
      library?.timing.markFirstPlayback();
    }
    if (verifiedStream) {
      danmakuSessionCoordinator.recordMeasurement(state, generation);
      unawaited(streamSessionBinding.onVerifiedOutput(generation));
    }
    if (streamItem) {
      final failed =
          state.status == PlaybackStatus.error ||
          (state.status == PlaybackStatus.completed && (state.errorMessage?.trim().isNotEmpty ?? false));
      if (failed) {
        unawaited(streamSessionBinding.onPlaybackFailure(generation));
      }
    }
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

  // Admission stays synchronous. Stream attempts manage their own leases.
  Future<T> launch<T>(PlaybackLaunchIntent<T> intent) => playbackQueueCoordinator.runSelection<T>((_) {
    if (intent case StreamPlayIntent(automatic: false)) multiSourcePlaybackCoordinator.cancelPendingOpen();
    return (switch (intent) {
      MediaLaunch m => _openMediaItem(m.item, preferredSlot: m.preferredSlot, showToast: m.showToast,
          recent: m.recent, localQueue: m.localQueue),
      SeriesLaunch(:final id, :final isMovie, :final showToast) =>
        _launchSeries(id, isMovie: isMovie, showToast: showToast),
      EpisodeLaunch e => _openLocalLogicalEpisode(e.episode, startPositionMs: e.startPositionMs,
          preferredSource: e.preferredSource, showToast: e.showToast, automatic: e.automatic,
          legacyBookmark: e.legacyBookmark, legacySourceKey: e.legacySourceKey),
      StreamPlayIntent stream => _launchStream(stream),
    }) as Future<T>;
  }, cancelPending: intent is! StreamPlayIntent, automatic: switch (intent) {
    StreamPlayIntent(:final automatic) || EpisodeLaunch(:final automatic) => automatic,
    _ => false,
  });

  Future<void> openMediaItem(MediaItem item, {int? preferredSlot, bool showToast = true}) =>
      launch(PlaybackLaunchIntent.media(item, preferredSlot: preferredSlot, showToast: showToast));

  Future<StreamSessionResult> openStreamPlay(StreamPlayIntent intent) => launch(intent);

  Future<MultiSourcePlaybackResult> openSeriesAction(String id, {bool? isMovie, bool showToast = true}) =>
      launch(PlaybackLaunchIntent.series(id, isMovie: isMovie, showToast: showToast));

  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool showToast = true,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
  }) => launch(PlaybackLaunchIntent.episode(episode, startPositionMs: startPositionMs,
      preferredSource: preferredSource, showToast: showToast, legacyBookmark: legacyBookmark, legacySourceKey: legacySourceKey));

  Future<StreamSessionResult> _launchStream(StreamPlayIntent intent) async {
    if (_disposed) {
      return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled, message: '播放器已关闭');
    }
    final result = await streamSessionBinding.play(intent);
    if (result.opened) {
      _clearStreamWebViewChallenge();
    } else if (!_disposed) {
      _reportStreamOpenFailure(result, retry: true);
    }
    return result;
  }

  Future<T> selectStream<T>(Future<T> Function() start) => playbackQueueCoordinator.runSelection((_) {
    multiSourcePlaybackCoordinator.cancelPendingOpen();
    return start();
  }, cancelPending: false);

  Future<StreamSessionResult> retryStreamPlay() => selectStream(() async {
    if (_disposed) {
      return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled, message: '播放器已关闭');
    }
    final result = await streamSessionBinding.retryLast();
    if (!_disposed && !result.opened) {
      _reportStreamOpenFailure(result, retry: true);
    }
    return result;
  });

  void cancelPendingStreamPlay() => streamSessionBinding.cancelPending();

  Future<MultiSourcePlaybackResult> _launchSeries(String seriesCanonicalId, {bool? isMovie, bool showToast = true}) async {
    final startGeneration = _generation, revision = _launchRevision;
    final action = await workspaceLibraryCoordinator.resolveSeriesAction(seriesCanonicalId, isMovie: isMovie);
    if (!isCurrent(startGeneration) || revision != _launchRevision) {
      return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
    }
    switch (action.kind) {
      case SeriesPlaybackActionKind.openDrawer:
        return MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.openDrawer, action: action);
      case SeriesPlaybackActionKind.unavailable:
        final message = switch (action.reason) {
          PlaybackUnavailableReason.noPlayableSource => '没有可播放的片源',
          PlaybackUnavailableReason.ambiguousEpisode => '剧集信息不明确，无法播放',
          _ => '缺少可播放的剧集',
        };
        if (showToast) pushToast(message, kind: VelaToastKind.warning);
        return MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.unavailable, action: action, message: message);
      case SeriesPlaybackActionKind.play:
        final ep = action.episode!;
        final key = LogicalEpisodeKey(ep.seriesCanonicalId, ep.episodeKey);
        return _openLocalLogicalEpisode(key, showToast: showToast);
    }
  }

  Future<MultiSourcePlaybackResult> _openLocalLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool automatic = false,
  }) async {
    if (_disposed) {
      return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
    }
    return multiSourcePlaybackCoordinator.openLocalEpisode(
      episode,
      startPositionMs: startPositionMs,
      preferredSource: preferredSource,
      showToast: showToast,
      automatic: automatic,
      legacyBookmark: legacyBookmark,
      legacySourceKey: legacySourceKey,
    );
  }

  Future<void> _abortUnconfirmedStreamPlayback(int generation, Duration _) async {
    if (!isCurrent(generation)) return;
    // The binding owns the stop deadline. There is no confirmed output to report.
    await _closeCurrentSessionForCoordinator(flushRemote: false);
  }

  void _reportStreamOpenFailure(StreamSessionResult result, {required bool retry}) {
    if (result.outcome == StreamSessionOutcome.cancelled || result.outcome == StreamSessionOutcome.superseded) {
      return;
    }
    if (result.outcome == StreamSessionOutcome.selectionRequired) {
      pushToast('请选择播放来源', kind: VelaToastKind.warning);
      return;
    }
    final message = result.message?.trim();
    pushToast(
      '在线播放失败',
      subtitle: message == null || message.isEmpty ? '请稍后重试' : message,
      kind: VelaToastKind.error,
      actionLabel: retry ? '重试' : null,
      onAction: retry ? () => unawaited(retryStreamPlay()) : null,
    );
  }

  /// Replays the current episode without tearing down the Plan B host: seek
  /// back to zero, then resume only when the engine is no longer playing.
  Future<void> replayCurrentMedia() {
    final generation = _generation;
    return enqueue(() async {
      if (!hasCurrentMedia(generation)) return;
      if (events.beginReplay()) {
        multiSourcePlaybackCoordinator.beginReplay();
      } else {
        multiSourcePlaybackCoordinator.markSeekDiscontinuity();
      }
      events.syncClock(Duration.zero);
      policy.resetDropWindow();
      await playerBackend.seek(Duration.zero, exact: true);
      if (!hasCurrentMedia(generation)) return;
      playbackQueueCoordinator.confirmUserSeek(generation);
      if (!_playbackState.isPlaying) {
        await playerBackend.play();
      }
      if (isCurrent(generation)) notifyListeners();
    });
  }

  Future<void> closeMedia() => _closeMedia(fromCoordinator: false);

  Future<void>? _coordinatorCloseFuture;

  Future<void> _closeCurrentSessionForCoordinator({bool flushRemote = true}) {
    final existing = _coordinatorCloseFuture;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _closeMedia(fromCoordinator: true, flushRemote: flushRemote).whenComplete(() {
      if (identical(_coordinatorCloseFuture, future)) {
        _coordinatorCloseFuture = null;
      }
    });
    _coordinatorCloseFuture = future;
    return future;
  }

  Future<void> _closeMedia({required bool fromCoordinator, bool flushRemote = true}) {
    if (_disposed || shutdown.updating || shutdown.closing) {
      return Future<void>.value();
    }
    if (!fromCoordinator) {
      streamSessionBinding.cancelPending();
    }
    multiSourcePlaybackCoordinator.cancelPendingOpen();
    playbackQueueCoordinator.clearQueue();
    final generation = _beginClose();
    return enqueue(() => _executeClose(generation, preserveQueue: false,
        fromCoordinator: fromCoordinator, flushRemote: flushRemote));
  }

  int _beginClose({bool handoff = false}) {
    // An incoming queue probe still owns this generation and its directory.
    final generation = handoff ? _generation : _advanceMediaSession();
    systemWatchAidsCoordinator.onMediaClosed();
    systemWatchAidsCoordinator.setSleepTimerAction(SleepTimerAction.off);
    if (!isCurrent(generation)) return generation;
    policy.cancelHoldCompareForMediaEnd();
    danmakuSessionCoordinator.onMediaClosing(generation);
    if (!handoff) multiSourcePlaybackCoordinator.captureClosingChapters();
    chapters.reset();
    tracks.resetDelay();
    if (isCurrent(generation)) _finishOpening();
    return generation;
  }

  /// Internal execution only. A rejected stop must not leave a transparent
  /// stage on the home screen. Attempt independent cleanup steps in order.
  Future<void> _executeClose(int generation, {required bool preserveQueue, bool fromCoordinator = false,
      bool flushRemote = true, bool handoff = false}) async {
    if (!isCurrent(generation)) return;
    enhancementCoordinator.resetRangeRetry();
    events.resetCompletion();
    if (!handoff) playbackQueueCoordinator.resetInheritance();
    Object? failure;
    StackTrace? failureStack;
    for (final release in <Future<void> Function()>[
      if (!handoff) ...[
        () => playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
        () async => _retireItem(),
        () => multiSourcePlaybackCoordinator.finishActiveSession(flushRemote: flushRemote && !preserveQueue),
      ],
      if (startup.initialized) ...[playerBackend.stop, tracks.clearPresentation],
      if (!handoff)
        () => streamSessionBinding.releaseForClose(cancelPending: !fromCoordinator, clearContext: !fromCoordinator),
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
      canStart: () =>
          !shutdown.closing &&
          !shutdown.updating &&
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
    streamSessionBinding.dispose();
    _advanceMediaSession();
    stage.hide();
    _finishOpening();
    events.telemetryListenable.removeListener(_streamTelemetryListener);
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
    _streamWebViewChallengeTimer?.cancel();
    _streamWebViewChallengeTimer = null;
    _streamWebViewChallenge.dispose();
    _streamPlayPhase.dispose();
    if (_ownsStreamWebViewSniffer) {
      final sniffer = streamWebViewSniffer;
      if (sniffer is MethodChannelWebViewSniffer) {
        unawaited(sniffer.dispose());
      }
    }
  }
}
