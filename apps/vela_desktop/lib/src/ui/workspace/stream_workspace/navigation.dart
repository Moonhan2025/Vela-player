import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../app/stream_play/management_index.dart';
import '../../../media/bangumi/index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../motion/vela_matched_poster_flight.dart';
import '../../vela_shell_page.dart';
import '../work_source_probe_sheet.dart';
import '../stream_discovery_binding.dart';
import '../stream_resume_binding.dart';
import '../stream_rule_binding.dart';
import '../series_guide_binding.dart';
import '../work_detail_view.dart';

import 'detail_transition_gate.dart';
import 'episodes.dart' show applyStreamEpisodeStills, episodeStillTargets;
import 'playback.dart';
import 'session.dart';

// Home passes only a subject. Recover the same latest episode even when its
// source partition isn't eligible for cross-source continuation. The player
// still checks the resolved source's own breakpoint before seeking.
StreamWorkResumeOverlay withStreamRecent(
  StreamWorkResumeProjection projection,
  Iterable<RecentWatchEntry> history,
) {
  final chapters = projection.chapters;
  final original = StreamWorkResumeOverlay(
    chapters: chapters,
    resume: projection.resume,
  );
  final id = projection.subjectId;
  if (id == null || id <= 0 || projection.workId != 'bangumi:$id') {
    return original;
  }
  RecentWatchEntry? latest;
  for (final entry in history) {
    if (entry.streamSubjectId == id &&
        (latest == null || entry.lastOpenedAt.isAfter(latest.lastOpenedAt))) {
      latest = entry;
    }
  }
  if (latest == null ||
      latest.episodeKey == projection.resume.chapterKey ||
      (projection.updatedAt?.isAfter(latest.lastOpenedAt) ?? false)) {
    return original;
  }
  final key = latest.episodeKey;
  final target = chapters.where((c) => c.chapterKey == key).firstOrNull;
  if (target == null || target.completed) return original;
  // Catalogue rows share the online sources list. Inspect each list once
  // and leave local/NAS episode alignment and progress entirely to the binding.
  final seen = Set<List<WorkPlaySourceViewData>>.identity();
  for (final chapter in chapters) {
    if (seen.add(chapter.sources) &&
        chapter.sources.any((s) => s.isLocal || s.sourceId.startsWith('ls:'))) {
      return original;
    }
  }
  final duration = latest.duration.inMilliseconds;
  final position = latest.lastPosition.inMilliseconds;
  if (position < 0 || (duration > 0 && position >= duration)) {
    return original;
  }
  return StreamWorkResumeOverlay(
    resume: WorkResumeViewData(
      chapterKey: key,
      positionMs: position,
      durationMs: duration > 0 ? duration : null,
    ),
    chapters: [
      for (final chapter in chapters)
        if (chapter.chapterKey == key)
          chapter.copyWith(isCurrent: true, progress: latest.progress)
        else if (chapter.isCurrent)
          chapter.copyWith(isCurrent: false)
        else
          chapter,
    ],
  );
}

abstract class StreamNavigationState extends StreamPlaybackState {
  // Session projections (favorites, stills, selection) reconstruct the model.
  // Carry the original scope through every copy within a work generation.
  @override
  set workModel(WorkDetailViewModel? next) {
    if (next != null && next.networkScope == null) {
      final previous = super.workModel;
      final origin = previous?.generation == next.generation
          ? previous?.networkScope
          : null;
      next = next.withSeasons(next.seasons, scope: origin ?? store.scope);
    }
    super.workModel = next;
  }

