import 'dart:async';
import 'dart:convert';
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
import '../media/remote/auth/stream_transport.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../startup/local_startup_service.dart';
import '../storage/credentials/credential_store.dart';
import '../storage/sqlite_library_repository.dart';
import '../ui/vela_toast.dart';
import '../ui/workspace/stream_local_binding.dart';
import '../ui/workspace/stream_rule_binding.dart';
import '../ui/workspace/work_detail_view.dart' show WorkChapterKind;
import '../ui/workspace/stream_source_snapshot_binding.dart';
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
import 'stream_open_budget.dart';
import 'stream_partition_binding.dart';
import 'stream_play_request.dart';
import 'stream_session_binding.dart';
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

String _streamRecentSeriesCore(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return '';
  final claims = MediaTitleSanitizer.parseFilename(text);
  var working = claims.cleanSeriesTitle.trim().isNotEmpty
      ? claims.cleanSeriesTitle.trim()
      : text;
  working = working.replaceAll(
    RegExp(r'\b(?:episode|ep)\s*[._-]?\s*\d{1,4}\b', caseSensitive: false),
    ' ',
  );
  working = working.replaceAll(
    RegExp(r'第\s*(?:\d{1,4}|[零〇一二两三四五六七八九十百]+)\s*[话話集回]'),
    ' ',
  );
  while (true) {
    final base = stripStreamSeasonBaseAlias(working);
    if (base == null || base == working) break;
    working = base;
  }
  return working.replaceAll(RegExp(r'[\s._\-–—·:：()\[\]【】]+'), ' ').trim();
}

bool _streamRecentHasSeriesCore(RecentWatchEntry entry) {
  for (final raw in <String?>[
    entry.bangumiChineseTitle,
    entry.homeTitle,
    entry.titleClaims.cleanSeriesTitle,
    entry.displayTitle,
  ]) {
    if (_streamRecentSeriesCore(raw).isNotEmpty) return true;
  }
  return false;
}

List<String> _streamRecentAliases(
  RecentWatchEntry entry,
  Iterable<RecentWatchEntry> sameSeries,
) {
  final rawAliases = <String?>[];
  void addTitle(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    rawAliases.add(trimmed);
    final clean = MediaTitleSanitizer.parseFilename(
      trimmed,
    ).cleanSeriesTitle.trim();
    if (clean.isNotEmpty) rawAliases.add(clean);
  }

  for (final item in <RecentWatchEntry>[entry, ...sameSeries]) {
    addTitle(item.bangumiChineseTitle);
    addTitle(item.homeTitle);
    addTitle(item.titleClaims.cleanSeriesTitle);
    addTitle(item.displayTitle);
  }
  var aliases = expandStreamSearchAliases(rawAliases);
  if (aliases.isEmpty) {
    aliases = expandStreamSearchAliases(<String?>[
      entry.displayTitle,
      entry.episodeKey,
    ]);
  }
  return aliases;
}

int? _streamRecentSeason(
  RecentWatchEntry entry,
  Iterable<RecentWatchEntry> sameSeries,
) {
  final sources = <RecentWatchEntry>[entry, ...sameSeries];
  for (final item in sources) {
    final season = item.titleClaims.seasonNumber;
    if (season != null && season > 0) return season;
  }
  for (final item in sources) {
    for (final raw in <String?>[
      item.bangumiChineseTitle,
      item.homeTitle,
      item.displayTitle,
    ]) {
      final text = raw?.trim();
      if (text == null || text.isEmpty) continue;
      final season = MediaTitleSanitizer.extractSeasonHint(text);
      if (season != null && season > 0) return season;
    }
  }
  return null;
}

String _streamRecentSeriesTitle(
  RecentWatchEntry entry,
  Iterable<RecentWatchEntry> sameSeries,
  List<String> aliases,
) {
  for (final item in <RecentWatchEntry>[entry, ...sameSeries]) {
    final chinese = item.bangumiChineseTitle?.trim();
    if (chinese != null && chinese.isNotEmpty) return chinese;
    final clean = item.titleClaims.cleanSeriesTitle.trim();
    if (clean.isNotEmpty) return clean;
    final home = item.homeTitle.trim();
    if (home.isNotEmpty) return home;
  }
  if (aliases.isNotEmpty) return aliases.first;
  return entry.episodeKey;
}

