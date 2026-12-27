import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmu_match_service.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';
import '../../media/bangumi/index.dart';

import 'binding_evidence.dart';
import 'danmaku_preferences.dart';
import 'session_lifecycle.dart';
import 'source_settings.dart';

enum _RefreshKind { partial, extra, stale }

/// Immutable arguments for one archive refresh. The lookup key and the
/// restore decision can identify different namespaces for the same episode.
typedef ArchiveRefresh = ({
  VelaDanmakuPipeline pipeline,
  MediaItem item,
  int sessionGeneration,
  DanmakuVersionFence fence,
  OfflineArchiveRestoreDecision decision,
  DanmakuBindingKey bindingKey,
  String seriesKey,
  String fileName,
  MediaEpisodeIdentity? identity,
  int fileSizeBytes,
  String mediaTitle,
  int? episodeNumber,
  DanmuSearchContext context,
});

/// Handles missing and stale sources, late identity evidence and optional
/// sparse-pool enrichment after the initial publication.
final class ArchiveAndRecovery {
  ArchiveAndRecovery(this._session, this._evidence, this._preferences, this._sources, this._offerSearch);

  final SessionLifecycle _session;
  final BindingEvidence _evidence;
  final DanmakuPreferences _preferences;
  final SourceSettings _sources;
  final void Function(VelaDanmakuPipeline, DanmakuBindingKey, bool Function()) _offerSearch;
  int _danmakuBangumiRetryGeneration = -1;
  ({int load, int binding})? _supplementAttempt;
  bool _supplementPending = false;
  void Function(Duration)? _recheckSupplement;

  void retireSupplement() {
    _supplementPending = false;
    _recheckSupplement = null;
  }

  void checkDuration(Duration duration) {
    final recheck = _recheckSupplement;
    if (duration > Duration.zero && recheck != null) {
      _recheckSupplement = null;
      recheck(duration);
    }
  }

  void allowSupplementRetry() {
    if (!_supplementPending) _supplementAttempt = null;
  }

  DanmuMatchRun _archiveRun(ArchiveRefresh request) {
    final run = DanmuMatchRun(
      isCurrent: () => _session.isCurrent(request.sessionGeneration) && request.pipeline.matchesFence(request.fence),
    );
    if (_session.bindings.get(request.bindingKey)?.isManual != true &&
        _evidence.seriesFor(request.seriesKey, request.context)?.isManual != true) {
      DanmuMatchService.guardAutomaticLookup(
        run,
        request.context,
        request.episodeNumber,
        seconds: () => _session.measuredSeconds,
      );
    }
    return run;
  }

  // Stale entries use the restored namespace. Always check manual bindings
  // against the active key, even when that namespace differs.
  Future<bool> _refresh(
    ArchiveRefresh request,
    Set<String> sourceIds, {
    required _RefreshKind kind,
    DanmakuEpisodeBinding? boundEpisode,
    Duration? budget,
  }) {
    final opportunistic = kind == _RefreshKind.stale;
    final extra = kind == _RefreshKind.extra;
    final key = opportunistic ? request.decision.bindingKey : request.bindingKey;
    return request.pipeline.refreshArchiveSources(
      execution: extra ? null : _archiveRun(request),
      sourceIds: sourceIds,
      isOpportunistic: opportunistic,
      fence: request.fence,
      episodeKey: key.episodeKey,
      mediaCanonicalId: key.mediaCanonicalId,
      boundEpisode: extra
          ? boundEpisode
          : (request.bindingKey.isValid ? _session.bindings.get(request.bindingKey) : null),
      seriesBinding: _evidence.seriesFor(request.seriesKey, request.context),
      fileName: request.fileName,
      fileHash16Mb: request.identity?.partialFileHash16Mb,
      fileSizeBytes: request.fileSizeBytes,
      mediaTitle: request.mediaTitle,
      episodeNumber: request.episodeNumber,
      context: request.context,
      timeoutOverride: budget,
      allowSidecarWakeup: kind == _RefreshKind.partial,
    );
  }