  final _transitionGate = DetailTransitionGate();
  @override
  void dispose() {
    _transitionGate.dispose();
    super.dispose();
  }
  bool _canFlushWork(int generation) => mounted && generation == workGeneration && pane == StreamPane.work;
  void _commitDetailPatch(DetailTransitionPatch patch) {
    setState(() {
      if (patch.model case final model?) {
        final isFav = activeSubject == null ? model.isFavorite : favoriteIds.contains(activeSubject!.id);
        workModel = model.isFavorite == isFav ? model : copyWorkModel(model, isFavorite: isFav);
      }
      if (patch.enabledOnlineSourceCount case final count?) enabledOnlineSourceCount = count;
      if (patch.hasConfiguredSources case final has?) hasConfiguredSources = has;
      if (patch.selectedChapterKey case final key?) selectedWorkChapterKey = key;
      if (patch.clearWorkAbort != null && workAbort == patch.clearWorkAbort) workAbort = null;
    });
  }
  void _submitWork(int generation, {DetailWorkModelTransform? model, int? count, bool? hasSources,
    String? chapterKey, Completer<void>? clearAbort, int? subjectId, bool immediate = false}) =>
      _transitionGate.submit(
        generation: generation, liveModel: workModel, commit: _commitDetailPatch,
        canFlush: (g) => _canFlushWork(g) && (subjectId == null || activeSubject?.id == subjectId),
        transformModel: model, enabledOnlineSourceCount: count, hasConfiguredSources: hasSources,
        selectedChapterKey: chapterKey, clearWorkAbort: clearAbort, forceImmediate: immediate,
      );
  Completer<void>? _graphAbort;
  bool _relationsVisible = false;
  void showRelations() {
    _relationsVisible = true;
    final subject = activeSubject;
    if (subject == null || workModel?.relatedLoading == true || workModel?.relatedGroups.isNotEmpty == true) return;
    if (_graphOwner == (subject.id, workGeneration) && _graphAbort?.isCompleted == false) {
      if (workModel != null) setState(() => workModel = copyWorkModel(workModel!, relatedLoading: true, relatedFailed: false));
      return;
    }
    unawaited(_loadGraph(subject, workGeneration, false));
  }

  (int, int)? _graphOwner;

  void cancelGraph() {
    if (_graphOwner == (activeSubject?.id, workGeneration)) {
      clearRelatedLoading(workGeneration);
    }
    _graphOwner = null;
    _graphAbort?.complete();
    _graphAbort = null;
    seriesQueries = const [];
  }

  Future<void> _loadGraph(BangumiSubjectCandidate subject, int generation, bool refresh) async {
    cancelGraph();
    if (subject.id <= 0) return;
    final initial = store.scope;
    _graphOwner = (subject.id, generation);
    final token = _graphAbort = Completer<void>();
    final groups = <String, List<BangumiSubjectCandidate>>{};
    if (workModel != null && _relationsVisible) {
      setState(() => workModel = copyWorkModel(workModel!, relatedLoading: true, relatedFailed: false));
    }
    var failed = false;
    BangumiSeriesGraph? result;
    try {
      final graph = (refresh ? null : store.client.cachedSeriesGraph(subject.id)) ??
          await store.client.fetchSeriesGraph(subject, bypassCache: refresh, abortTrigger: token.future);
      result = graph;
      if (graph == null) {
        failed = true;
      } else {
        for (final label in ['主线','番外与衍生','其他演绎','同一世界观']) {
          for (final node in graph.nodes) {
            if (node.subject.id == subject.id || graph.rejectedIds.contains(node.subject.id)) continue;
            final group = switch (node.relation) {
              BangumiSeriesRelation.sideStory || BangumiSeriesRelation.spinOff => '番外与衍生',
              BangumiSeriesRelation.sharedWorld => '同一世界观',
              BangumiSeriesRelation.alternative || BangumiSeriesRelation.summary => '其他演绎',
              _ => '主线',
            };
            if (group == label) (groups[label] ??= []).add(node.subject);
          }
        }
        failed = !graph.complete && groups.isEmpty;
      }
    } catch (_) {
      failed = true;
    }
    if (!mounted || initial != store.scope || token.isCompleted || generation != workGeneration ||
        activeSubject?.id != subject.id || workModel == null) {
      return;
    }
    _submitWork(
      generation,
      subjectId: subject.id,
      immediate: _relationsVisible,
      model: (m) => copyWorkModel(m, relatedGroups: groups, relatedLoading: false, relatedFailed: failed),
    );
    if (result == null || token.isCompleted) return;
    try {
      final offline = await BangumiDataFallbackClient.shared.offlineSubjects();
      if (!mounted || initial != store.scope || token.isCompleted || generation != workGeneration ||
          activeSubject?.id != subject.id) { return; }
      final current = offline[subject.id];
      seriesQueries = [
        ?current?.name, ?current?.nameCn, ...?current?.aliases,
        ...subtitleSequelQueries(result, activeSubjectDetail?.platform ?? '', offline),
      ];
    } catch (_) {
      // Offline aliases are optional.
    }
  }

  Future<int> fallbackSourceCount() async => playableRulesFromSnapshot(
    cachedRuleSnapshot(await readRuleSnapshotString()),
  ).length;