StreamEpisodeKind _streamRecentEpisodeKind(
  FilenameMediaClaims claims,
  String title,
) {
  if (RegExp(r'总集|回顾|recap', caseSensitive: false).hasMatch(title)) {
    return StreamEpisodeKind.recap;
  }
  if (RegExp(r'\b(?:ova|oad)\b', caseSensitive: false).hasMatch(title) ||
      RegExp(r'特典|番外').hasMatch(title) ||
      claims.isSpecialOrExtra) {
    return StreamEpisodeKind.ova;
  }
  if (RegExp(r'剧场版|电影|全片').hasMatch(title) || claims.isMovieHint) {
    return StreamEpisodeKind.movie;
  }
  return StreamEpisodeKind.episode;
}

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
        final handled = await streamSessionBinding.openLogicalEpisode(
          episode,
          automatic: automatic,
        );
        if (handled) return;
        await _openLocalLogicalEpisode(
          episode,
          showToast: showToast,
          automatic: automatic,
        );
      },
      openStreamRecentEntry: _openStreamRecentEntry,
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
    final prefetcher = StreamNextEpisodePrefetcher(
      preferences: settings.runtimePreferencesListenable,
    );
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
      onPlaybackStateSample: (generation, state) =>
          unawaited(multiSourcePlaybackCoordinator.onPlaybackState(generation, state)),
    );
    _streamTelemetryListener = () {
      final telemetry = events.telemetry;
      if (_currentItem?.kind == MediaSourceKind.communityExtension &&
          telemetry.outputWidth > 0 &&
          telemetry.outputHeight > 0) {
        _streamTelemetryVideo = true;
      }
    };
    events.telemetryListenable.addListener(_streamTelemetryListener);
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
    final binding = streamPartitionBinding ??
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
      preferences: _effectivePlaybackPreferences,
      chapters: () => chapters.chaptersListenable.value,
      playerBackend: playerBackend,
      openWithContext: _openMediaItemWithContext,
      closeCurrentSession: _closeCurrentSessionForCoordinator,
      pushToast: pushToast,
      localMediaProvider: mediaProvider is LocalFileMediaSourceProvider
          ? mediaProvider as LocalFileMediaSourceProvider
          : null,
      externalSubtitleMount: externalSubtitleMount,
      elapsedMs: watchElapsedMs,
      nowUtc: nowUtc,
      resolveStreamIdentity:
          streamIdentityResolver ?? binding.resolveStreamIdentity,
      readStreamPartition: binding.readStreamPartition,
      writeStreamPartition: binding.writeStreamPartition,
    );
    final providedWebViewSniffer = streamWebViewSniffer;
    _ownsStreamWebViewSniffer = providedWebViewSniffer == null;
    this.streamWebViewSniffer =
        providedWebViewSniffer ?? MethodChannelWebViewSniffer();
    _streamWebViewChallenge = ValueNotifier<WebViewChallengeEvent?>(null);
    _streamPlayPhase = ValueNotifier<StreamPlayPhaseState?>(null);
    streamSessionBinding = StreamSessionBinding(
      prefetcher: prefetcher,
      skipNonMainFeatureOnAutoNext: () =>
          _playbackPreferences.value.skipNonMainFeatureOnAutoNext,
      coordinator: multiSourcePlaybackCoordinator,
      onFeedback: (message) =>
          pushToast(message, kind: VelaToastKind.info),
      lookupLocalEpisode: _lookupLocalEpisode,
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
  late final StreamPartitionBinding streamPartitionBindingRef;
  late final StreamSessionBinding streamSessionBinding;
  late final StreamWebViewSniffer streamWebViewSniffer;
  late final bool _ownsStreamWebViewSniffer;
  late final ValueNotifier<WebViewChallengeEvent?> _streamWebViewChallenge;
  late final ValueNotifier<StreamPlayPhaseState?> _streamPlayPhase;
  late final DateTime Function() _nowUtc;
  PlaybackPreferences? _openPreferencesOverride;

  ValueListenable<WebViewChallengeEvent?> get streamWebViewChallenge =>
      _streamWebViewChallenge;

  ValueListenable<StreamPlayPhaseState?> get streamPlayPhase =>
      _streamPlayPhase;

  void _onStreamPlayPhaseChanged(StreamPlayPhaseState? phase) {
    if (_disposed) return;
    if (_streamPlayPhase.value == phase) return;
    _streamPlayPhase.value = phase;
  }

  Future<void> openStreamWebViewChallenge() =>
      streamSessionBinding.openWebViewChallengeWindow();

  Future<void> hideStreamWebViewChallenge() =>
      streamSessionBinding.hideWebViewChallengeWindow();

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
      if (pending == null ||
          pending.sessionId != event.sessionId ||
          pending.url != event.url) {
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
      if (current != null &&
          current.sessionId == event.sessionId &&
          current.url == event.url) {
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

  PlaybackPreferences _effectivePlaybackPreferences() =>
      _openPreferencesOverride ?? _playbackPreferences.value;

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
  final void Function(String title)? dismissToast;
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
  bool _streamTelemetryVideo = false;
  late final VoidCallback _streamTelemetryListener;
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

  bool _hasVideoOutputEvidence(PlaybackState state) {
    if (state.tracks.any((track) => track.type == TrackType.video)) {
      return true;
    }
    return _streamTelemetryVideo;
  }

  void _onOpeningSample(int generation, PlaybackState state) {
    if (!isCurrent(generation)) return;
    final streamItem =
        _currentItem?.kind == MediaSourceKind.communityExtension;
    final advanced = state.isPlaying && state.position > _backendStartPosition;
    final verifiedStream =
        streamItem && advanced && _hasVideoOutputEvidence(state);
    if (advanced && (!streamItem || verifiedStream)) {
      library?.timing.markFirstPlayback();
    }
    if (verifiedStream) {
      unawaited(streamSessionBinding.onVerifiedOutput(generation));
    }
    if (streamItem) {
      final failed = state.status == PlaybackStatus.error ||
          (state.status == PlaybackStatus.completed &&
              (state.errorMessage?.trim().isNotEmpty ?? false));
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

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => _openMediaItem(item, preferredSlot: preferredSlot, showToast: showToast);

  // Recents have no detail-page route token. Reuse the same read-only
  // catalog projection, including manual overrides and merge ambiguity.
  Future<LogicalEpisodeKey?> _lookupLocalEpisode(
    StreamPlayChapter chapter,
    int subjectId,
  ) async {
    final number = chapter.episodeNumber ?? chapter.query.episodeNumber;
    final movie = chapter.query.kind == StreamEpisodeKind.movie;
    if (!movie &&
        (chapter.query.kind != StreamEpisodeKind.episode ||
            chapter.isNonMainFeature ||
            number == null ||
            number <= 0)) {
      return null;
    }
    final binding = StreamLocalBinding(
      workspaceLibrary: workspaceLibraryCoordinator,
    );
    final chapters = await binding.localChaptersLoader(
      BangumiSubjectCandidate(
        id: subjectId,
        name: chapter.seriesTitle,
        nameCn: chapter.seriesTitle,
      ),
      const [],
      null,
    );
    final matches = chapters.where(
      (row) => row.kind == WorkChapterKind.main && row.episodeNumber == number,
    );
    if (_disposed || matches.length != 1) return null;
    final row = matches.single;
    final target = await binding.resolvePlaybackTarget(
      subjectId: subjectId,
      chapterKey: row.chapterKey,
      routeId: row.preferredRouteId,
    );
    return target?.logicalEpisodeKey;
  }

  Future<StreamSessionResult> openStreamPlay(StreamPlayIntent intent) async {
    if (_disposed) {
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.cancelled,
        message: '播放器已关闭',
      );
    }
    final result = await streamSessionBinding.play(intent);
    if (result.opened) {
      _clearStreamWebViewChallenge();
    } else if (!_disposed) {
      _reportStreamOpenFailure(result, retry: true);
    }
    return result;
  }

  Future<StreamSessionResult> retryStreamPlay() async {
    if (_disposed) {
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.cancelled,
        message: '播放器已关闭',
      );
    }
    final result = await streamSessionBinding.retryLast();
    if (!_disposed && !result.opened) {
      _reportStreamOpenFailure(result, retry: true);
    }
    return result;
  }

  void cancelPendingStreamPlay() => streamSessionBinding.cancelPending();

  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool showToast = true,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
  }) => _openLocalLogicalEpisode(
    episode,
    startPositionMs: startPositionMs,
    preferredSource: preferredSource,
    showToast: showToast,
    legacyBookmark: legacyBookmark,
    legacySourceKey: legacySourceKey,
  );

  Future<MultiSourcePlaybackResult> openSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    bool showToast = true,
  }) async {
    final startGeneration = _generation;
    final action = await workspaceLibraryCoordinator.resolveSeriesAction(
      seriesCanonicalId,
      isMovie: isMovie,
    );
    if (_disposed || _generation != startGeneration) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    switch (action.kind) {
      case SeriesPlaybackActionKind.openDrawer:
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.openDrawer,
          action: action,
        );
      case SeriesPlaybackActionKind.unavailable:
        final message = switch (action.reason) {
          PlaybackUnavailableReason.noPlayableSource => '没有可播放的片源',
          PlaybackUnavailableReason.ambiguousEpisode => '剧集信息不明确，无法播放',
          _ => '缺少可播放的剧集',
        };
        if (showToast) pushToast(message, kind: VelaToastKind.warning);
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.unavailable,
          action: action,
          message: message,
        );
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
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    var requestedStart = startPositionMs;
    var bookmark = legacyBookmark;
    var proofKey = legacySourceKey;
    PlaybackPreferences? preferenceOverride;
    final explicitResume = requestedStart != null && requestedStart > 0;
    final proof = await workspaceLibraryCoordinator
        .resolveLegacyLocalResumeSource(
          episode,
          preferredSource: explicitResume ? preferredSource : null,
          preferPreferredSource: explicitResume,
        );
    if (explicitResume && (proof != null || proofKey != null)) {
      bookmark = (positionMs: requestedStart, at: _nowUtc());
      proofKey ??= proof!.sourceKey;
      preferenceOverride = _playbackPreferences.value.copyWith(
        autoResumeLastPosition: true,
      );
      requestedStart = null;
    } else if (bookmark != null) {
      proofKey ??= proof?.sourceKey;
    } else if (proof?.positionMs != null && proof!.positionMs! > 0) {
      bookmark = (positionMs: proof.positionMs!, at: proof.at ?? _nowUtc());
      proofKey = proof.sourceKey;
    }
    _openPreferencesOverride = preferenceOverride;
    try {
      return await multiSourcePlaybackCoordinator.openLogicalEpisode(
        episode,
        startPositionMs: requestedStart,
        preferredSource: preferredSource,
        showToast: showToast,
        automatic: automatic,
        legacyBookmark: bookmark,
        legacySourceKey: proofKey,
      );
    } finally {
      _openPreferencesOverride = null;
    }
  }

  Future<void> _abortUnconfirmedStreamPlayback(
    int generation,
    Duration timeout,
  ) async {
    if (_disposed || !isCurrent(generation)) return;
    final bounded = timeout <= Duration.zero
        ? const Duration(milliseconds: 100)
        : timeout;
    try {
      await _closeCurrentSessionForCoordinator().timeout(bounded);
    } catch (_) {}
  }

  void _reportStreamOpenFailure(
    StreamSessionResult result, {
    required bool retry,
  }) {
    if (result.outcome == StreamSessionOutcome.cancelled ||
        result.outcome == StreamSessionOutcome.superseded) {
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

  Future<void> _openStreamRecentEntry(RecentWatchEntry entry) async {
    if (_disposed ||
        enhancementCoordinator.busy ||
        shutdown.updating ||
        shutdown.closing) {
      return;
    }
    final parsed = parseStreamRecentLocator(entry.locator);
    final entryEpisode = entry.episodeKey.trim();
    if (parsed == null ||
        (entryEpisode.isNotEmpty && entryEpisode != parsed.episodeKey)) {
      _reportStreamRecentFailure('最近观看记录无效，无法继续在线播放');
      return;
    }
    final episode = LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey);
    final repo = await _resolveStreamRecentRepository();
    if (_disposed) return;
    if (repo == null) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final snapshot = await _readStreamRecentRuleSnapshot(repo);
    if (_disposed) return;
    final rules = <CompiledStreamRule>[
      for (final source in snapshot.enabledSources)
        if (source.compiled.compatible &&
            (source.compiled.playReady || source.compiled.requiresWebview))
          source.compiled,
    ];
    if (rules.isEmpty) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final chapters = _buildStreamRecentChapters(
      entry,
      episode,
      metadata: await _resolveStreamRecentSubjectMetadata(entry, episode),
    );
    if (_disposed) return;
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode == episode) {
        selected = chapter;
        break;
      }
    }
    if (selected == null) {
      _reportStreamRecentFailure('未找到对应的完整章节，无法继续在线播放');
      return;
    }
    final intent = StreamPlayIntent(
      workId: episode.resolvedSeriesId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: rules,
      autoSelectSource: snapshot.autoSelectSource,
      explicitNearbyAttempt: false,
      automatic: false,
      isPlaying: false,
      startPositionMs: null,
      recentResumeGuard: _guardStreamRecentVersion,
      onVerifiedPlayback: _recordStreamRecentVerifiedPlayback,
    );
    await openStreamPlay(intent);
  }

  Future<SqliteLibraryRepository?> _resolveStreamRecentRepository() async {
    final direct = workspaceLibraryCoordinator.currentRepository;
    if (direct is SqliteLibraryRepository) return direct;
    try {
      final ensured = await workspaceLibraryCoordinator.ensureRepository();
      if (ensured is SqliteLibraryRepository) return ensured;
    } catch (_) {}
    try {
      final resolved = await library?.resolveRepository();
      if (resolved is SqliteLibraryRepository) return resolved;
    } catch (_) {}
    return null;
  }

  Future<StreamRuleBindingSnapshot> _readStreamRecentRuleSnapshot(
    SqliteLibraryRepository repo,
  ) async {
    try {
      final latest = await repo.latestStreamRuleSnapshot(
        kStreamSourceSnapshotScopeKey,
      );
      if (latest == null) return StreamRuleBindingSnapshot.empty();
      return StreamRuleBindingSnapshot.parseSnapshot(
        jsonEncode(latest.rules),
      );
    } catch (_) {
      return StreamRuleBindingSnapshot.empty();
    }
  }

  List<StreamPlayChapter> _buildStreamRecentChapters(
    RecentWatchEntry entry,
    LogicalEpisodeKey selected, {
    ({List<String> aliases, String? title, int? season})? metadata,
  }) {
    final candidates = <RecentWatchEntry>[];
    final seenLocators = <String>{};
    void addCandidate(RecentWatchEntry candidate) {
      if (!seenLocators.add(candidate.locator)) return;
      final parsed = parseStreamRecentLocator(candidate.locator);
      if (parsed == null || parsed.seriesId != selected.resolvedSeriesId) {
        return;
      }
      final episodeKey = candidate.episodeKey.trim();
      if (episodeKey.isNotEmpty && episodeKey != parsed.episodeKey) return;
      candidates.add(candidate);
    }

    addCandidate(entry);
    for (final item in playbackQueueCoordinator.historyStore.entries) {
      addCandidate(item);
    }
    final storedAliases = _streamRecentAliases(entry, candidates);
    final aliases = expandStreamSearchAliases(<String?>[
      ...?metadata?.aliases,
      ...storedAliases,
    ]);
    final season =
        metadata?.season ?? _streamRecentSeason(entry, candidates);
    final metadataTitle = metadata?.title?.trim();
    final seriesTitle =
        metadataTitle != null && metadataTitle.isNotEmpty
        ? metadataTitle
        : _streamRecentSeriesTitle(entry, candidates, aliases);
    final prepared = <({
      LogicalEpisodeKey episode,
      String title,
      StreamEpisodeKind kind,
      int? episodeNumber,
      RecentWatchEntry candidate,
    })>[];
    final seenEpisodes = <String>{};
    for (final candidate in candidates) {
      final parsed = parseStreamRecentLocator(candidate.locator)!;
      if (!seenEpisodes.add(parsed.episodeKey)) continue;
      final episode = LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey);
      final title = candidate.displayTitle.trim().isNotEmpty
          ? candidate.displayTitle.trim()
          : parsed.episodeKey;
      final claims = candidate.titleClaims;
      final kind = _streamRecentEpisodeKind(claims, title);
      final episodeNumber = kind == StreamEpisodeKind.movie
          ? null
          : (candidate.episodeNumber ?? claims.episodeNumber);
      prepared.add((
        episode: episode,
        title: title,
        kind: kind,
        episodeNumber: episodeNumber,
        candidate: candidate,
      ));
    }
    final seasonEpisodeOrdinals = buildSeasonEpisodeOrdinals(<({
      String key,
      int? episodeNumber,
      StreamEpisodeKind kind,
    })>[
      for (final item in prepared)
        (
          key: item.episode.episodeKey,
          episodeNumber: item.episodeNumber,
          kind: item.kind,
        ),
    ]);
    final chapters = <StreamPlayChapter>[];
    for (final item in prepared) {
      final episode = item.episode;
      final title = item.title;
      final kind = item.kind;
      final episodeNumber = item.episodeNumber;
      final relativeEpisodeNumber = season != null &&
              season >= 2 &&
              kind == StreamEpisodeKind.episode &&
              episodeNumber != null
          ? seasonEpisodeOrdinals[episode.episodeKey]
          : null;
      final seasonEpisodeNumber =
          relativeEpisodeNumber != null &&
                  relativeEpisodeNumber != episodeNumber
              ? relativeEpisodeNumber
              : null;
      chapters.add(
        StreamPlayChapter(
          episode: episode,
          subjectId: _streamRecentSubjectId(item.candidate, episode),
          query: StreamEpisodeQuery(
            aliases: aliases,
            seasonNumber: season,
            kind: kind,
            episodeNumber: episodeNumber,
            seasonEpisodeNumber: seasonEpisodeNumber,
            episodeTitle: title,
            segmentPart: StreamSegmentPart.none,
          ),
          displayTitle: title,
          seriesTitle: seriesTitle,
          seasonNumber: season,
          episodeNumber: episodeNumber,
          isNonMainFeature: kind != StreamEpisodeKind.episode,
          duration: item.candidate.duration > Duration.zero
              ? item.candidate.duration
              : null,
        ),
      );
    }
    chapters.sort((a, b) {
      final an = a.episodeNumber;
      final bn = b.episodeNumber;
      if (an != null && bn != null && an != bn) return an.compareTo(bn);
      if (an != null && bn == null) return -1;
      if (an == null && bn != null) return 1;
      return a.episode.episodeKey.compareTo(b.episode.episodeKey);
    });
    return List<StreamPlayChapter>.unmodifiable(chapters);
  }

  int? _streamRecentSubjectId(
    RecentWatchEntry entry,
    LogicalEpisodeKey episode,
  ) {
    final direct = entry.bangumiSubjectId;
    if (direct != null && direct > 0) return direct;
    final numeric = int.tryParse(episode.resolvedSeriesId);
    if (numeric != null && numeric > 0) return numeric;
    for (final raw in <String?>[
      entry.seriesKey,
      episode.resolvedSeriesId,
      entry.episodeKey,
    ]) {
      final match = RegExp(
        r'^bangumi:(\d+)(?::|$)',
      ).firstMatch(raw?.trim() ?? '');
      if (match == null) continue;
      final id = int.tryParse(match.group(1)!);
      if (id != null && id > 0) return id;
    }
    return null;
  }

  Future<({List<String> aliases, String? title, int? season})?>
  _resolveStreamRecentSubjectMetadata(
    RecentWatchEntry entry,
    LogicalEpisodeKey episode,
  ) async {
    if (_disposed || !displayInfoCoordinator.canInspectRecentBangumi) {
      return null;
    }
    var hasSeriesCore = _streamRecentHasSeriesCore(entry);
    if (!hasSeriesCore) {
      for (final other in playbackQueueCoordinator.historyStore.entries) {
        final parsed = parseStreamRecentLocator(other.locator);
        if (parsed == null || parsed.seriesId != episode.resolvedSeriesId) {
          continue;
        }
        if (_streamRecentHasSeriesCore(other)) {
          hasSeriesCore = true;
          break;
        }
      }
    }
    if (hasSeriesCore) return null;
    final subjectId = _streamRecentSubjectId(entry, episode);
    if (subjectId == null) return null;
    final abort = Completer<void>();
    try {
      final lookup = await displayInfoCoordinator
          .lookupRecentBangumiSubject(subjectId, abortTrigger: abort.future)
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () {
              if (!abort.isCompleted) abort.complete();
              return null;
            },
          );
      final subject = lookup?.subject;
      if (subject == null) return null;
      final rawNames = <String?>[
        subject.nameCn,
        subject.name,
        ...subject.aliases,
      ];
      final names = expandStreamSearchAliases(rawNames);
      if (names.isEmpty) return null;
      final subjectTitle = subject.nameCn.trim().isNotEmpty
          ? subject.nameCn.trim()
          : subject.name.trim().isNotEmpty
          ? subject.name.trim()
          : names.last;
      return (
        aliases: names,
        title: subjectTitle,
        season: MediaTitleSanitizer.extractSeasonHint(
          rawNames.whereType<String>().join(' '),
        ),
      );
    } catch (_) {
      if (!abort.isCompleted) abort.complete();
      return null;
    }
  }

  Future<String?> _guardStreamRecentVersion(StreamIdentity identity) async {
    final asset = identity.assetRevision;
    if (asset == null || asset.trim().isEmpty) return null;
    final repo = await _resolveStreamRecentRepository();
    if (repo == null) return null;
    try {
      final own = await repo.readStreamProgress(identity);
      if (own != null) return null;
      final existing = await repo.readStreamContinueProgress(identity.episode);
      if (existing == null) return null;
      if (existing.positionMs <= 0 && !existing.completed) return null;
      final oldSource = existing.sourceKey;
      if (oldSource == null || oldSource != identity.sourceKey) return null;
      return '播放版本已变化，无法安全沿用上次断点，请从头播放或重新选择播放来源';
    } catch (_) {
      return null;
    }
  }

  Future<void> _recordStreamRecentVerifiedPlayback(
    String ruleId,
    String ruleVersion,
    Uri _,
  ) async {
    final repo = await _resolveStreamRecentRepository();
    if (repo == null) return;
    try {
      await StreamSourceSnapshotBinding(
        repositoryResolver: () async => repo,
        clock: () => _nowUtc(),
      ).recordVerifiedPlayback(
        ruleId: ruleId,
        ruleVersion: ruleVersion,
        playedAt: _nowUtc(),
      );
    } catch (_) {}
  }

  void _reportStreamRecentFailure(String message) {
    pushToast(
      '在线播放失败',
      subtitle: message,
      kind: VelaToastKind.error,
    );
  }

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
    // Direct URLs can arrive via the file entry point. History also relies
    // on the kind to decide whether it should stat a local file revision.
    if (item.kind == MediaSourceKind.localFile &&
        DanmakuSessionCoordinator.isOnline(item)) {
      item = MediaItem(
        id: item.id,
        providerId: item.providerId,
        kind: MediaSourceKind.communityExtension,
        displayTitle: item.displayTitle,
        locator: item.locator,
        duration: item.duration,
        episodeIdentity: item.episodeIdentity,
        metadata: item.metadata,
      );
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
    if (recent != null && !DanmakuSessionCoordinator.isOnline(item)) {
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
    await streamSessionBinding.prepareForMediaOpen();
    if (!isCurrent(generation) ||
        !operationCurrent() ||
        shutdown.updating ||
        shutdown.closing) {
      _finishOpening();
      return false;
    }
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
          final resolvedSeriesId = resolved == null
              ? null
              : DanmakuSessionCoordinator.seriesIdFor(
                  item,
                  _currentIdentity ?? resolved,
                );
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
        if (!isCurrent(generation) ||
            sourceContext?.isCurrentOperation() == false) {
          return;
        }
        void loadDanmaku() {
          if (isCurrent(generation)) {
            danmakuSessionCoordinator.loadForCurrent(item, generation);
          }
        }

        if (sourceContext != null &&
            item.kind == MediaSourceKind.communityExtension) {
          unawaited(
            streamSessionBinding.whenVerifiedOutput(generation, loadDanmaku),
          );
        } else {
          loadDanmaku();
        }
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
    final localProvider =
        !DanmakuSessionCoordinator.isOnline(item) &&
            provider is LocalFileMediaSourceProvider &&
            item.kind == MediaSourceKind.localFile
        ? provider
        : null;
    if (!isCurrent(generation)) return null;

    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return null;
    // Activate the incoming tracker only after saving the outgoing item.
    sourceContext?.onGenerationAssigned(generation);
    if (sourceContext != null &&
        item.kind == MediaSourceKind.communityExtension) {
      _streamTelemetryVideo = false;
      await streamSessionBinding.onStreamGenerationAssigned(
        generation,
        startPositionMs: sourceContext.startPositionMs,
      );
      if (!isCurrent(generation)) return null;
    }

    if (sourceContext != null) {
      final logicalId = sourceContext.logicalEpisode.resolvedSeriesId;
      final seriesId = DanmakuSessionCoordinator.isOnline(item)
          ? DanmakuSessionCoordinator.seriesIdFor(item, item.episodeIdentity)
          : logicalId;
      await seriesPreferenceCoordinator.prepareForSeries(
        seriesId: seriesId,
        generation: generation,
        preloadedPreference: seriesId == logicalId
            ? sourceContext.preloadedPreference
            : null,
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
    if (localProvider != null && localQueue == null && sourceContext == null) {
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
        (provider is LocalFileMediaSourceProvider &&
                DanmakuSessionCoordinator.isOnline(item)
            ? MediaOpenRequest(uri: item.locator)
            : await provider.resolvePlayable(item));
    if (!isCurrent(generation)) return null;
    final preferences = _playbackPreferences.value;
    final localResume =
        sourceContext == null &&
        item.kind == MediaSourceKind.localFile &&
        !DanmakuSessionCoordinator.isOnline(item);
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
    if (DanmakuSessionCoordinator.isOnline(item)) return Future.value(identity);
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

  Future<void> closeMedia() => _closeMedia(fromCoordinator: false);

  Future<void>? _coordinatorCloseFuture;

  Future<void> _closeCurrentSessionForCoordinator() {
    final existing = _coordinatorCloseFuture;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _closeMedia(fromCoordinator: true).whenComplete(() {
      if (identical(_coordinatorCloseFuture, future)) {
        _coordinatorCloseFuture = null;
      }
    });
    _coordinatorCloseFuture = future;
    return future;
  }

  Future<void> _closeMedia({required bool fromCoordinator}) {
    if (_disposed || shutdown.updating || shutdown.closing) {
      return Future<void>.value();
    }
    if (!fromCoordinator) {
      streamSessionBinding.cancelPending();
    }
    multiSourcePlaybackCoordinator.cancelPendingOpen();
    playbackQueueCoordinator.clearQueue();
    final generation = _beginClose();
    return enqueue(
      () => _executeClose(
        generation,
        preserveQueue: false,
        fromCoordinator: fromCoordinator,
      ),
    );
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
  Future<void> _executeClose(
    int generation, {
    required bool preserveQueue,
    bool fromCoordinator = false,
  }) async {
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
      () => streamSessionBinding.releaseForClose(
        cancelPending: !fromCoordinator,
        clearContext: !fromCoordinator,
      ),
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