  Future<void> fetchPartialMissingSources(ArchiveRefresh request, Duration budget) async {
    if (budget <= Duration.zero ||
        request.decision.missingEnabledSourceIds.isEmpty ||
        !_session.isCurrent(request.sessionGeneration) ||
        !request.pipeline.matchesFence(request.fence)) {
      return;
    }
    await _refresh(request, request.decision.missingEnabledSourceIds, kind: _RefreshKind.partial, budget: budget);
    if (_session.isCurrent(request.sessionGeneration) &&
        request.pipeline.matchesFence(request.fence) &&
        request.decision.staleSourceIds.isNotEmpty) {
      unawaited(triggerOpportunisticSwrRefresh(request));
    }
  }

  void scheduleExtraMissingAndStaleRefresh(
    ArchiveRefresh request,
    Duration budget, {
    DanmakuEpisodeBinding? boundEpisode,
  }) {
    if (budget <= Duration.zero) return;
    final extraMissing = request.decision.missingEnabledSourceIds.where((id) => id != 'danmu_api').toSet();
    if (extraMissing.isNotEmpty) {
      unawaited(_refresh(request, extraMissing, kind: _RefreshKind.extra, boundEpisode: boundEpisode, budget: budget));
    }
    if (request.decision.staleSourceIds.isNotEmpty) {
      unawaited(triggerOpportunisticSwrRefresh(request));
    }
  }

  Future<void> triggerOpportunisticSwrRefresh(ArchiveRefresh request) async {
    if (request.decision.staleSourceIds.isEmpty ||
        !_session.isCurrent(request.sessionGeneration) ||
        !request.pipeline.matchesFence(request.fence)) {
      return;
    }
    final load = _session.autoLoad.currentGeneration;
    final refreshed = await _refresh(request, request.decision.staleSourceIds, kind: _RefreshKind.stale);
    if (refreshed &&
        request.pipeline.matchesFence(request.fence) &&
        request.pipeline.sidecarLifecycle?.state == SidecarLifecycleState.running) {
      await supplementIfSparse(request.pipeline, request.item, request.bindingKey, request.sessionGeneration, load);
    }
  }