  Future<void> searchSources(String query, {bool Function()? current, VoidCallback? selected}) async {
    final attempt = playAttempt;
    final generation = workGeneration;
    if (!onlineAllowed && current?.call() == true) throw StateError('Local only');
    bool valid() => mounted && onlineAllowed && attempt == playAttempt && generation == workGeneration &&
        (current?.call() ?? pane == StreamPane.discovery);
    if (!valid()) return;
    final rules = playableRulesFromSnapshot(cachedRuleSnapshot(await readRuleSnapshotString()));
    if (!valid()) return;
    if (rules.isEmpty) {
      if (current != null) throw StateError('No enabled source');
      return;
    }
    await showWorkspaceDialog<void>(
      (_) => WorkSourceProbeSheet(
        workTitle: query, allowOpenDetail: true, rules: rules, keywords: [query],
        allowProbe: valid,
        probePool: widget.sourceProbePool ?? const StreamSourceProbePool(),
        onPlayItem: (choice) async {
          if (!valid()) return;
          final matches = await choiceCurrent(choice);
          if (!valid()) return;
          if (!matches) return rejectStaleChoice();
          final title = choice.item.name.trim();
          final subject = BangumiSubjectCandidate(
            id: 0, name: title.isEmpty ? query : title, nameCn: '', aliases: [query],
          );
          rememberFallback(subject, choice);
          selected?.call();
          openSubject(subject, playFallback: !choice.openDetail);
        },
      ),
    );
  }

  void openRules({
    required StreamPane returnTo,
    SourcesTab tab = SourcesTab.local,
  }) {
    repositoryViewRevision++;
    setState(() {
      rulesReturn = returnTo;
      rulesBuilt = true;
      sourcesTab = tab;
      cancelDirectRead();
      pane = StreamPane.rules;
    });
  }

  late (int, int) _importRevisions;
  bool _importCancelled = false;

  void onMissingSourceCancelledChanged(bool cancelled) {
    if (pane == StreamPane.rules && pendingRuleImport != null) _importCancelled = cancelled;
  }

  void backFromRules() {
    if (pendingRuleImport != null && rulesReturn == StreamPane.work &&
        _importRevisions != (rulesViewRevision, repositoryViewRevision)) {
      unawaited(_returnFromImport(play: false));
      return;
    }
    cancelGraph();
    workAbort?.complete();
    workAbort = null;
    pendingWorkImportRequest = null;
    armedAutoContinue = null;
    completePendingRuleImport(
      _importCancelled ? WorkSourceImportOutcome.cancelled : WorkSourceImportOutcome.returned,
    );
    final target = rulesReturn;
    if (target == null) {
      widget.onClose?.call();
      return;
    }
    setState(() {
      pane = target;
      rulesReturn = null;
    });
    if (target == StreamPane.discovery) {
      unawaited(refreshConfiguredSources());
    }
  }

  // --------------------------------------------------------------------- work

  void openSubject(BangumiSubjectCandidate subject, {bool notify = true, bool playFallback = false}) {
    completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    pendingWorkImportRequest = null;
    armedAutoContinue = null;
    final generation = advanceWorkGeneration();
    _transitionGate.beginGeneration(generation, VelaPosterFlightScope.readOf(context),
        canFlush: _canFlushWork, commit: _commitDetailPatch);
    selectedWorkChapterKey = null;
    cancelDirectRead();
    cancelGraph();
    workAbort?.complete();
    final abort = Completer<void>();
    workAbort = abort;
    _relationsVisible = false;
    if (subject.id > 0) fallbackSelection = null;
    final favorite = favoriteIds.contains(subject.id);
    void apply() {
      activeSubject = widget.localBinding?.resolveSubject(subject, null) ?? subject;
      activeSubjectDetail = null;
      workModel = buildStreamWorkLoadingModel(
        subject: subject,
        isFavorite: favorite,
        generation: generation,
      );
      workBuilt = true;
      pane = StreamPane.work;
      notice = null;
      seriesGuideOpen = false;
      seriesGuideWorkId = null;
      seriesGuideRepository = null;
    }

    if (notify) {
      setState(apply);
    } else {
      apply();
    }
    unawaited(loadWorkDetail(subject, generation, abort, playFallback: playFallback));
  }

  Future<void> _loadSubjectDetail(
    int subjectId,
    int generation,
    Completer<void> abort,
    bool bypassCache,
  ) async {
    if (subjectId <= 0) return;
    final client = store.client;
    final initial = store.scope;
    try {
      final detail = await client.streamSubjectDetail(
        subjectId,
        bypassCache: bypassCache,
        abortTrigger: abort.future,
      );
      if (!mounted ||
          initial != store.scope ||
          detail == null ||
          detail.subjectId != subjectId ||
          abort.isCompleted ||
          generation != workGeneration ||
          activeSubject?.id != subjectId) {
        return;
      }
      activeSubject = widget.localBinding?.resolveSubject(activeSubject!, detail) ??
          resolveStreamSubject(activeSubject!, detail);
      activeSubjectDetail = resolveStreamDetail(activeSubject!, detail);
      _submitWork(generation, subjectId: subjectId,
          model: (m) => copyWorkModel(m, subjectDetail: activeSubjectDetail));
    } catch (_) {}
  }

