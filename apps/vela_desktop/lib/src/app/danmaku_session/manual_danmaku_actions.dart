import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmu_request_policy.dart' show DanmuRequestPolicy;
import '../../danmaku/danmu_search_terms.dart';
import '../../danmaku/danmu_match_service.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';
import '../../media/bangumi/index.dart';

import 'archive_and_recovery.dart';
import 'binding_evidence.dart';
import 'danmaku_preferences.dart';
import 'session_lifecycle.dart';
import 'source_settings.dart';
import 'stream_preload.dart';

/// Counts visible comments after filtering and deduplication. A failed refresh
/// never claims that the old pool is current.
typedef DanmakuRefreshResult = ({
  DateTime? lastUpdatedAt,
  int addedEffectiveCount,
  bool isLatest,
  bool failed,
  bool usedFallback,
});

/// Manual queries and binding choices belong to the active selection only.
final class ManualDanmakuActions {
  ManualDanmakuActions(this._session, this._preferences, this._evidence, this._streams, this._sources, this._recovery);

  final SessionLifecycle _session;
  final DanmakuPreferences _preferences;
  final BindingEvidence _evidence;
  final StreamPreload _streams;
  final SourceSettings _sources;
  final ArchiveAndRecovery _recovery;

  int _danmakuSearchPromptVersion = 0;
  String _suggestedSearchKeyword = '';
  bool _lastSearchPromptAuto = false;
  // UI feedback belongs only to the current manual selection.
  int? _manualLimitedGeneration;
  bool get commentRateLimited => _manualLimitedGeneration == _session.autoLoad.currentGeneration;

  int get danmakuSearchPromptVersion => _danmakuSearchPromptVersion;
  String get suggestedSearchKeyword => _suggestedSearchKeyword;
  bool get lastSearchPromptAuto => _lastSearchPromptAuto;

  void _beginManualRetry() {
    final client = _sources.sidecarLifecycle;
    if (client is DanmuApiSidecarClient) client.clearFailureBackoff();
  }