  // Probe real readiness before offering search. A configured sidecar
  // alone does not imply a reachable endpoint.
  Future<void> promptManualDanmakuSearchWhenSidecarReady({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required int generation,
    required int sessionGeneration,
    DanmakuEpisodeBinding? originalManual,
    DanmuMatchRun? failedRun,
    ({DanmakuSeriesBinding binding, int target})? mapped,
    bool canRecoverFromWarmupTimeout = false,
    String seriesKey = '',
    required DanmakuBindingKey bindingKey,
    String fileName = '',
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String mediaTitle = '',
    int? episodeNumber,
    String parsedTitle = '',
  }) async {
    final fence = pipeline.currentFence;
    bool current() =>
        _session.isCurrent(sessionGeneration) &&
        _session.item?.locator == item.locator &&
        generation == _session.autoLoad.currentGeneration &&
        pipeline.matchesFence(fence) &&
        pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        !hasMatchedRemoteDanmaku(pipeline);
    if (!current()) return;
    final bound = _session.bindings.get(bindingKey);
    final series = mapped?.binding;
    final context = searchTitlesFor(item, _session.identity, _session.displayInfo(item, _session.identity));
    bool unchanged() =>
        current() &&
        identical(_session.bindings.get(bindingKey), bound) &&
        _evidence.mappedSeries(seriesKey, context, episodeNumber) == mapped;
    Future<void> retry(DanmuMatchRun run) async {
      if (!await pipeline.ensureSidecarAvailable().timeout(
            _session.autoLoad.budgets.sidecarReadyBudget,
            onTimeout: () => false,
          ) ||
          !run.active) {
        return;
      }
      final budget = _session.autoLoad.budgets.totalRemoteBudget;
      final result = bound == null
          ? await _evidence.runSeriesOrTitleDanmakuMatch(
              execution: run,
              pipeline: pipeline,
              seriesKey: seriesKey,
              fileName: fileName,
              fileHash16Mb: fileHash16Mb,
              fileSizeBytes: fileSizeBytes,
              mediaTitle: mediaTitle,
              episodeNumber: episodeNumber,
              context: context,
              budget: budget,
            )
          : await _evidence.fetchBinding(pipeline, bound, run, budget);
      if (!run.active || result == null || result.comments.isEmpty) return;
      if (bound?.isManual == true || (bound == null && series?.isManual == true)) {
        await pipeline.applyRemoteArchiveComments(
          expectedFence: fence,
          episodeKey: bindingKey.episodeKey,
          comments: result.comments,
          label: result.label,
          serverUrl: result.serverUrl,
          serverLabel: result.serverLabel,
          episodeId: result.episodeId,
          bangumiId: result.bangumiId,
          bangumiTitle: result.bangumiTitle,
        );
      } else {
        await _applyRecoveredRemoteDanmaku(
          pipeline: pipeline,
          fence: fence,
          item: item,
          sessionGeneration: sessionGeneration,
          bindingKey: bindingKey,
          fallbackTitle: parsedTitle,
          context: context,
          episodeNumber: episodeNumber,
          matched: result,
          generation: generation,
          retryRun: run,
        );
      }
    }

    if (_session.rateLimitedGeneration == generation) {
      final until = failedRun?.retryAt;
      final scheduled = until != null && _session.recoverAfterQuota(until, unchanged, retry);
      _sources.reportRateLimit(series: series != null, episode: bound != null, scheduled: scheduled);
      return;
    }
    final tls = failedRun?.failureCode == 'tls_failed';
    if (tls || (series?.isManual == true && bound == null && !canRecoverFromWarmupTimeout)) {
      _sources.reportFetchFailure(tls: tls, series: series != null, episode: bound != null);
      return;
    }
    if (_session.bindings.get(bindingKey)?.isManual == true) {
      if (canRecoverFromWarmupTimeout && originalManual != null) {
        bool unchanged() {
          final now = _session.bindings.get(bindingKey);
          return current() &&
              now?.isManual == true &&
              now?.serverUrl == originalManual.serverUrl &&
              now?.episodeId == originalManual.episodeId;
        }

        try {
          if (await pipeline.ensureSidecarAvailable() && unchanged()) {
            final recovered = await _evidence.fetchBinding(
              pipeline,
              originalManual,
              _session.startMatch(unchanged),
              _session.autoLoad.budgets.totalRemoteBudget,
            );
            if (!unchanged()) return;
            if (recovered != null && recovered.comments.isNotEmpty) {
              await pipeline.applyRemoteComments(
                episodeKey: bindingKey.episodeKey,
                comments: recovered.comments,
                label: originalManual.label,
                serverUrl: originalManual.serverUrl,
                serverLabel: originalManual.serverLabel,
                episodeId: recovered.episodeId,
              );
              return;
            }
          }
        } catch (_) {
          // Keep the original manual binding on every failure.
        }
        if (!unchanged()) return;
      }
      _sources.reportManualFetchFailure();
      return;
    }
    // Fast path: the launch/probe already failed earlier in this load, so the
    // dialog must stay closed and no extra network work is needed.
    final reachable = pipeline.sidecarLastError.trim().isEmpty && await pipeline.ensureSidecarAvailable();

    if (!current() || _session.bindings.get(bindingKey)?.isManual == true) return;

    if (!reachable) {
      if (!_sources.reportStartupFailure()) _sources.notifyStartupFailure();
      return;
    }

    if (canRecoverFromWarmupTimeout) {
      final context = searchTitlesFor(item, _session.identity, _session.displayInfo(item, _session.identity));
      final effectiveTitle = context.aliases.isNotEmpty ? context.aliases.first : mediaTitle;
      final execution = _session.startMatch(current);
      final startedWithoutDuration = !_session.firstMeasured.isCompleted;
      final recovered = await _evidence.runSeriesOrTitleDanmakuMatch(
        execution: execution,
        pipeline: pipeline,
        seriesKey: seriesKey,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: effectiveTitle,
        episodeNumber: episodeNumber,
        context: context,
        budget: _session.autoLoad.budgets.totalRemoteBudget,
      );
      if (!current() || _session.bindings.get(bindingKey)?.isManual == true) return;
      if (execution.rateLimited) _session.markRateLimited(generation);
      // A zero-duration probe may have had no eligible film candidate yet.
      final provisional = recovered != null && recovered.comments.isNotEmpty ? recovered : null;
      if (provisional != null || (startedWithoutDuration && !execution.rateLimited)) {
        await _applyRecoveredRemoteDanmaku(
          pipeline: pipeline,
          item: item,
          sessionGeneration: sessionGeneration,
          bindingKey: bindingKey,
          fence: fence,
          fallbackTitle: parsedTitle,
          matched: provisional,
          context: context,
          episodeNumber: episodeNumber,
          generation: generation,
        );
        if (!current() || _session.bindings.get(bindingKey)?.isManual == true) return;
      }
    }

    if (_sources.reportStartupFailure()) return;
    if (_session.rateLimitedGeneration == generation) {
      _sources.reportRateLimit();
      return;
    }
    _offerSearch(pipeline, bindingKey, current);
  }