  // Artwork projection owns only the URL. Preserve catalogue evidence
  // and resume identity even when the still mapper rebuilds chapter rows.
  WorkDetailViewModel _withStills(
    WorkDetailViewModel model,
    Map<int, String> stills,
  ) {
    final mapped = applyStreamEpisodeStills(model.seasons, stills,
        targetSeason: activeSubject == null ? null : streamSubjectSeason(activeSubject!, activeSubjectDetail));
    if (identical(mapped, model.seasons)) return model;
    return model.withSeasons(mapped);
  }

  Future<Map<int, String>> _fetchStills(
    BangumiSubjectCandidate subject,
    Completer<void> abort,
    Map<int, DateTime?> dates, {
    EpisodeAlignment? alignment,
  }) async {
    try {
      if (subject.id <= 0 || abort.isCompleted) return const {};
      final detail = activeSubjectDetail;
      return await store.client.fetchEpisodeStills(
        subject.id,
        name: (detail?.name.isNotEmpty ?? false) ? detail!.name : subject.name,
        nameCn: (detail?.nameCn.isNotEmpty ?? false)
            ? detail!.nameCn
            : subject.nameCn,
        aliases: [...subject.aliases, ...?detail?.aliases],
        year: int.tryParse(streamSubjectYear(detail) ?? ''),
        format: detail?.isMovie == true
            ? 'MOVIE'
            : detail?.platform.toUpperCase() == 'TV'
            ? 'TV'
            : null,
        episodeCount: alignment?.catalogComplete == true
            ? alignment!.seasonEpisodeNumbers.length
            : resolveStreamSubject(subject, detail).episodeCount,
        airDates: dates,
        catalogComplete: alignment?.catalogComplete ?? false,
        seasonNumber: alignment?.targetSeasonNumber,
        abortTrigger: abort.future,
      );
    } catch (_) {
      return const {};
    }
  }

  Future<void> _loadEpisodeStills(BangumiSubjectCandidate subject, int generation,
      Completer<void> abort, Future<Map<int, String>> pending) async {
    try {
      final initial = store.scope;
      final stills = await pending;
      if (initial != store.scope || !mounted || abort.isCompleted || stills.isEmpty ||
          generation != workGeneration || activeSubject?.id != subject.id) {
        return;
      }
      _submitWork(generation, subjectId: subject.id, model: (m) => _withStills(m, stills));
    } catch (_) {
      // A failed lookup leaves local frames eligible.
    } finally {
      if (mounted && workAbort == abort) _submitWork(generation, clearAbort: abort);
    }
  }