  /// Opens the manual danmaku search-and-bind modal pre-filled with the
  /// Bangumi/manual title when resolved, or the top sanitized candidate for
  /// mixed-script/raw filenames.
  void openManualDanmakuSearch({bool automatic = false}) {
    if (_session.disposed) return;
    final item = _session.item;
    final identity = _session.identity;
    final info = item != null ? _session.displayInfo(item, identity) : null;
    var keyword = '';
    if (item != null && isOnline(item) && info?.source != DisplayTitleSource.manualOverride) {
      keyword = identity?.series.title ?? item.displayTitle;
    } else if (info != null &&
        (info.source == DisplayTitleSource.bangumiMatched || info.source == DisplayTitleSource.manualOverride) &&
        info.primaryTitle.trim().isNotEmpty) {
      keyword = info.primaryTitle.trim();
    } else {
      final rawTitle = (identity?.series.title ?? '').trim().isNotEmpty
          ? identity!.series.title.trim()
          : (item != null ? LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity)).title : '');
      if (rawTitle.isNotEmpty) {
        final candidates = MediaTitleSanitizer.buildSearchCandidates(rawTitle);
        keyword = candidates.isNotEmpty ? candidates.first : rawTitle;
      }
    }
    _suggestedSearchKeyword = item == null || isOnline(item) || info?.source == DisplayTitleSource.manualOverride
        ? keyword.trim()
        : DanmuSearchTerms.preferredTitle(keyword, matchName(item, identity), [
            if (identity != null) identity.series.title,
            ...extraTitlesFromDisplayInfo(info),
          ]);
    _lastSearchPromptAuto = automatic;
    _danmakuSearchPromptVersion++;
    _session.onChanged();
  }

  List<String> get danmakuSearchTitles => danmakuSearchContext?.aliases ?? const [];

  DanmuSearchContext? get danmakuSearchContext {
    final item = _session.item;
    return item == null
        ? null
        : searchTitlesFor(item, _session.identity, _session.displayInfo(item, _session.identity));
  }

  final _manualQueries = <DanmuManualQuery>{};

  void cancelManualQueries() {
    for (final query in _manualQueries) {
      query.cancel();
    }
    _manualQueries.clear();
  }

  Future<List<T>> _manualQuery<T>(
    DanmuManualQuery run,
    Future<List<T>> Function(VelaDanmakuPipeline pipeline) request,
  ) async {
    final pipeline = _session.pipeline;
    if (_session.disposed || !run.active || pipeline is! VelaDanmakuPipeline) {
      run.startupFailure = SidecarFailureKind.launch;
      return const [];
    }
    final media = _session.generation;
    final lifecycle = _sources.sidecarLifecycle;
    final hasExternal = lifecycle is DanmuApiSidecarClient &&
        ((lifecycle.state == SidecarLifecycleState.external && !lifecycle.isManagedRunning) ||
            lifecycle.servers.any((s) => DanmuRequestPolicy.isExternalEndpointUrl(s.url)));
    final warm = lifecycle is DanmuApiSidecarClient && lifecycle.isRunningOrExternal;
    final budget = hasExternal
        ? const Duration(seconds: 25)
        : Duration(seconds: warm ? 8 : 15);
    run.start(budget);
    _manualQueries.add(run);
    try {
      _beginManualRetry();
      final results = await Future.any<List<T>>([request(pipeline), run.cancelled.then<List<T>>((_) => const [])])
          .timeout(
            budget,
            onTimeout: () {
              if (run.preparing) {
                run.startupFailure = SidecarFailureKind.timeout;
              } else {
                run.timedOut = true;
              }
              run.cancel();
              return const [];
            },
          );
      if (!_session.isCurrent(media)) {
        run.cancel();
        return const [];
      }
      if (run.preparing && run.startupFailure == null && lifecycle?.lastError.isNotEmpty == true) {
        run.failed = true;
      }
      return results;
    } finally {
      _manualQueries.remove(run);
    }
  }

  /// Streams anime search candidates from the sidecar.
  ///
  /// [onPartialResults] receives new hits as each endpoint or fallback
  /// settles. It is forwarded untouched and deliberately never calls
  /// [`_session.onChanged`]: streaming state belongs to the search dialog's own
  /// `setState`, and notifying here would rebuild the whole stage (including
  /// the Plan B host sync) once per endpoint.
  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) {
    final run = query ?? DanmuManualQuery();
    final media = _session.generation;
    final titles = danmakuSearchTitles;
    if (titles.any((name) => DanmuSearchTerms.sameFullTitle(name, keyword)) ||
        keyword.trim() == suggestedSearchKeyword.trim()) {
      run.aliases = titles;
    }
    return _manualQuery(
      run,
      (pipeline) => pipeline.searchSidecarAnime(
        keyword,
        query: run,
        onPartialResults: (batch) {
          if (run.active && _session.isCurrent(media)) onPartialResults?.call(batch);
        },
      ),
    );
  }

  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(String bangumiId, {String? serverUrl, DanmuManualQuery? query}) {
    final run = query ?? DanmuManualQuery();
    return _manualQuery(run, (pipeline) => pipeline.fetchSidecarEpisodes(bangumiId, serverUrl: serverUrl, query: run));
  }

  Future<bool> bindDanmakuEpisode({
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    Object? sidecarSessionId,
    String? catalogId,
    int? bangumiId,
    String? bangumiTitle,
    int? providerEpisodeNumber,
    bool inheritSeries = true,
  }) async {
    final pipeline = _session.pipeline;
    if (_session.disposed || pipeline is! VelaDanmakuPipeline) return false;
    final generation = _session.generation;
    final item = _session.item;
    if (item == null) return false;
    final identity = _session.identity;
    final key = bindingKeyFor(item, identity);
    final episodeKey = key.episodeKey;
    final resolvedSeriesId = key.mediaCanonicalId;
    _streams.discardStreamPreload();
    _session.cancelAutomaticWork();
    final load = _session.autoLoad.currentGeneration;
    bool current() =>
        _session.isCurrent(generation) &&
        load == _session.autoLoad.currentGeneration &&
        _session.item?.locator == item.locator;
    pipeline.prepareEpisodeContext(
      mediaCanonicalId: resolvedSeriesId,
      subjectId: identity == null ? null : subjectIdFor(identity.series),
      releaseYear: searchTitlesFor(item, identity, null).year,
      bindingForRestore: () => _session.bindings.get(key),
    );
    _beginManualRetry();
    Future<bool>? seriesWrite;
    final execution = DanmuMatchRun(isCurrent: current)..sidecarSessionId = sidecarSessionId;
    void stageSeries() {
      if (!current() || seriesWrite != null || !inheritSeries) return;
      seriesWrite = _evidence
          .rememberManualSeries(
            providerEpisodeNumber: providerEpisodeNumber,
            item: item,
            identity: identity,
            label: label,
            serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
            serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
            catalogId: catalogId ?? bangumiId?.toString(),
            bangumiTitle: bangumiTitle,
          )
          .then((_) => true, onError: (Object _) => false);
    }

    if (providerEpisodeNumber != null || bangumiTitle?.isNotEmpty == true) {
      execution.onBindingReady = stageSeries;
    }
    final res = await pipeline.bindSidecarEpisode(
      execution: execution,
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      mediaDuration: _session.playback.duration,
    );
    if (!current()) return false;
    _manualLimitedGeneration = execution.rateLimited ? load : null;
    if (_sources.reportStartupFailure()) return false;
    if (res.totalMergedCount > 0) {
      _session.replaceSources(res.sources, res.densityBuckets);
      await _preferences.syncAllSourceOffsets();
      if (!current()) return false;
      try {
        stageSeries();
        if (key.isValid) {
          await _evidence.persistDanmakuBinding(
            DanmakuEpisodeBinding(
              mediaCanonicalId: key.mediaCanonicalId,
              episodeKey: episodeKey,
              episodeId: episodeId,
              label: label,
              serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
              serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
              sidecarSessionId: execution.sidecarSessionId,
              catalogId: catalogId ?? bangumiId?.toString(),
              providerEpisodeNumber: providerEpisodeNumber,
              bangumiTitle: bangumiTitle,
              updatedAt: _session.clock(),
              isManual: true,
            ),
            identity,
          );
        }
        if (await seriesWrite == false) {
          if (current()) _session.publishToast('已绑定本集，本季后续集保存失败', kind: VelaToastKind.warning);
          return false;
        }
      } catch (_) {
        if (current()) _session.publishToast('弹幕绑定保存失败，请重试', kind: VelaToastKind.warning);
        return false;
      }
      if (!current()) return false;
      _session.publishToast('弹幕绑定成功（共 ${res.totalMergedCount} 条）', subtitle: label, kind: VelaToastKind.success);
      return true;
    }
    _session.publishToast('该分集暂无可用弹幕', subtitle: label, kind: VelaToastKind.warning);
    return false;
  }

  /// Loads danmaku from a validated public streaming URL via the out-of-process
  /// sidecar, mounts it into [sourceId], applies current offsets, archives the
  /// raw stream, and persists ONLY safe platform identifiers (`platformId` +
  /// `canonicalTargetKey`). Raw URLs and queries are never persisted.
  Future<DanmuDirectUrlFetchResult> loadCommentsByDirectUrl(String rawUrl, {String sourceId = 'danmu_api'}) async {
    final validation = DanmakuDirectUrlPolicy.validate(rawUrl);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      _session.publishToast('直链不受支持', subtitle: validation.errorMessage, kind: VelaToastKind.warning);
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: validation.errorCode ?? 'invalid_direct_url',
      );
    }

    final pipeline = _session.pipeline;
    if (_session.disposed || pipeline is! VelaDanmakuPipeline) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'pipeline_unavailable',
      );
    }

    final generation = _session.generation;
    final item = _session.item;
    final identity = _session.identity;
    final key = bindingKeyFor(item, identity);
    final episodeKey = key.episodeKey;
    final resolvedSeriesId = key.mediaCanonicalId;

    _session.cancelQuotaRecovery();
    _streams.discardStreamPreload();
    _beginManualRetry();
    final result = await pipeline.loadCommentsByDirectUrl(
      rawUrl,
      episodeKey: episodeKey,
      mediaCanonicalId: resolvedSeriesId,
      sourceId: sourceId,
    );
    if (!_session.isCurrent(generation)) {
      return DanmuDirectUrlFetchResult(
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
        isRebuildable: result.isRebuildable,
        errorCode: 'superseded',
      );
    }

    if (result.isSuccess && result.comments.isNotEmpty) {
      _session.replaceSources(pipeline.currentSources, pipeline.currentDensityBuckets);
      await _preferences.syncAllSourceOffsets();
      final store = _session.bindings;
      final platformId = result.platformId?.trim() ?? '';
      if (store is DiskDanmakuBindingStore && platformId.isNotEmpty) {
        final target = DanmakuDirectTargetBinding(
          mediaCanonicalId: resolvedSeriesId,
          episodeKey: episodeKey,
          platformId: platformId,
          canonicalTargetKey: result.canonicalTargetKey ?? '',
          updatedAt: _session.clock(),
        );
        if (target.isSafeToPersist) {
          await store.putDirectTarget(target);
        }
      }
      _session.settingsChanged();
      _session.onChanged();
      final safeSub = (result.canonicalTargetKey ?? '').isNotEmpty
          ? '${result.platformId} · ${result.canonicalTargetKey}'
          : result.platformId;
      _session.publishToast('直链弹幕加载成功（共 ${result.comments.length} 条）', subtitle: safeSub, kind: VelaToastKind.success);
    } else if (result.errorCode == 'sidecar_unavailable' && _sources.reportStartupFailure()) {
      return result;
    } else if (!result.isSuccess) {
      _session.publishToast('直链弹幕加载失败', subtitle: '请检查视频链接，稍后重试', kind: VelaToastKind.warning);
    } else {
      _session.publishToast('该链接暂无可用弹幕', subtitle: result.platformId, kind: VelaToastKind.warning);
    }
    return result;
  }

  /// Explicitly refreshes remote danmaku for the current episode (waking the
  /// sidecar on user request without clobbering healthy archives on failure).
  Future<DanmakuRefreshResult> refreshCurrentDanmaku({bool reconsiderSparsePool = false}) async {
    const cancelled = (lastUpdatedAt: null, addedEffectiveCount: 0, isLatest: false, failed: true, usedFallback: false);
    final pipeline = _session.pipeline;
    final item = _session.item;
    if (_session.disposed || pipeline is! VelaDanmakuPipeline || item == null) {
      return cancelled;
    }
    final generation = _session.generation;
    final identity = _session.identity;
    final bindingKey = bindingKeyFor(item, identity);
    final episodeKey = bindingKey.episodeKey;
    final resolvedSeriesId = bindingKey.mediaCanonicalId;
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity));
    final seriesKey = bindingSeriesKeyFor(item, identity, fallbackTitle: parsedName.title);
    final context = searchTitlesFor(item, identity, _session.displayInfo(item, identity));
    final expectedSources = <String>{
      'danmu_api',
      for (final s in pipeline.currentSources)
        if (s.sourceId != 'user_local' && s.sourceId != 'local_sidecar' && !s.sourceId.startsWith('file_')) s.sourceId,
    };
    _session.clearPreview();
    final bound = bindingKey.isValid ? _session.bindings.get(bindingKey) : null;
    final series = _evidence.seriesFor(seriesKey, context);
    final load = _session.autoLoad.currentGeneration;
    final original = reconsiderSparsePool ? pipeline.activeRemotePool : null;
    final rematch =
        original != null &&
        bound?.isManual != true &&
        series?.isManual != true &&
        ArchiveAndRecovery.needsSupplement(pipeline.mergedComments, _session.playback.duration);
    _session.cancelQuotaRecovery();
    _beginManualRetry();
    Set<(String, int, String, DanmakuMode)> effective() => {
      for (final c in pipeline.mergedComments)
        if (expectedSources.contains(c.sourceId) && !c.isSelf) (c.sourceId, c.timestamp.inMilliseconds, c.text, c.mode),
    };
    final before = effective();
    final previousUpdate = pipeline.lastRefresh;
    final execution = DanmuMatchRun(
      isCurrent: () => _session.isCurrent(generation) && load == _session.autoLoad.currentGeneration,
    );
    if (bound?.isManual != true && series?.isManual != true) {
      DanmuMatchService.guardAutomaticLookup(
        execution,
        context,
        identity?.episodeNumber ?? parsedName.episodeNumber,
        seconds: () => _session.measuredSeconds,
      );
    }
    final ok = await pipeline.refreshArchiveSources(
      execution: execution,
      sourceIds: expectedSources,
      isOpportunistic: false,
      fence: pipeline.currentFence,
      episodeKey: episodeKey,
      mediaCanonicalId: resolvedSeriesId,
      boundEpisode: rematch ? null : bound,
      seriesBinding: rematch ? null : series,
      fileName: matchName(item, identity),
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: isOnline(item) ? 0 : safeFileLengthSync(item.locator),
      mediaTitle: context.aliases.firstOrNull ?? identity?.series.title ?? parsedName.title,
      episodeNumber: identity?.episodeNumber ?? parsedName.episodeNumber,
      context: context,
      allowSidecarWakeup: true,
    );
    if (!_session.isCurrent(generation) || load != _session.autoLoad.currentGeneration) {
      return cancelled;
    }
    if (ok && (rematch || bound == null)) {
      final updated = pipeline.activeRemotePool;
      if (updated != null &&
          (original == null || updated.episodeId != original.episodeId || updated.serverUrl != original.serverUrl)) {
        await _evidence.persistAutoDanmakuBindings(
          item: item,
          identity: identity,
          bindingKey: bindingKey,
          fallbackTitle: parsedName.title,
          matched: updated,
          generation: load,
        );
        if (!_session.isCurrent(generation)) return cancelled;
      }
    }
    _sources.reportStartupFailure();
    _session.replaceSources(pipeline.currentSources, pipeline.currentDensityBuckets);
    await _preferences.syncAllSourceOffsets();
    if (!_session.isCurrent(generation) || load != _session.autoLoad.currentGeneration) {
      return cancelled;
    }
    if (ok && !execution.rateLimited) {
      // An explicit refresh may retry a completed, unsuccessful supplement,
      // but must not duplicate an outstanding request for the same primary.
      _recovery.allowSupplementRetry();
      unawaited(_recovery.supplementIfSparse(pipeline, item, bindingKey, generation, load));
    }
    _session.settingsChanged();
    _session.onChanged();
    final added = effective().difference(before).length;
    return (
      lastUpdatedAt: ok ? pipeline.lastRefresh : previousUpdate,
      addedEffectiveCount: added,
      isLatest: ok && added == 0,
      failed: !ok,
      usedFallback: !ok && before.isNotEmpty,
    );
  }

  void offerSearch(VelaDanmakuPipeline pipeline, DanmakuBindingKey bindingKey, bool Function() current) {
    const title = '未自动匹配到弹幕';
    const subtitle = '可改用别名搜索，或通过视频链接获取弹幕';
    final actionToast = _session.publishActionToast;
    if (actionToast == null) {
      _session.publishToast(title, subtitle: subtitle, kind: VelaToastKind.warning);
      return;
    }
    final promptVersion = _danmakuSearchPromptVersion;
    actionToast(
      title,
      subtitle: subtitle,
      kind: VelaToastKind.warning,
      actionLabel: '手动搜索',
      onAction: () {
        // An outgoing toast can remain clickable while the episode changes.
        if (!current() ||
            !_session.mediaVisible ||
            _danmakuSearchPromptVersion != promptVersion ||
            pipeline.totalMergedCount != 0 ||
            _session.bindings.get(bindingKey)?.isManual == true) {
          return;
        }
        openManualDanmakuSearch();
      },
    );
  }

  Future<bool> restoreAutomaticMatch() async {
    final item = _session.item;
    final identity = _session.identity;
    final pipeline = _session.pipeline;
    if (item == null || pipeline is! VelaDanmakuPipeline) return false;
    final generation = _session.generation;
    final store = _session.bindings;
    final key = bindingKeyFor(item, identity);
    final titles = searchTitlesFor(item, identity, null);
    final seriesKey = bindingSeriesKeyFor(
      item,
      identity,
      fallbackTitle: LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity)).title,
    );
    _session.cancelAutomaticWork();
    _streams.discardStreamPreload();
    pipeline.advanceBindingRevision();
    final fence = pipeline.currentFence;
    bool current() => _session.isCurrent(generation) && pipeline.matchesFence(fence);
    if (store is DiskDanmakuBindingStore) await store.load();
    if (!current()) return false;
    await store.remove(key);
    if (!current()) return false;
    final series = _evidence.seriesFor(seriesKey, titles);
    if (series != null) await _evidence.seriesBindingStore?.removeSeries(series.storageKey);
    if (!current()) return false;
    await pipeline.invalidateRemoteArchives(
      keys: {key, if (pipeline.ownsPersonalKey(key)) ?pipeline.lastRestoreDecision?.bindingKey},
      includes: (_) => false,
      protected: (candidate) => candidate != key && store.get(candidate)?.isManual == true,
      includeManual: true,
    );
    if (!current()) return false;
    final result = await refreshCurrentDanmaku();
    return !result.failed && _session.isCurrent(generation);
  }
}
