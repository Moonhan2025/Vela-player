import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmu_search_terms.dart';
import '../../danmaku/danmu_match_service.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';
import '../../media/bangumi/index.dart';

import 'archive_and_recovery.dart';
import 'binding_evidence.dart';
import 'danmaku_preferences.dart';
import 'session_lifecycle.dart';
import 'stream_preload.dart';

/// The first-screen transaction. No per-request state may escape to a field:
/// a retired callback can still settle while the next episode is opening.
final class EpisodeLoadRunner {
  EpisodeLoadRunner(
    this._session,
    this.mediaProvider,
    this._evidence,
    this._streams,
    this._recovery,
    this._preferences,
  );

  final SessionLifecycle _session;
  final MediaSourceProvider mediaProvider;
  final BindingEvidence _evidence;
  final StreamPreload _streams;
  final ArchiveAndRecovery _recovery;
  final DanmakuPreferences _preferences;

  Future<void> loadDanmakuForCurrent(MediaItem item, int generation) async {
    _session.markLoadStarted();
    final milestone = _session.milestone;
    milestone('load');
    final identity = _session.identity;
    final bindingKey = bindingKeyFor(item, identity);
    bool current() => _session.isCurrent(generation);
    final preload = _streams.takeFor(item, bindingKey, current);
    StreamPool? prefetched;
    DanmuMatchRun? failedRun;
    final previousLoad = _session.autoLoad.currentGeneration;
    bool canStart() => current() && previousLoad == _session.autoLoad.currentGeneration;
    final episodeKey = bindingKey.episodeKey;
    String? sidecarPath;
    final fileSize = isOnline(item) ? 0 : safeFileLengthSync(item.locator);

    final provider = mediaProvider;
    if (!isOnline(item) && provider is LocalFileMediaSourceProvider) {
      sidecarPath = await provider.findSiblingDanmakuSidecar(item.locator);
    }
    if (!canStart()) return;

    // Identity resolution can still be in flight when the first media opens;
    // fall back to filename parsing so the danmaku match always receives the
    // absolute episode number (season mapping depends on it).
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity));

    final pipeline = _session.pipeline;
    if (pipeline is! VelaDanmakuPipeline) {
      final res = await _session.pipeline.loadForEpisode(
        episodeKey: episodeKey,
        localSidecarPath: sidecarPath,
        mediaTitle: identity?.series.title ?? item.displayTitle,
        episodeNumber: isOnline(item) ? identity?.episodeNumber : identity?.episodeIndex,
      );
      if (!_session.isCurrent(generation)) return;
      _session.replaceSources(res.sources, res.densityBuckets);
      if (!_session.disposed) _session.onChanged();
      return;
    }

    var restoreKey = bindingKey;
    if (identity != null && (isOnline(item) || subjectIdFor(identity.series) != null)) {
      final hit =
          await (preload?.archive ?? _streams.findStreamArchive(pipeline, item, identity, bindingKey, canStart));
      if (!canStart()) return;
      if (hit != null) restoreKey = hit;
    }

    final mediaTitle = identity?.series.title ?? parsedName.title;
    // An unnumbered movie also gets playlist index 1. Passing that as an
    // episode number would skip the dedicated feature-film search path.
    final episodeNumber =
        identity?.episodeNumber ??
        int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ??
        int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
        parsedName.episodeNumber;
    final fileName = matchName(item, identity);
    final seriesKey = bindingSeriesKeyFor(item, identity, fallbackTitle: parsedName.title);
    final context = searchTitlesFor(item, identity, _session.displayInfo(item, identity));

    final bindingStore = _session.bindings;
    if (bindingStore is DiskDanmakuBindingStore && identity != null) {
      await bindingStore.load();
      if (!canStart()) return;
      final existing = bindingStore.confirmed(bindingKey);
      if (existing != null &&
          !existing.isManual &&
          (bindingStore.conflictsWithSubject(bindingKey, subjectIdFor(identity.series)) ||
              !DanmuSearchTerms.yearCompatible(
                existing.bangumiTitle ?? existing.label.split(' · ').first,
                context.year,
              ))) {
        await bindingStore.remove(bindingKey);
        if (!canStart()) return;
        final oldSeries = _evidence.seriesBindingStore?.getSeries(
          DanmakuSeriesBinding.scopedKey(seriesKey, context.season, context.part),
        );
        if (oldSeries != null && !oldSeries.isManual) {
          await bindingStore.removeSeries(oldSeries.storageKey);
        }
        if (!canStart()) return;
        await pipeline.invalidateRemoteArchives(
          keys: {bindingKey},
          includes: (_) => false,
          protected: (key) => bindingStore.get(key)?.isManual == true,
        );
      } else {
        await bindingStore.resolveInherited(key: bindingKey, identity: identity);
      }
      if (!canStart()) return;
    }

    // A later calibration supersedes earlier automatic choices for the
    // covered episodes only. Explicit single-episode choices still win.
    final mapped = _evidence.mappedSeries(seriesKey, context, episodeNumber);
    final calibrated = mapped?.binding;
    final calibratedAt = calibrated?.isManual == true ? calibrated!.updatedAt : null;
    if (calibratedAt != null) {
      final existing = bindingStore.get(bindingKey);
      if (existing != null && !existing.isManual && existing.updatedAt.isBefore(calibratedAt)) {
        await bindingStore.remove(bindingKey);
        if (!canStart()) return;
      }
    }

    // Ruling 1A: Never unconditionally warm up the sidecar here; check offline
    // archives first in Phase 1 before deciding if any network work is needed.
    var localReportedEmpty = false;
    var remoteReportedEmpty = false;
    var warmupSettled = false;
    DanmakuEpisodeBinding? originalManual;
    var partialTriggered = false;
    DanmuMatchFetchResult? autoMatchedResult;
    final decisionCompleter = Completer<OfflineArchiveRestoreDecision?>();
    DanmakuVersionFence? postLocalFence;

    ArchiveRefresh refresh(
      DanmakuVersionFence fence,
      OfflineArchiveRestoreDecision decision,
      MediaEpisodeIdentity? active,
      DanmuSearchContext search,
    ) => (
      pipeline: pipeline,
      item: item,
      sessionGeneration: generation,
      fence: fence,
      decision: decision,
      bindingKey: bindingKey,
      seriesKey: seriesKey,
      fileName: fileName,
      identity: active,
      fileSizeBytes: fileSize,
      mediaTitle: mediaTitle,
      episodeNumber: episodeNumber,
      context: search,
    );

    void onUpdate(DanmakuAutoLoadUpdate update) {
      if (!current()) return;
      if (update.generation != _session.autoLoad.currentGeneration) return;

      switch (update.phase) {
        case DanmakuAutoLoadPhase.localReady:
          // The pipeline publishes the local sources before the remote phase.
          if (!update.hasAnyExternalSource) localReportedEmpty = true;
          final decision = pipeline.lastRestoreDecision;
          if (isOnline(item) && decision?.status == OfflineArchiveRestoreStatus.freshComplete) {
            return;
          }
          final fence = postLocalFence;
          // An archive hit must never wake the sidecar or delay publication.
          if (decision != null &&
              !decision.needsFirstScreenRemote &&
              !decision.shouldOpportunisticallyRefresh &&
              pipeline.sidecarLifecycle?.state == SidecarLifecycleState.running) {
            unawaited(_recovery.supplementIfSparse(pipeline, item, bindingKey, generation, update.generation));
          }
          if (decision != null &&
              !decision.needsFirstScreenRemote &&
              decision.shouldOpportunisticallyRefresh &&
              fence != null) {
            unawaited(
              _recovery.triggerOpportunisticSwrRefresh(
                refresh(fence, decision, _session.identity ?? identity, context),
              ),
            );
          }

        case DanmakuAutoLoadPhase.remoteSupplemented:
          final remote = update.remoteSnapshot;
          if (remote == null) return;
          final fence = postLocalFence;
          if (fence != null && !pipeline.matchesFence(fence)) return;
          final matchedMeta = remote.fromBindingCache ? null : autoMatchedResult;
          if (matchedMeta != null) {
            unawaited(
              _evidence.persistAutoDanmakuBindings(
                item: item,
                identity: _session.identity,
                bindingKey: bindingKey,
                fallbackTitle: parsedName.title,
                matched: matchedMeta,
                generation: update.generation,
              ),
            );
          }
          unawaited(
            _applyRemoteDanmaku(
              pipeline,
              item,
              remote,
              sessionGeneration: generation,
              loadGeneration: update.generation,
              bindingKey: bindingKey,
              matched: matchedMeta,
              fence: fence,
              bangumiId: matchedMeta?.bangumiId,
              bangumiTitle: matchedMeta?.bangumiTitle,
            ),
          );

        case DanmakuAutoLoadPhase.completed:
          _session.cancelHint();
          // The remote pool is merged exactly once, in `remoteSupplemented`;
          // re-applying it here would rebuild the timeline a second time.
          if (!update.hasAnyExternalSource) remoteReportedEmpty = true;
          final manualRecovery =
              update.remoteTimedOut && !warmupSettled && originalManual != null && !hasMatchedRemoteDanmaku(pipeline);
          if (pipeline.totalMergedCount > 0 && !manualRecovery) {
            if (!_session.hintShown) {
              _session.markHintShown();
              final sources = pipeline.currentSources
                  .where((s) => s.sourceId != 'user_local' && s.commentCount > 0)
                  .toList(growable: false);
              final first = pipeline.mergedComments.firstOrNull?.timestamp;
              final quietOpening =
                  isOnline(item) && first != null && first - _session.readPosition() > const Duration(seconds: 12);
              _session.publishToast(
                '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
                subtitle: quietOpening
                    ? '首条弹幕在 ${digits(first.inMinutes)}:${digits(first.inSeconds % 60)}'
                    : sources.firstOrNull?.label,
                kind: VelaToastKind.success,
              );
            }
          } else if ((manualRecovery || localReportedEmpty && remoteReportedEmpty) &&
              pipeline.canQuerySidecar &&
              pipeline.isSourceEnabled('danmu_api') &&
              (pipeline.lastRestoreDecision?.needsFirstScreenRemote ?? true)) {
            // Both phases came back with nothing. `canQuerySidecar` only proves
            // an endpoint is *configured*, so reachability still has to be
            // confirmed asynchronously before offering manual search.
            final starvedByWarmup = update.remoteTimedOut && !warmupSettled;
            unawaited(
              _recovery.promptManualDanmakuSearchWhenSidecarReady(
                pipeline: pipeline,
                item: item,
                generation: update.generation,
                sessionGeneration: generation,
                originalManual: originalManual,
                failedRun: failedRun,
                mapped: mapped,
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
      }
    }

    final measurement = _session.firstMeasured;
    bool canReview(DanmuMatchRun run, DanmakuVersionFence fence) =>
        current() &&
        identical(measurement, _session.firstMeasured) &&
        run.active &&
        pipeline.matchesFence(fence) &&
        bindingStore.get(bindingKey)?.isManual != true;

    late final DanmakuAutoLoadHandle handle;
    handle = _session.autoLoad.startLoad(
      bindingKey: bindingKey,
      loadLocal: () async {
        try {
          pipeline.prepareEpisodeContext(
            personalKey: bindingKey,
            calibratedAt: calibratedAt,
            bindingForRestore: () => _session.bindings.get(bindingKey),
            subjectId: identity == null ? null : subjectIdFor(identity.series),
            releaseYear: context.year,
            mediaCanonicalId: restoreKey.mediaCanonicalId,
          );
          final res = await pipeline.loadLocalOnly(
            episodeKey: restoreKey.episodeKey,
            localSidecarPath: sidecarPath,
            mediaDuration: _session.playback.duration,
          );
          if (_session.isCurrent(generation)) {
            milestone('local', count: res.totalMergedCount);
          }
          postLocalFence = pipeline.currentFence;
          if (!decisionCompleter.isCompleted) {
            decisionCompleter.complete(pipeline.lastRestoreDecision);
          }
          return DanmakuLocalLoadSnapshot(
            hasExternalSidecar: pipeline.hasLocalFileSidecar || pipeline.hasMatchedExternalSource,
            totalMergedCount: res.totalMergedCount,
          );
        } catch (_) {
          if (!decisionCompleter.isCompleted) {
            decisionCompleter.complete(null);
          }
          rethrow;
        }
      },
      queryRemote: pipeline.canQuerySidecar,
      prepareRemote: () async {
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        bool valid() =>
            current() &&
            handle.generation == _session.autoLoad.currentGeneration &&
            pipeline.canQuerySidecar &&
            fence != null &&
            pipeline.matchesFence(fence);
        if (!valid() || decision == null || !decision.needsFirstScreenRemote) {
          return false;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          return true;
        }
        final entry = _session.bindings.get(bindingKey);
        if (entry != null && entry.isManual && !entry.isExpired(_session.clock())) {
          originalManual = entry;
        }
        if (isOnline(item) && pipeline.totalMergedCount == 0) {
          _session.scheduleHint(
            Timer(const Duration(milliseconds: 1500), () {
              if (valid() && _preferences.danmakuVisible && pipeline.totalMergedCount == 0) {
                _session.publishToast('正在加载弹幕…');
              }
            }),
          );
        }
        if (await preload?.ready ?? false) {
          warmupSettled = true;
          return valid();
        }
        if (!valid()) return false;
        milestone('sidecarStart');
        final ok = await pipeline.ensureSidecarAvailable();
        warmupSettled = true;
        if (!ok || !valid()) return false;
        milestone('sidecarReady');
        return true;
      },
      joinPreload: preload == null
          ? null
          : () async {
              // The speculative lookup owns its original remote deadline.
              // A changed binding needs a new lookup, never the old result.
              final pool = await preload.work;
              if (!preload.current() ||
                  pool.status == PreloadStatus.cancelled ||
                  pool.status == PreloadStatus.startupFailed) {
                return;
              }
              if (pool.bound == null && pool.series != mapped) return;
              prefetched = pool;
            },
      allowBoundFallback: () => _session.rateLimitedGeneration != handle.generation &&
          (prefetched?.bound == null || prefetched?.status == PreloadStatus.success),
      fetchBoundRemote: (binding, remainingBudget) async {
        final elapsed = Stopwatch()..start();
        Duration remaining() => remainingBudget - elapsed.elapsed;
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        if (!current() ||
            decision == null ||
            !decision.needsFirstScreenRemote ||
            fence == null ||
            !pipeline.matchesFence(fence)) {
          return null;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          if (!partialTriggered) {
            partialTriggered = true;
            await _recovery.fetchPartialMissingSources(
              refresh(fence, decision, _session.identity ?? identity, context),
              remaining(),
            );
          }
          return null;
        }
        if (!current() || !pipeline.matchesFence(fence) || remaining() <= Duration.zero) return null;
        final reuse = identical(prefetched?.bound, binding);
        if (!reuse) prefetched = null;
        final execution = reuse
            ? preload!.run
            : _session.startMatch(
                () =>
                    current() &&
                    handle.generation == _session.autoLoad.currentGeneration &&
                    pipeline.matchesFence(fence),
              );
        DanmuMatchFetchResult? result;
        try {
          if (reuse) {
            result = prefetched?.result;
          } else {
            pipeline.recordFirstScreenRemoteRequest();
            if (!binding.isManual) {
              DanmuMatchService.guardAutomaticLookup(
                execution,
                context,
                episodeNumber,
                seconds: () => _session.measuredSeconds,
              );
            }
            result = await _evidence.fetchBinding(pipeline, binding, execution, remaining());
          }
        } finally {
          failedRun = execution;
          if (execution.active && execution.rateLimited) {
            _session.markRateLimited(handle.generation);
          }
        }
        // Returning a miss here enters the ordinary measured auto-match
        // path. A provisional TV binding must never publish before it.
        if (!binding.isManual && result != null) {
          result = await pipeline.reviewAutomaticMatch(
            result,
            context,
            episodeNumber,
            current: () => canReview(execution, fence) && remaining() > Duration.zero,
            measurement: measurement.future,
            remaining: remaining,
          );
        }
        if (!execution.active || result == null || result.comments.isEmpty) return null;
        _recovery.scheduleExtraMissingAndStaleRefresh(
          refresh(fence, decision, _session.identity ?? identity, context),
          remaining(),
          boundEpisode: binding,
        );
        return DanmakuRemoteFetchSnapshot(
          episodeId: result.episodeId,
          label: result.label,
          serverUrl: binding.serverUrl,
          serverLabel: binding.serverLabel,
          comments: result.comments,
          fromBindingCache: true,
        );
      },
      autoMatchRemote: (remainingBudget) async {
        final elapsed = Stopwatch()..start();
        Duration remaining() => remainingBudget - elapsed.elapsed;
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        if (!current() ||
            decision == null ||
            !decision.needsFirstScreenRemote ||
            fence == null ||
            !pipeline.matchesFence(fence)) {
          return null;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          if (!partialTriggered) {
            partialTriggered = true;
            await _recovery.fetchPartialMissingSources(
              refresh(fence, decision, _session.identity ?? identity, context),
              remaining(),
            );
          }
          return null;
        }
        if (!current() || !pipeline.matchesFence(fence) || remaining() <= Duration.zero) return null;
        // An unbound title-only miss can still benefit from live metadata.
        // A completed bound lookup or known failure is already conclusive.
        final pool = prefetched;
        final usePreload =
            pool != null &&
            pool.bound == null &&
            (pool.status == PreloadStatus.success ||
                pool.series != null ||
                preload!.run.rateLimited ||
                preload.run.failureCode != null);
        pipeline.recordFirstScreenRemoteRequest();
        final activeIdentity = _session.identity ?? identity;
        final currentExtra = searchTitlesFor(item, activeIdentity, _session.displayInfo(item, activeIdentity));
        final resolvedExtra = currentExtra.aliases.isNotEmpty ? currentExtra : context;
        final effectiveTitle = resolvedExtra.aliases.isNotEmpty ? resolvedExtra.aliases.first : mediaTitle;
        final matchBudget = remaining();
        if (matchBudget <= Duration.zero) return null;
        final execution = usePreload
            ? preload!.run
            : _session.startMatch(
                () =>
                    current() &&
                    handle.generation == _session.autoLoad.currentGeneration &&
                    pipeline.matchesFence(fence),
              );
        final startedWithoutDuration = usePreload || !measurement.isCompleted;
        var matched = usePreload
            ? prefetched?.result
            : await _evidence.runSeriesOrTitleDanmakuMatch(
                execution: execution,
                current: current,
                pipeline: pipeline,
                seriesKey: seriesKey,
                fileName: fileName,
                fileHash16Mb: activeIdentity?.partialFileHash16Mb,
                fileSizeBytes: fileSize,
                mediaTitle: effectiveTitle,
                episodeNumber: episodeNumber,
                context: resolvedExtra,
                budget: matchBudget,
              );
        if (calibratedAt == null && (matched != null || startedWithoutDuration && !usePreload)) {
          matched = await pipeline.reviewAutomaticMatch(
            matched,
            resolvedExtra,
            episodeNumber,
            current: () => canReview(execution, fence) && remaining() > Duration.zero,
            measurement: measurement.future,
            remaining: remaining,
            retryFeature: () async {
              if (_session.retriedFeature || execution.rateLimited) return null;
              _session.markFeatureRetried();
              final retryBudget = remaining();
              return pipeline.matchSidecarEpisode(
                execution: execution,
                fileName: fileName,
                fileHash16Mb: activeIdentity?.partialFileHash16Mb,
                fileSizeBytes: fileSize,
                fallbackTitle: effectiveTitle,
                fallbackEpisodeNumber: episodeNumber,
                context: resolvedExtra.withBudget(retryBudget),
                deadlineOverride: retryBudget,
              );
            },
          );
        }
        failedRun = execution;
        if (current() && pipeline.matchesFence(fence) && execution.rateLimited && matched == null) {
          _session.markRateLimited(handle.generation);
        }
        if (!current() || !pipeline.matchesFence(fence) || matched == null || matched.comments.isEmpty) {
          return null;
        }
        milestone('matched', count: matched.comments.length, fetchMs: matched.quality?.latencyMs);
        autoMatchedResult = matched;
        _recovery.scheduleExtraMissingAndStaleRefresh(
          refresh(fence, decision, activeIdentity, resolvedExtra),
          remaining(),
        );
        return DanmakuRemoteFetchSnapshot(
          persistBinding: false, // Session writes once with identity evidence.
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

  /// Merges a phase-2 remote pool into the already-published timeline.
  Future<void> _applyRemoteDanmaku(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    DanmakuRemoteFetchSnapshot remote, {
    required int sessionGeneration,
    required int loadGeneration,
    required DanmakuBindingKey bindingKey,
    required DanmuMatchFetchResult? matched,
    DanmakuVersionFence? fence,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final episodeKey = bindingKey.episodeKey;
    if (fence != null && !pipeline.matchesFence(fence)) return;
    await pipeline.applyRemoteComments(
      episodeKey: episodeKey,
      comments: remote.comments,
      label: remote.label,
      serverUrl: remote.serverUrl,
      serverLabel: remote.serverLabel,
      episodeId: remote.episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
    );
    if (fence != null && !pipeline.matchesFence(fence)) return;
    _session.milestone('merged', count: pipeline.totalMergedCount);
    await _recovery.supplementIfSparse(pipeline, item, bindingKey, sessionGeneration, loadGeneration, matched: matched);
  }
}