  Future<WorkDetailViewModel?> loadWorkDetail(
    BangumiSubjectCandidate subject,
    int generation,
    Completer<void> abort, {
    String? selectedChapterKey,
    bool playFallback = false,
    bool bypassCache = false,
  }) async {
    try {
      if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
      final initial = store.scope;
      bool current() => mounted && !abort.isCompleted && generation == workGeneration && initial == store.scope;
      if (!current()) return null;
      clearFrameTargets();
      if (_relationsVisible || store.client.cachedSeriesGraph(subject.id) != null) {
        _transitionGate.runWhenSettled(generation,
            canRun: () => _canFlushWork(generation) && activeSubject?.id == subject.id && _graphAbort == null,
            action: () => unawaited(_loadGraph(subject, generation, bypassCache)));
      }
      final cachedReady = subject.id > 0 ? store.readCachedEpisodeCatalog(subject.id) : null;
      bool fresh(BangumiDiscoverySnapshot<BangumiEpisodeCatalog>? cached) =>
          !bypassCache && cached != null && !cached.isExpiredAt((widget.clock ?? DateTime.now)());
      // Do not serialize catalogue I/O behind the detail, relation or rule lookups.
      Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>>? pendingCatalog;
      final cachedAndStarted = cachedReady?.then((cached) {
        if (current() && !fresh(cached)) {
          pendingCatalog = store.refreshEpisodeCatalog(
            subject.id,
            knownCount: subject.episodeCount,
            abortTrigger: abort.future,
          );
        }
        return cached;
      });
      final detailReady = _loadSubjectDetail(
        subject.id,
        generation,
        abort,
        bypassCache,
      );
      final localBinding = widget.localBinding;
      final previous = bypassCache ? null : localBinding?.cachedCatalog(subject.id);
      final relationsReady = localBinding != null && subject.id > 0 &&
              widget.storeFactory == null && previous?.relations == null
          ? loadStreamSeasonRelations(store.client, subject.id, abortTrigger: abort.future)
          : null;
      final resumeBinding = StreamResumeBinding(
        repositoryResolver: resolveRepo,
        localBinding: localBinding,
        metadataStore: store,
      );
      Future<StreamWorkResumeOverlay> loadResume(
        BangumiSubjectCandidate candidate,
        String workId,
        List<WorkChapterViewData> chapters,
      ) async {
        final projection = await resumeBinding.resolveWorkDetail(
          subjectId: candidate.id,
          workId: workId,
          chapters: chapters,
        );
        if (!current()) return StreamWorkResumeOverlay(chapters: chapters, resume: const WorkResumeViewData());
        final shell = mounted && !abort.isCompleted
            ? context.findAncestorWidgetOfExactType<VelaShellPage>()
            : null;
        return withStreamRecent(
          projection,
          shell?.controller.recentWatch ?? const [],
        );
      }

      final rawRuleSnapshot = await readRuleSnapshotString();
      if (!current()) return null;
      final ruleSnapshot = cachedRuleSnapshot(
        rawRuleSnapshot,
      );
      final ruleSources = _buildRuleSources(ruleSnapshot);
      Map<int, DateTime?> dates = const {};
      EpisodeAlignment? alignment;
      Future<List<WorkChapterViewData>> loadLocalChapters(
        BangumiSubjectCandidate s,
        List<BangumiEpisodeEntry> catalog,
        Future<void>? abortTrigger,
      ) async {
        if (catalog is StreamEpisodeCatalog) {
          alignment = catalog.alignment;
          dates = episodeStillTargets(catalog, catalog.alignment);
        }
        if (!current() || localBinding == null) return const <WorkChapterViewData>[];
        return localBinding.projectLocalChapters(s, catalog, abortTrigger, current: current);
      }

      final fallback = subject.id <= 0 ? fallbackSelection : null;
      final cached = await cachedAndStarted;
      if (!current()) return null;
      Future<void> preview() async {
        final latest = _transitionGate.latestModelFor(generation, workModel);
        if (!current() || latest?.allChapters.isNotEmpty == true) return;
        final model = await loadStreamWorkDetail(
          sourceMode: latest?.sourceMode ?? WorkSourceMode.localFirst,
          store: store,
          subject: subject,
          previewOnly: true,
          previewCatalog: cached?.value,
          previousCatalog: previous,
          generation: generation,
          isFavorite: favoriteIds.contains(subject.id),
          subjectDetail: activeSubjectDetail,
          isMovie: activeSubjectDetail?.isMovie ?? false,
          sharedSources: ruleSources,
          selectedChapterKey: selectedChapterKey,
        );
        final after = _transitionGate.latestModelFor(generation, workModel);
        if (!current() || model.allChapters.isEmpty || after?.allChapters.isNotEmpty == true) return;
        _submitWork(generation, subjectId: subject.id,
            count: playableRulesFromSnapshot(ruleSnapshot).length,
            model: (m) => copyWorkModel(model, sourceMode: m.sourceMode));
      }

      if (cached != null || previous?.isNotEmpty == true) await preview();
      if (!current()) return null;
      await detailReady;
      if (!current()) return null;
      if (activeSubjectDetail != null) await preview();
      if (!current()) return null;
      final relations = await relationsReady;
      if (!current()) return null;
      if (mounted && generation == workGeneration && !abort.isCompleted && _graphAbort == null &&
          subject.id > 0 && ruleSources.isNotEmpty && activeSubjectDetail?.platform.toUpperCase() == 'TV') {
        _transitionGate.runWhenSettled(generation,
            canRun: () => _canFlushWork(generation) && activeSubject?.id == subject.id && _graphAbort == null,
            action: () => unawaited(_loadGraph(subject, generation, bypassCache)));
      }
      if (!mounted || abort.isCompleted || generation != workGeneration) return null;
      final chosenRule = playableRulesFromSnapshot(ruleSnapshot)
          .where((r) => r.document.id == fallback?.ruleId)
          .singleOrNull;
      final fallbackAttempt = playAttempt;
      if (fallback != null && (!onlineAllowed || chosenRule == null || !fallback.matches(chosenRule))) {
        rejectStaleChoice();
        return null;
      }
      final fallbackChapters = fallback == null
          ? null
          : await buildFallbackChapters(
              subject,
              fallback,
              playableRulesFromSnapshot(ruleSnapshot),
            );
      if (!current()) return null;
      if (fallback != null) {
        final matches = await choiceCurrent(fallback);
        if (!current() || !onlineAllowed || fallbackAttempt != playAttempt) return null;
        if (!matches) {
          rejectStaleChoice();
          return null;
        }
      }
      final early = _fetchStills(subject, abort, const {}, alignment: previous?.alignment);
      final model = await loadStreamWorkDetail(
        sourceMode: workModel?.sourceMode ?? WorkSourceMode.localFirst,
        workId: fallback == null || chosenRule == null
            ? null
            : streamRuleWorkId(chosenRule, fallback.item, streamSubjectSeason(subject)),
        previewOnly: cached != null && pendingCatalog == null,
        pendingCatalog: pendingCatalog,
        previewCatalog: cached?.value,
        subjectDetail: activeSubjectDetail,
        relations: relations,
        previousCatalog: previous,
        isMovie: activeSubjectDetail?.isMovie ?? false,
        store: store,
        subject: subject,
        generation: generation,
        isFavorite: favoriteIds.contains(subject.id),
        abortTrigger: abort.future,
        localChaptersLoader: fallbackChapters != null
            ? (_, _, _) async => fallbackChapters
            : loadLocalChapters,
        sharedSources: ruleSources,
        resumeLoader: subject.id > 0 ? loadResume : null,
        selectedChapterKey: selectedChapterKey,
      );
      if (!current() || activeSubject?.id != subject.id) {
        return null;
      }
      if (fallback != null && (fallbackAttempt != playAttempt || !onlineAllowed)) return null;
      final currentModel = _transitionGate.latestModelFor(generation, workModel);
      final priorKey = selectedWorkChapterKey ?? selectedChapterKey;
      final prior = currentModel?.chapterByKey(priorKey);
      final replacement = prior == null || prior.episodeNumber == null
          ? null
          : model.allChapters
                .where(
                  (c) =>
                      c.kind == prior.kind &&
                      (c.seasonNumber == prior.seasonNumber ||
                          (prior.seasonNumber == null && c.seasonNumber == 1 &&
                              relations?.hasPrequel != true && streamSubjectSeason(subject, activeSubjectDetail) == null)) &&
                      (prior.chapterKey.startsWith('provisional:') && c.catalogComplete
                          ? provisionalResumeNumber(c.seasonNumber, c.episodeNumber,
                              c.absoluteEpisodeNumber, c.seasonEpisodeNumber)
                          : c.episodeNumber) == prior.episodeNumber,
                )
                .singleOrNull;
      // A sparse directory may identify the selected row without proving a
      // season-wide offset. Keep the source rows only if that match is absent.
      if (prior != null &&
          prior.chapterKey.startsWith('provisional:') &&
          replacement?.chapterKey.startsWith('bangumi:') != true &&
          model.allChapters.every((c) => !c.catalogComplete) &&
          (prior.sources.any((s) => s.routes.any((r) => r.routeId.startsWith('stream-index:'))) ||
              !model.allChapters.any((c) => c.chapterKey == priorKey))) {
        if (workAbort == abort) _submitWork(generation, clearAbort: abort);
        return currentModel;
      }
      final loadedModel = copyWorkModel(
        model,
        selectedChapterKey: model.chapterByKey(priorKey)?.chapterKey ?? replacement?.chapterKey,
        sourceMode: currentModel?.sourceMode,
        relatedGroups: currentModel?.relatedGroups,
        relatedLoading: currentModel?.relatedLoading,
        relatedFailed: currentModel?.relatedFailed,
        isFavorite: favoriteIds.contains(subject.id),
        subjectDetail: activeSubjectDetail,
      );
      _submitWork(
        generation,
        subjectId: subject.id,
        immediate: playFallback,
        hasSources: hasConfiguredSourcesIn(rawRuleSnapshot),
        count: playableRulesFromSnapshot(ruleSnapshot).length,
        chapterKey: loadedModel.selectedChapterKey ?? loadedModel.allChapters.firstOrNull?.chapterKey,
        model: (_) => loadedModel,
      );
      // Only the originating tap may start playback. Refreshes only project the directory.
      if (playFallback &&
          fallback != null &&
          pane == StreamPane.work &&
          fallbackAttempt == playAttempt &&
          identical(fallback, fallbackSelection)) {
        final row = loadedModel.allChapters.firstOrNull;
        if (row == null) {
          setState(() => notice = '该来源没有可确认的正片线路');
        } else {
          unawaited(handleWorkPlay(WorkPlayRequest(
            workId: loadedModel.workId, chapterKey: row.chapterKey,
            seasonKey: loadedModel.seasonKeyOfChapter(row.chapterKey),
            sourceId: row.sources.single.sourceId, routeId: row.sources.single.routes.first.routeId,
            generation: generation, startPositionMs: 0, reason: WorkPlayReason.chapterTap,
          )));
        }
      }
      final pending = early.then<Map<int, String>>((stills) {
        if (!current() || alignment == null) return stills;
        return _fetchStills(subject, abort, dates, alignment: alignment);
      });
      unawaited(_loadEpisodeStills(activeSubject!, generation, abort, pending));
      return loadedModel;
    } catch (_) {
      if (!mounted ||
          abort.isCompleted ||
          generation != workGeneration ||
          activeSubject?.id != subject.id) {
        return null;
      }
      final previous = workModel;
      if (previous == null) return null;
      setState(() {
        workModel = copyWorkModel(
          previous,
          isLoading: false,
          clearLoadingStage: true,
          failureMessage: '作品详情加载失败，请重试',
        );
        workAbort = null;
      });
      return null;
    }
  }

