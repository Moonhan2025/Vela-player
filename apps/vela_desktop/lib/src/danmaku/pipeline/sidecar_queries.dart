import 'package:vela_core/vela_core.dart';

import '../danmu_api_sidecar_client.dart';
import '../danmu_match_service.dart';
import '../danmu_search_service.dart';
import 'archive_restore.dart';
import 'pipeline_models.dart';
import 'timeline_engine.dart';

mixin SidecarQueries on ArchiveRestore {
  bool? _playbackAllowsRemote;
  bool _lowMemoryMode = false;
  int _measuredDurationSeconds = 0;
  void recordSessionDuration(Duration value) => _measuredDurationSeconds = value.inSeconds;

  bool get hasSidecarClient => sidecarClient?.isConfigured == true;

  SidecarLifecycle? get sidecarLifecycle => sidecarClient;

  Stream<SidecarLifecycleState> get sidecarStateChanges =>
      sidecarClient?.stateChanges ?? const Stream.empty();

  /// Last sidecar launch/probe error (empty when healthy).
  String get sidecarLastError => sidecarLifecycle?.lastError ?? '';

  /// Path of the sidecar stdout/stderr mirror, when the client spawned it.
  String get sidecarLogPath => sidecarLifecycle?.sidecarLogPath ?? '';

  /// Whether automatic HTTP matching is allowed for this playback session.
  bool get canQuerySidecar =>
      !disposed &&
      hasSidecarClient &&
      (_playbackAllowsRemote ?? !hasRuntimeSettings) &&
      lowMemoryMode != true;

  /// Called by the playback owner when media or danmaku visibility changes.
  ///
  /// Under Ruling 1A, becoming active never unconditionally starts the sidecar;
  /// offline archives are consulted first and Node starts only when a network
  /// request is actually required.
  Future<void> updatePlaybackActivity({
    required bool mediaActive,
    required bool danmakuEnabled,
  }) async {
    if (disposed) return;
    final allowsRemote = mediaActive && danmakuEnabled;
    if (_playbackAllowsRemote == allowsRemote) return;
    _playbackAllowsRemote = allowsRemote;
    if (!allowsRemote) {
      await sidecarClient?.stop();
    }
  }

  /// Applies preferences from the same store that owns playback settings.
  ///
  /// Under Ruling 1A, exiting low-memory mode never unconditionally warms up
  /// the sidecar.
  Future<void> refreshRuntimePreferences() async {
    if (disposed) return;
    final lowMemory = lowMemoryMode ?? false;
    if (_lowMemoryMode == lowMemory) return;
    _lowMemoryMode = lowMemory;
    sidecarClient?.setLowMemoryMode(lowMemory);
    if (lowMemory) {
      await sidecarClient?.stop();
    }
  }

  /// Starts (or reuses) the local sidecar process. Returns false when it never
  /// became reachable, so the C2 coordinator can skip its remote phase.
  Future<bool> ensureSidecarAvailable() async {
    final lifecycle = sidecarLifecycle;
    if (lifecycle == null || !canQuerySidecar) return false;
    return await lifecycle.ensureSidecarAvailable() && canQuerySidecar;
  }

  /// Fetches one already-bound episode id, capped by [timeoutOverride] (the
  /// caller's remaining C2 budget).
  Future<List<DanmakuComment>> fetchSidecarComments(
    int episodeId, {
    DanmuMatchRun? execution,
    String? serverUrl,
    Duration? timeoutOverride,
  }) async {
    final client = sidecarClient;
    if (client == null || !canQuerySidecar) {
      return const <DanmakuComment>[];
    }
    return client.fetchCommentsByEpisodeId(
      episodeId,
      execution: execution,
      sourceId: 'danmu_api',
      server: serverUrl,
      timeoutOverride: timeoutOverride,
    );
  }

  /// Runs the automatic hash/filename match, capped by [deadlineOverride].
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) async {
    final client = sidecarClient;
    if (client == null || !canQuerySidecar) return null;
    return client.matchAndFetch(
      execution: execution,
      sourceId: 'danmu_api',
      fileName: fileName,
      fileHash16Mb: fileHash16Mb,
      fileSizeBytes: fileSizeBytes,
      videoDurationSeconds: matchSeconds(context),
      fallbackTitle: fallbackTitle,
      fallbackEpisodeNumber: fallbackEpisodeNumber,
      fallbackSeasonNumber: seasonForEpisode(activeEpisodeKey),
      context: context,
      deadlineOverride: deadlineOverride,
    );
  }

  /// Fetches episode danmaku directly for a series-bound bangumi without
  /// running anime search.
  Future<DanmuMatchFetchResult?> fetchSeriesBoundSidecarEpisode({
    DanmuMatchRun? execution,
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    final client = sidecarClient;
    if (client == null || !canQuerySidecar) return null;
    return client.fetchEpisodeByBangumiId(
      execution: execution,
      sourceId: 'danmu_api',
      bangumiId: bangumiId,
      episodeNumber: episodeNumber,
      bangumiTitle: bangumiTitle,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      deadlineOverride: deadlineOverride,
    );
  }

  /// Searches anime candidates from the configured `danmu_api` sidecar.
  ///
  /// [onPartialResults] is forwarded verbatim to
  /// [DanmuApiSidecarClient.searchAnime], which emits one batch per endpoint as
  /// soon as that endpoint settles.
  Future<List<DanmuAnimeSearchResult>> searchSidecarAnime(
    String keyword, {
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final client = sidecarClient;
    final run = query ?? DanmuManualQuery();
    if (!await _prepareQuery(client, run) || client == null || !run.active) return const [];
    final results = await client.searchAnime(
      keyword,
      query: run,
      onPartialResults: onPartialResults,
    );
    if (run.active && !run.failed && !run.timedOut && !run.rateLimited && run.cooldownMs == 0) {
      await client.readSearchHealth(run);
    }
    return results;
  }

  Future<bool> _prepareQuery(DanmuApiSidecarClient? client, DanmuManualQuery run) async {
    if (client == null || !await _ensureManualSidecar(client)) {
      run.startupFailure = client?.lastFailureKind ?? SidecarFailureKind.launch;
      return false;
    }
    run.preparing = false;
    run.sidecarSessionId = client.sidecarSessionId;
    run.missingCapabilities = client.missingCapabilities;
    run.unprotected = client.unhardenedSidecarDetected;
    run.unknownProtection =
        client.state == SidecarLifecycleState.external &&
        const {'127.0.0.1', '::1', 'localhost'}.contains(Uri.tryParse(client.baseEndpoint)?.host);
    return true;
  }

  Future<bool> _ensureManualSidecar(DanmuApiSidecarClient client) async {
    if (disposed || !client.isConfigured) return false;
    client.setLowMemoryMode(lowMemoryMode ?? false);
    return await client.ensureSidecarAvailable() && !disposed;
  }

  /// Fetches episodes for [bangumiId] from the endpoint that produced the
  /// search result (falls back to the primary sidecar).
  Future<List<DanmuEpisodeInfo>> fetchSidecarEpisodes(
    String bangumiId, {
    String? serverUrl,
    DanmuManualQuery? query,
  }) async {
    final client = sidecarClient;
    final run = query ?? DanmuManualQuery();
    if (!await _prepareQuery(client, run) || client == null || !run.active) return const [];
    return client.fetchBangumiEpisodes(bangumiId, server: serverUrl, query: run);
  }

  /// Fetches and binds a manually selected episode from `danmu_api`.
  Future<DanmakuLoadResult> bindSidecarEpisode({
    DanmuMatchRun? execution,
    required String episodeKey,
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
    Duration? mediaDuration,
  }) async {
    final revision = episodeRevision;
    advanceBindingRevision();
    final fence = currentFence;
    final effectiveCanonicalId = normalizeCanonicalId(
      pendingMediaCanonicalId ?? activeMediaCanonicalId,
      episodeKey,
    );
    if (mediaDuration != null && mediaDuration > Duration.zero) {
      this.mediaDuration = mediaDuration;
    }
    final client = sidecarClient;
    if (client != null && await _ensureManualSidecar(client) && isCurrentLoad(revision, fence)) {
      final session = client.sidecarSessionId;
      if (execution?.sidecarSessionId != null && !identical(execution!.sidecarSessionId, session)) {
        return discardedLoad(episodeKey);
      }
      execution?.sidecarSessionId = session;
      final comments = await client.fetchCommentsByEpisodeId(
        episodeId,
        execution: execution,
        sourceId: 'danmu_api',
        server: serverUrl,
      );
      if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);
      if (comments.isNotEmpty && identical(client.sidecarSessionId, session)) {
        execution?.onBindingReady?.call();
        return applyRemoteArchiveComments(
          manualBinding: true,
          episodeKey: episodeKey,
          mediaCanonicalId: effectiveCanonicalId,
          expectedFence: fence,
          comments: comments,
          label: label,
          serverUrl: serverUrl ?? '',
          serverLabel: serverLabel ?? '',
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
        );
      }
    }
    // An existing pool cannot stand in for the requested manual episode.
    return discardedLoad(episodeKey);
  }

  /// Fetches danmaku for a validated public direct URL, inserts it into
  /// [sourceId] (preserving per-source offsets), rebuilds the timeline, and
  /// archives the raw stream with safe platform metadata only.
  Future<DanmuDirectUrlFetchResult> loadCommentsByDirectUrl(
    String rawUrl, {
    required String episodeKey,
    String? mediaCanonicalId,
    String sourceId = 'danmu_api',
    Duration? timeoutOverride,
    bool bumpBindingRevision = true,
  }) async {
    final validation = DanmakuDirectUrlPolicy.validate(rawUrl);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: validation.errorCode ?? 'invalid_direct_url',
      );
    }
    final client = sidecarClient;
    if (client == null || !client.isConfigured) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'sidecar_unconfigured',
      );
    }

    final revision = episodeRevision;
    if (bumpBindingRevision) {
      advanceBindingRevision();
    }
    final fence = currentFence;
    final effectiveCanonicalId = normalizeCanonicalId(
      mediaCanonicalId ?? activeMediaCanonicalId,
      episodeKey,
    );

    if (!await _ensureManualSidecar(client)) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'sidecar_unavailable',
      );
    }
    if (!isCurrentLoad(revision, fence)) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'superseded',
      );
    }

    final result = await client.fetchCommentsByDirectUrl(
      rawUrl,
      sourceId: sourceId,
      timeoutOverride: timeoutOverride,
    );
    if (!isCurrentLoad(revision, fence)) {
      return DanmuDirectUrlFetchResult(
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
        isRebuildable: result.isRebuildable,
        serverUrl: result.serverUrl,
        serverLabel: result.serverLabel,
        errorCode: 'superseded',
      );
    }

    if (result.isSuccess && result.comments.isNotEmpty) {
      final safeLabel = (result.canonicalTargetKey ?? '').isNotEmpty
          ? '${result.platformId ?? 'direct'} · ${result.canonicalTargetKey}'
          : '${result.platformId ?? '直链'} 弹幕';
      await applyRemoteArchiveComments(
        episodeKey: episodeKey,
        mediaCanonicalId: effectiveCanonicalId,
        expectedFence: fence,
        comments: result.comments,
        label: safeLabel,
        serverUrl: result.serverUrl,
        serverLabel: result.serverLabel,
        sourceId: sourceId,
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
      );
    }
    return result;
  }

  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required DanmuSearchContext context,
  }) async {
    if (!canQuerySidecar || disposed) return null;
    return sidecarClient?.fetchSupplementFor(
      primary,
      fileName: fileName,
      fallbackTitle: fallbackTitle,
      episodeNumber: episodeNumber,
      seasonNumber: seasonNumber,
      extraTitles: context.aliases,
      context: context,
      sourceId: 'danmu_api',
    );
  }

  // All automatic publication paths share the same decision. A confirmed
  // single episode may need a fresh film search after a zero-duration probe.
  Future<DanmuMatchFetchResult?> reviewAutomaticMatch(
    DanmuMatchFetchResult? result,
    DanmuSearchContext context,
    int? episode, {
    required bool Function() current,
    Future<int>? measurement,
    Duration Function()? remaining,
    Future<DanmuMatchFetchResult?> Function()? retryFeature,
  }) async {
    if (!current()) return null;
    final single =
        context.online &&
        context.complete &&
        context.singleFeature &&
        !context.vetoesFeature(episode);
    final timed =
        result != null &&
        result.verifiedFeature &&
        DanmuMatchService.featureDuration(result) != null;
    var seconds = matchSeconds(context);
    if (timed || (single && result?.verifiedFeature != true)) {
      if (seconds <= 0 && measurement != null && remaining != null) {
        final budget = remaining();
        if (budget <= Duration.zero) return null;
        seconds = await measurement.timeout(budget, onTimeout: () => 0);
      }
      if (!current() || seconds <= 0) return null;
    }
    final needsFilm = single && seconds >= 2700;
    if (needsFilm && result?.verifiedFeature != true && retryFeature != null) {
      result = await retryFeature();
    }
    if (!current() || result == null) return null;
    if (result.promotion != null && seconds > 0) {
      result = await DanmuMatchService.recheckPromotion(result, seconds, current);
      if (!current() || result == null) return null;
    }
    final required = needsFilm ? true : context.requiredFeature(episode);
    if (required != null && required != result.verifiedFeature) return null;
    if (result.verifiedFeature &&
        !DanmuSearchService.featureDurationAgrees(
          DanmuMatchService.featureDuration(result),
          seconds,
        )) {
      return null;
    }
    return result;
  }
}

extension SidecarAccess on SidecarQueries {
  void pauseRemoteQueries() {
    if (_playbackAllowsRemote != null) _playbackAllowsRemote = false;
  }

  int matchSeconds(DanmuSearchContext? context) =>
      context?.online == true || _measuredDurationSeconds > 0
      ? _measuredDurationSeconds
      : mediaDuration.inSeconds;
}

// A library series can store several seasons under the newest display
// title. Only use structured keys, never digits from opaque file IDs.
int? seasonForEpisode(String? key) {
  final match = RegExp(r'^s(\d+)e\d+$', caseSensitive: false).firstMatch(key ?? '');
  return match == null ? null : int.tryParse(match[1]!);
}