  Future<void> retryWithDisplayInfo({
    MediaEpisodeIdentity? previous,
    required MediaDisplayInfo info,
    required String rawPath,
  }) async {
    final pipeline = _session.pipeline;
    if (_session.disposed || pipeline is! VelaDanmakuPipeline || !pipeline.isSourceEnabled('danmu_api')) {
      return;
    }
    final item = _session.item;
    if (item == null || normalizeLocator(item.locator) != normalizeLocator(rawPath)) {
      return;
    }
    if (!_session.loadStarted) {
      // `loadDanmakuForCurrent` has not started yet and will include the
      // resolved Bangumi/manual titles directly in its initial match.
      return;
    }

    final sessionGen = _session.generation;
    await _session.pendingLoad;
    if (!_session.isCurrent(sessionGen) || !_session.loadStarted || _session.item?.locator != item.locator) {
      return;
    }
    final gen = _session.autoLoad.currentGeneration;
    if (_danmakuBangumiRetryGeneration == gen ||
        _session.rateLimitedGeneration == gen ||
        !pipeline.canQuerySidecar ||
        !pipeline.isSourceEnabled('danmu_api')) {
      return;
    }
    final identity = _session.identity;
    final bindingKey = bindingKeyFor(item, identity);
    final oldKey = bindingKeyFor(item, previous ?? identity);
    final context = searchTitlesFor(item, identity, info);
    if (context.aliases.isEmpty) return;
    final seriesKey = bindingSeriesKeyFor(item, previous ?? identity, fallbackTitle: info.primaryTitle);
    final series = _evidence.seriesFor(seriesKey, context);
    final keys = {bindingKey, oldKey, if (pipeline.ownsPersonalKey(oldKey)) ?pipeline.lastRestoreDecision?.bindingKey};
    if (series?.isManual == true || keys.any((key) => _session.bindings.get(key)?.isManual == true)) {
      return;
    }
    if (hasMatchedRemoteDanmaku(pipeline) ||
        pipeline.lastRestoreDecision?.status == OfflineArchiveRestoreStatus.freshComplete) {
      final active = pipeline.activeRemotePool;
      if (active == null) return; // direct links and local imports
      if (!conflictsWithDisplayInfo(active, previous, info, context)) return;
      pipeline.advanceBindingRevision();
      final revision = pipeline.currentFence;
      bool current() =>
          _session.isCurrent(sessionGen) &&
          gen == _session.autoLoad.currentGeneration &&
          pipeline.matchesFence(revision);
      for (final key in keys) {
        if (!current()) return;
        await _session.bindings.remove(key);
      }
      if (!current()) return;
      if (series != null) await _evidence.seriesBindingStore?.removeSeries(series.storageKey);
      if (!current()) return;
      await pipeline.invalidateRemoteArchives(
        keys: keys,
        includes: (_) => false,
        protected: (key) => _session.bindings.get(key)?.isManual == true,
      );
      if (!current()) return;
      // Re-prime the archive namespace with the corrected subject as well.
      _session.loadForCurrent(item, sessionGen);
      return;
    }
    final fence = pipeline.currentFence;
    _danmakuBangumiRetryGeneration = gen;
    final ok = await pipeline.ensureSidecarAvailable();
    if (!ok ||
        !pipeline.matchesFence(fence) ||
        !_session.isCurrent(sessionGen) ||
        _session.item?.locator != item.locator ||
        gen != _session.autoLoad.currentGeneration) {
      return;
    }
    if (hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid && _session.bindings.get(bindingKey)?.isManual == true) {
      return;
    }

    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity));
    final episodeNumber =
        identity?.episodeNumber ??
        int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ??
        int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
        parsedName.episodeNumber;
    final fileName = matchName(item, identity);
    final fileSize = isOnline(item) ? 0 : safeFileLengthSync(item.locator);

    final matched = await _evidence.runSeriesOrTitleDanmakuMatch(
      current: () => _session.isCurrent(sessionGen) && gen == _session.autoLoad.currentGeneration,
      pipeline: pipeline,
      seriesKey: bindingSeriesKeyFor(item, identity, fallbackTitle: parsedName.title),
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSize,
      mediaTitle: info.primaryTitle,
      episodeNumber: episodeNumber,
      context: context,
      budget: _session.autoLoad.budgets.totalRemoteBudget,
    );
    if (!_session.isCurrent(sessionGen) ||
        _session.item?.locator != item.locator ||
        gen != _session.autoLoad.currentGeneration ||
        matched == null ||
        matched.comments.isEmpty) {
      return;
    }
    if (hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid && _session.bindings.get(bindingKey)?.isManual == true) {
      return;
    }

    await _applyRecoveredRemoteDanmaku(
      pipeline: pipeline,
      item: item,
      sessionGeneration: sessionGen,
      fence: fence,
      bindingKey: bindingKey,
      fallbackTitle: parsedName.title,
      matched: matched,
      context: context,
      episodeNumber: episodeNumber,
      generation: gen,
    );
  }

  /// Applies a late/recovered remote match under generation fencing, persists
  /// auto bindings and shows at most one toast.
  Future<void> _applyRecoveredRemoteDanmaku({
    required VelaDanmakuPipeline pipeline,
    required DanmakuVersionFence fence,
    required MediaItem item,
    required int sessionGeneration,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuSearchContext context,
    required int? episodeNumber,
    required DanmuMatchFetchResult? matched,
    required int generation,
    DanmuMatchRun? retryRun,
  }) async {
    bool current() =>
        (retryRun?.active ?? true) &&
        _session.isCurrent(sessionGeneration) &&
        _session.item?.locator == item.locator &&
        generation == _session.autoLoad.currentGeneration &&
        pipeline.matchesFence(fence) &&
        pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        _session.bindings.get(bindingKey)?.isManual != true;
    if (!current() || hasMatchedRemoteDanmaku(pipeline)) return;
    final measurement = _session.firstMeasured;
    final elapsed = Stopwatch()..start();
    Duration remaining() => _session.autoLoad.budgets.totalRemoteBudget - elapsed.elapsed;
    bool active() =>
        current() &&
        identical(measurement, _session.firstMeasured) &&
        !hasMatchedRemoteDanmaku(pipeline) &&
        remaining() > Duration.zero;
    final checked = await pipeline.reviewAutomaticMatch(
      matched,
      context,
      episodeNumber,
      current: active,
      measurement: measurement.future,
      remaining: remaining,
      retryFeature: () async {
        if (_session.retriedFeature || _session.rateLimitedGeneration == generation) return null;
        _session.markFeatureRetried();
        final budget = remaining();
        return pipeline.matchSidecarEpisode(
          execution: _session.startMatch(active),
          fileName: matchName(item, _session.identity),
          fileHash16Mb: _session.identity?.partialFileHash16Mb,
          fallbackTitle: context.aliases.firstOrNull ?? fallbackTitle,
          fallbackEpisodeNumber: episodeNumber,
          context: context.withBudget(budget),
          deadlineOverride: budget,
        );
      },
    );
    if (!active() || checked == null || checked.comments.isEmpty) return;
    matched = checked;
    final saved = _evidence.persistAutoDanmakuBindings(
      item: item,
      identity: _session.identity,
      bindingKey: bindingKey,
      fallbackTitle: fallbackTitle,
      matched: matched,
      generation: generation,
    );
    await pipeline.applyRemoteArchiveComments(
      expectedFence: fence,
      persistToArchive: true,
      episodeKey: bindingKey.episodeKey,
      comments: matched.comments,
      label: matched.label,
      serverUrl: matched.serverUrl,
      serverLabel: matched.serverLabel,
      episodeId: matched.episodeId,
      bangumiId: matched.bangumiId,
      bangumiTitle: matched.bangumiTitle,
    );
    if (!current()) return;
    unawaited(supplementIfSparse(pipeline, item, bindingKey, sessionGeneration, generation, matched: matched));
    await saved;
    if (!current()) return;
    if (!_session.hintShown && pipeline.totalMergedCount > 0) {
      _session.markHintShown();
      _session.publishToast(
        '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
        subtitle: matched.label,
        kind: VelaToastKind.success,
      );
    }
  }

  // The timeline already reflects the user's filters and deduplication.
  // Count occupied minutes too: a burst during the opening isn't full coverage.
  static bool needsSupplement(Iterable<DanmakuComment> timeline, Duration duration) {
    final knownDuration = duration > Duration.zero;
    final minutes = knownDuration ? (duration.inMilliseconds / 60000).ceil() : 24;
    final covered = <int>{};
    var count = 0;
    for (final comment in timeline) {
      if (comment.sourceId != 'danmu_api' ||
          comment.timestamp.isNegative ||
          (knownDuration && comment.timestamp >= duration)) {
        continue;
      }
      count++;
      covered.add(comment.timestamp.inMinutes);
      if (count >= minutes * 12 && (!knownDuration || covered.length * 2 >= minutes)) {
        return false;
      }
    }
    return true;
  }

  Future<void> supplementIfSparse(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    DanmakuBindingKey key,
    int session,
    int load, {
    DanmuMatchFetchResult? matched,
    Duration? duration,
  }) async {
    final fence = pipeline.currentFence;
    final attempt = (load: load, binding: fence.bindingRevision);
    bool current() =>
        _session.isCurrent(session) &&
        load == _session.autoLoad.currentGeneration &&
        _session.item?.locator == item.locator &&
        pipeline.matchesFence(fence) &&
        pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        _session.bindings.get(key)?.isManual != true;
    if (!current() ||
        !_preferences.danmakuVisible ||
        _supplementAttempt == attempt ||
        pipeline.currentSources.any((s) => s.sourceId == VelaDanmakuPipeline.supplementalSourceId)) {
      return;
    }
    final length = duration ?? _session.playback.duration;
    if (!needsSupplement(pipeline.mergedComments, length)) {
      // Recheck only a previously eligible pool. An offline replay must never
      // start a cold sidecar merely because a duration sample arrived.
      if (length <= Duration.zero) {
        _recheckSupplement = (knownDuration) {
          if (!current()) return;
          unawaited(supplementIfSparse(pipeline, item, key, session, load, matched: matched, duration: knownDuration));
        };
      }
      return;
    }
    final primary = matched ?? pipeline.activeRemotePool;
    if (primary == null ||
        primary.episodeId != pipeline.lastMatchedEpisodeId ||
        primary.serverUrl != pipeline.lastMatchedServerUrl) {
      return;
    }
    final identity = _session.identity;
    final fileName = matchName(item, identity);
    final parsed = LocalFileMediaSourceProvider.parseTitleAndEpisode(fileName);
    final seriesKey = bindingSeriesKeyFor(item, identity, fallbackTitle: parsed.title);
    if (searchTitlesFor(item, identity, null).nonMain ||
        _evidence.seriesFor(seriesKey, searchTitlesFor(item, identity, null))?.isManual == true) {
      return;
    }
    _recheckSupplement = null;
    _supplementAttempt = attempt;
    _supplementPending = true;
    try {
      final fetch = primary.fetchSupplement;
      final season = RegExp(r'^s(\d+)e\d+$', caseSensitive: false).firstMatch(key.episodeKey)?[1];
      final extra = fetch != null
          ? await fetch()
          : await pipeline.fetchSupplementFor(
              primary,
              fileName: fileName,
              fallbackTitle: identity?.series.title ?? parsed.title,
              episodeNumber: identity?.episodeNumber ?? parsed.episodeNumber,
              seasonNumber: season == null ? null : int.tryParse(season),
              context: searchTitlesFor(item, identity, _session.displayInfo(item, identity)),
            );
      if (extra == null ||
          !current() ||
          primary.episodeId != pipeline.lastMatchedEpisodeId ||
          primary.serverUrl != pipeline.lastMatchedServerUrl) {
        return;
      }
      await pipeline.applySupplementalComments(episodeKey: key.episodeKey, result: extra, expectedFence: fence);
      if (current()) {
        _session.milestone('supplement', count: pipeline.totalMergedCount);
      }
    } catch (_) {
      // Optional enrichment must not fail playback or reopen the search dialog.
    } finally {
      if (_supplementAttempt == attempt) _supplementPending = false;
    }
  }
}