  List<WorkPlaySourceViewData> _buildRuleSources(StreamRuleBindingSnapshot snapshot) => [
    for (final source in snapshot.enabledSources)
      WorkPlaySourceViewData(
        sourceId: encodeStreamRuleSourceId(source.ruleId, source.version),
        displayName: source.name.trim().isEmpty ? source.ruleId : source.name.trim(),
        detailLabel: source.compiled.compatible && (source.compiled.playReady || source.compiled.requiresWebview)
            ? '在线播放' : '不可用',
        isLocal: false,
        availability: source.compiled.compatible && (source.compiled.playReady || source.compiled.requiresWebview)
            ? SourceItemAvailability.available : SourceItemAvailability.disabled,
        routes: const [WorkPlayRouteViewData(routeId: 'stream-auto', label: '自动线路')],
      ),
  ];

  Future<void> openSeriesGuide() async {
    final model = workModel;
    if (model == null) return;
    final repository = await resolveRepo();
    if (!mounted) return;
    if (repository == null) {
      setState(() => notice = '系列指南需要本地片库');
      return;
    }
    setState(() {
      seriesGuideOpen = true;
      seriesGuideWorkId = model.workId;
      seriesGuideRepository = repository;
      notice = null;
    });
  }

  void closeSeriesGuide() {
    if (!seriesGuideOpen) return;
    setState(() {
      seriesGuideOpen = false;
      seriesGuideWorkId = null;
      seriesGuideRepository = null;
    });
  }

  Future<void> handleGuideOpenChapter(
    SeriesGuideChapterOpenRequest request,
  ) async {
    final model = workModel;
    if (model == null) {
      closeSeriesGuide();
      return;
    }
    final chapter = model.chapterByKey(request.episodeKey);
    closeSeriesGuide();
    if (chapter == null) {
      if (mounted) setState(() => notice = '指南章节已返回作品详情');
      return;
    }
    await handleWorkPlay(WorkPlayRequest(
      workId: model.workId,
      seasonKey: model.seasonKeyOfChapter(chapter.chapterKey) ?? model.selectedSeasonKey,
      chapterKey: chapter.chapterKey,
      generation: model.generation,
      startPositionMs: 0,
      reason: WorkPlayReason.chapterTap,
    ));
  }

  Future<void> handleGuideOpenWork(String localWorkId) async {
    final model = workModel;
    closeSeriesGuide();
    if (model == null || localWorkId == model.workId) return;
    if (mounted) setState(() => notice = '已返回当前作品详情');
  }

  void backFromWork() {
    _transitionGate.cancelGeneration();
    cancelGraph();
    workAbort?.complete();
    workAbort = null;
    completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    pendingWorkImportRequest = null;
    armedAutoContinue = null;
    setState(() {
      clearFrameTargets();
      advanceWorkGeneration();
      cancelDirectRead();
      workBuilt = false;
      activeSubject = null;
      activeSubjectDetail = null;
      workModel = null;
      seriesGuideOpen = false;
      seriesGuideWorkId = null;
      seriesGuideRepository = null;
      pane = StreamPane.discovery;
    });
    widget.onWorkBack?.call();
  }

  void cancelWorkLoading() {
    _transitionGate.cancelGeneration();
    cancelGraph();
    workAbort?.complete();
    workAbort = null;
    final model = workModel;
    if (!mounted || model == null) return;
    setState(() {
      workModel = copyWorkModel(
        model,
        isLoading: false,
        clearLoadingStage: true,
        failureMessage: '已取消加载',
      );
    });
  }

  void retryWorkLoading() {
    final subject = activeSubject;
    if (subject == null) return;
    final mode = workModel?.sourceMode ?? WorkSourceMode.localFirst;
    cancelDirectRead();
    failedVerification = null;
    store.client.clearEpisodeStillsCache(subject.id);
    completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    pendingWorkImportRequest = null;
    armedAutoContinue = null;
    final generation = advanceWorkGeneration();
    _transitionGate.cancelGeneration();
    cancelGraph();
    workAbort?.complete();
    final abort = Completer<void>();
    workAbort = abort;
    setState(() {
      activeSubjectDetail = null;
      workModel = buildStreamWorkLoadingModel(
        subject: subject,
        sourceMode: mode,
        isFavorite: favoriteIds.contains(subject.id),
        generation: generation,
      );
    });
    if (subject.id <= 0 && fallbackSelection?.currentRoute != true) {
      workAbort = null;
      workModel = copyWorkModel(workModel!, isLoading: false, clearLoadingStage: true,
          failureMessage: '请重新搜索并选择播放来源');
      return;
    }
    unawaited(loadWorkDetail(subject, generation, abort, bypassCache: true));
  }

  void onWorkFavoriteChanged(bool value) {
    final subject = activeSubject;
    if (subject == null) return;
    unawaited(setFavorite(subject, value));
  }

  Future<WorkSourceImportOutcome> handleAddPlaySource(WorkSourceImportRequest request) {
    final model = workModel;
    if (pane != StreamPane.work || request.generation != workGeneration || activeSubject == null ||
        model == null || model.workId != request.workId || model.chapterByKey(request.chapterKey) == null) {
      return Future.value(WorkSourceImportOutcome.cancelled);
    }
    completePendingRuleImport(WorkSourceImportOutcome.cancelled);
    armedAutoContinue = null;
    cancelGraph();
    workAbort?.complete();
    workAbort = null;
    pendingWorkImportRequest = request;
    _importCancelled = false;
    final completer = pendingRuleImport = Completer<WorkSourceImportOutcome>();
    openRules(returnTo: StreamPane.work, tab: SourcesTab.discover);
    _importRevisions = (rulesViewRevision, repositoryViewRevision);
    return completer.future;
  }

  VoidCallback get onRepositoryContinueIntent {
    final owner = pendingRuleImport;
    return () {
      if (owner != null && pendingRuleImport == owner && pane == StreamPane.rules) {
        unawaited(_returnFromImport(play: true));
      }
    };
  }

  Future<void> _returnFromImport({required bool play}) async {
    final request = pendingWorkImportRequest;
    final pending = pendingRuleImport;
    final subject = activeSubject;
    if (!mounted || request == null || pending == null || pending.isCompleted) return;
    final generation = request.generation;
    bool matches() => generation == workGeneration && workModel?.workId == request.workId &&
        workModel?.chapterByKey(request.chapterKey) != null &&
        workModel?.seasonKeyOfChapter(request.chapterKey) == request.seasonKey;
    if (subject == null || !matches() || rulesReturn != StreamPane.work) {
      completePendingRuleImport(WorkSourceImportOutcome.cancelled);
      return;
    }
    // Commit only to the retained detail. Leaving rules synchronously also
    // consumes a repeated confirmation before either reload can race.
    setState(() {
      pane = StreamPane.work;
      rulesReturn = null;
      selectedWorkChapterKey = request.chapterKey;
    });
    final attempt = playAttempt;
    final abort = workAbort = Completer<void>();
    final loaded = await loadWorkDetail(subject, generation, abort, selectedChapterKey: request.chapterKey);
    if (!mounted || pendingRuleImport != pending) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || pendingRuleImport != pending) return;
    if (abort.isCompleted || pane != StreamPane.work || !matches() ||
        selectedWorkChapterKey != request.chapterKey || playAttempt != attempt ||
        !TickerMode.valuesOf(context).enabled) {
      completePendingRuleImport(WorkSourceImportOutcome.cancelled);
      return;
    }
    if (loaded == null || loaded.workId != request.workId) {
      completePendingRuleImport(WorkSourceImportOutcome.failed);
      return;
    }
    // WorkDetailView dispatches playback only for succeeded.
    if (play) {
      armedAutoContinue = AutoContinueToken(
        generation: generation, workId: request.workId, chapterKey: request.chapterKey,
      );
    }
    completePendingRuleImport(play ? WorkSourceImportOutcome.succeeded : WorkSourceImportOutcome.saved);
  }
}
