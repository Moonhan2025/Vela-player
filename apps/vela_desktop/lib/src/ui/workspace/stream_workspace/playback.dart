import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../app/stream_play/management_index.dart' hide StreamPlayChapter;
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../vela_shell_page.dart';
import '../stream_discovery_binding.dart';
import '../stream_rule_binding.dart';
import '../stream_source_snapshot_binding.dart' show PreferenceIssue, StreamSourceSnapshotDocument;
import '../work_detail_view.dart';
import '../work_source_probe_sheet.dart';
import 'session.dart';

List<String> subtitleSequelQueries(BangumiSeriesGraph graph, String platform,
    Map<int, BangumiSubjectCandidate> offline) {
  if (!graph.complete || graph.truncated || graph.rejectedIds.rejectOverflow ||
      platform.toUpperCase() != 'TV') {
    return const [];
  }
  final root = graph.nodes.where((n) => n.subject.id == graph.rootId).singleOrNull;
  if (root == null || seriesSeason(root.subject.name) != null ||
      seriesSeason(root.subject.nameCn) != null) {
    return const [];
  }
  final id = graph.prequels[graph.rootId]?.singleOrNull;
  if (id == null || graph.rejectedIds.contains(id) ||
      graph.prequels[id]?.isNotEmpty == true) { return const []; }
  final prior = graph.nodes.where((n) => n.subject.id == id).singleOrNull;
  if (prior == null || (prior.season ?? 1) != 1 || prior.part != null) return const [];
  final subject = prior.subject;
  final translated = offline[subject.id];
  return {
    for (final name in [subject.nameCn, subject.name, ...subject.aliases,
      ?translated?.name, ?translated?.nameCn, ...?translated?.aliases])
      if (name.trim().isNotEmpty && !MediaTitleSanitizer.hasMovieHint(name))
        '${name.trim()} 第二季',
  }.toList();
}

abstract class StreamPlaybackState extends StreamSessionState {
  WorkSourceProbePlaySelection? fallbackSelection;
  void rememberFallback(
    BangumiSubjectCandidate subject,
    WorkSourceProbePlaySelection choice,
  ) {
    fallbackSelection = choice;
    _confirmed.removeWhere((key, _) => key.$1.startsWith('stream:'));
  }

  List<String> seriesQueries = const [];
  Map<String, CompiledStreamRule> _warmRules = {};
  List<CompiledStreamRule> stableRules(StreamRuleBindingSnapshot snapshot) {
    final rules = playableRulesFromSnapshot(snapshot);
    _warmRules = {
      for (final rule in rules) catalogRuleRevision(rule): _warmRules[catalogRuleRevision(rule)] ?? rule,
    };
    return _warmRules.values.toList();
  }

  StreamEpisodeQuery? queryForDetail(WorkDetailViewModel model, String key) {
    final subject = activeSubject;
    if (subject == null) return null;
    return _buildPlayChapters(subject, model).where((c) => c.episode.episodeKey == key).firstOrNull?.query;
  }

  final _confirmed = <(String, String?), WorkSourceProbePlaySelection>{};
  final _needsReselect = <String>{};
  final _numbering = <(String, String, int, String?), int>{};

  @visibleForTesting
  static String? numberingKey(StreamRuleSearchItem? item) =>
      item?.url?.toString() ?? item?.id ?? item?.source ?? item?.name;

  final _probeContext = <String, (String, DateTime)>{};
  final _lastRoad = <(String, String), int>{};

  StreamRequestCancellation? _directRead;
  // Notify only the pending handoffs that subscribed to this workspace.
  final _workChanges = ValueNotifier<int>(0);

  int advanceWorkGeneration() {
    final next = ++workGeneration;
    _workChanges.value = next;
    return next;
  }

  @override
  void dispose() {
    advanceWorkGeneration();
    _workChanges.dispose();
    cancelDirectRead();
    super.dispose();
  }

  @override
  void onSourceModeChanged() => cancelDirectRead();

  bool get onlineAllowed => workModel?.sourceMode != WorkSourceMode.localOnly;

  bool _hasRuleDirectory(WorkChapterViewData row) =>
      !row.catalogComplete && row.sources.any((source) =>
          source.routes.any((route) => route.routeId.startsWith('stream-index:')));

  void invalidateRuleRoute() {
    _directRead?.cancel();
    _directRead = null;
    _needsReselect.addAll(_confirmed.keys.map((key) => key.$1));
    if (fallbackSelection != null && workModel != null) _needsReselect.add(workModel!.workId);
    _confirmed.clear();
    _numbering.clear();
    _lastRoad.clear();
    _probeContext.clear();
    workProbeCache.clear();
    StreamCatalogCache.shared.invalidate();
    fallbackSelection = null;
    failedVerification = null;
    final model = workModel;
    if (model == null || activeSubject == null) return;
    final fallback = activeSubject!.id <= 0;
    if (fallback) {
      workAbort?.complete();
      workAbort = null;
    }
    // Keep Bangumi rows. Only the provisional rows populated by rule
    // directories carry a route-specific stream index.
    if (!fallback && !model.allChapters.any(_hasRuleDirectory)) return;
    final seasons = [
      if (!fallback)
        for (final season in model.seasons)
          WorkSeasonViewData(
            seasonKey: season.seasonKey, label: season.label,
            chapters: [
              for (final row in season.chapters)
                if (!_hasRuleDirectory(row)) row,
            ],
          ),
    ];
    setState(() {
      selectedWorkChapterKey = null;
      workModel = copyWorkModel(model, seasons: seasons, isLoading: fallback ? false : null,
          clearLoadingStage: fallback, failureMessage: '网络路线已更改，请重新搜索并选择播放来源');
    });
  }

  void rejectStaleChoice() {
    if (mounted) setState(() => notice = '播放来源规则已更改，请重新选择');
  }

  Future<bool> choiceCurrent(WorkSourceProbePlaySelection choice) async {
    final snapshot = cachedRuleSnapshot(await readRuleSnapshotString());
    return playableRulesFromSnapshot(snapshot).any(choice.matches);
  }

  void cancelDirectRead() {
    _directRead?.cancel();
    _directRead = null;
    _playAttempt++;
  }

  Future<List<StreamRuleChapterRoad>> _roads(
    CompiledStreamRule rule,
    LogicalEpisodeKey key,
    StreamEpisodeQuery query,
    WorkSourceProbePlaySelection? choice, [
    StreamRequestCancellation? cancellation,
  ]) async {
    if (!onlineAllowed || choice != null && !choice.matches(rule)) return [];
    final intent = playAttempt;
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    var roads = <StreamRuleChapterRoad>[];
    final input = directoryProbeInput(
      pool: pool,
      rules: [rule],
      work: query,
      episode: key,
      manualRuleId: rule.document.id,
      manualWorkKeyword: choice?.keyword,
      manualWorkIndex: choice?.workIndex,
      manualWorkItem: choice?.item,
      onRoads: (_, list) => roads = list,
    );
    final cancel = cancellation ?? StreamRequestCancellation();
    final settings = VelaNetworkSettingsStore.instance;
    settings.listenable.addListener(cancel.cancel);
    workAbort?.future.then((_) => cancel.cancel());
    final timer = Timer(pool.requestTimeout * 2, cancel.cancel);
    try {
      final result = await discoverCatalog(StreamEpisodeProbe(input, null), rule, cancel, catalogFor(input));
      return !onlineAllowed || intent != playAttempt || cancel.isCancelled ? [] : result.match?.chapterRoads ?? roads;
    } catch (_) {
      return [];
    } finally {
      timer.cancel();
      settings.listenable.removeListener(cancel.cancel);
    }
  }

  Future<List<WorkChapterViewData>> buildFallbackChapters(
    BangumiSubjectCandidate subject,
    WorkSourceProbePlaySelection choice,
    List<CompiledStreamRule> rules, {
    StreamRequestCancellation? cancellation,
    bool movie = false,
    int? target,
  }) async {
    final rule = rules.where((r) => r.document.id == choice.ruleId).firstOrNull;
    if (!onlineAllowed || rule == null || !choice.matches(rule)) return [];
    final season = streamSubjectSeason(subject, activeSubjectDetail);
    final id = subject.id > 0 ? 'bangumi:${subject.id}' : streamRuleWorkId(rule, choice.item, season);
    final selectedSeason = streamNamedSeason([choice.item.name]);
    if (selectedSeason != null && season != null && selectedSeason != season) return [];
    final aliases = [subject.name, subject.nameCn, choice.item.name];
    final single = movie || MediaTitleSanitizer.hasMovieHint(subject.name);
    final query = StreamEpisodeQuery(
      aliases: aliases,
      episodeNumber: single ? null : target ?? 1,
      seasonNumber: season,
      kind: single ? StreamEpisodeKind.movie : StreamEpisodeKind.episode,
      singleFeature: single,
    );
    final roads = await _roads(
      rule,
      LogicalEpisodeKey(id, provisionalEpisodeKey(id, season, single ? 1 : target ?? 1, movie: single)),
      query,
      choice,
      cancellation,
    );
    if (cancellation?.isCancelled == true) return [];
    final matches = matchStreamChapterRoads(
      work: query,
      confirmedSeasonNumber: selectedSeason,
      roads: [
        for (final road in roads)
          StreamChapterRoad(
            roadIndex: road.index,
            roadNumber: road.number,
            roadName: road.name,
            chapterNames: [for (final chapter in road.episodes) chapter.name],
          ),
      ],
    );
    final byNumber = <int, List<WorkPlayRouteViewData>>{};
    for (final road in matches) {
      if (road.numberingConflict) continue;
      final numbers = <int, int>{};
      for (final match in road.matches) {
        final number = single ? 1 : match.parsedEpisodeNumber;
        if (number == null ||
            number <= 0 ||
            match.parsedSegmentPart != StreamSegmentPart.none ||
            match.parsedSegmentNumber != null ||
            (!single && match.parsedKind != null) ||
            (match.tier != StreamMatchTier.exactAllowed &&
                (single || match.reason != StreamMatchReason.episodeNumberMismatch)) ||
            RegExp(
              r'\d+\.\d+|预告|特典|合集|特别篇|特別篇|\b(?:ova|oad|pv|sp)\s*\d*',
              caseSensitive: false,
            ).hasMatch(match.rawName)) {
          continue;
        }
        numbers[number] = (numbers[number] ?? 0) + 1;
      }
      for (final entry in numbers.entries) {
        if (entry.value != 1) continue;
        (byNumber[entry.key] ??= []).add(
          WorkPlayRouteViewData(routeId: 'stream-index:${road.roadIndex}', label: '线路 ${road.roadNumber}'),
        );
      }
    }
    final ordered = byNumber.keys.toList()..sort();
    return [
      for (final n in ordered)
        WorkChapterViewData(
          chapterKey: !single && subject.id <= 0 && choice.openDetail
              ? widget.fallbackDetailEpisodeKey?.call(id, season, n) ?? 'ep$n'
              : provisionalEpisodeKey(id, season, n, movie: single),
          title: single ? '正片' : '第 ${n.toString().padLeft(2, '0')} 集',
          episodeNumber: single ? null : n,
          seasonNumber: season,
          year: streamSubjectYear(activeSubjectDetail),
          originalTitle: subject.name,
          sources: [
            WorkPlaySourceViewData(
              sourceId: encodeStreamRuleSourceId(choice.ruleId, rule.document.version),
              displayName: choice.ruleName,
              isLocal: false,
              routes: byNumber[n]!,
            ),
          ],
        ),
    ];
  }

  Future<List<WorkPlayRouteViewData>> loadRoads(
    String sourceId,
    String chapterKey,
  ) async {
    final model = workModel;
    final subject = activeSubject;
    final source = decodeStreamRuleSourceId(sourceId);
    if (!onlineAllowed || model == null || subject == null || source == null) return [];
    final attempt = playAttempt;
    final rules = playableRulesFromSnapshot(
      cachedRuleSnapshot(await readRuleSnapshotString()),
    );
    final rule = rules
        .where(
          (r) =>
              r.document.id == source.ruleId &&
              r.document.version == source.version,
        )
        .firstOrNull;
    if (rule == null || !mounted || !onlineAllowed || attempt != playAttempt || model.generation != workGeneration) {
      return [];
    }
    final chapter = _buildPlayChapters(
      subject,
      model,
    ).where((e) => e.episode.episodeKey == chapterKey).firstOrNull;
    if (chapter == null) return [];
    final choice =
        _confirmed[(model.workId, model.seasonKeyOfChapter(chapterKey))] ??
        (subject.id <= 0 ? fallbackSelection : null);
    if (choice == null && (subject.id <= 0 || _needsReselect.contains(model.workId))) return [];
    if (choice != null && choice.ruleId == source.ruleId && !choice.matches(rule)) {
      rejectStaleChoice();
      return [];
    }
    final controller = context.findAncestorWidgetOfExactType<VelaShellPage>()?.controller;
    final previous = controller?.lastStreamIntent;
    final cached =
        previous != null &&
            previous.ruleNetworkRevision == VelaNetworkSettingsStore.instance.ruleNetworkRevision &&
            previous.workId == model.workId &&
            previous.rules.any(
              (r) =>
                  r.document.id == source.ruleId &&
                  catalogRuleRevision(r) == catalogRuleRevision(rule),
            ) &&
            (choice == null || identical(previous.manualWorkItem, choice.item))
        ? controller?.cachedStreamRoads(source.ruleId)
        : null;
    final list =
        cached ??
        await _roads(
          rule,
          chapter.episode,
          chapter.query,
          choice?.ruleId == source.ruleId ? choice : null,
        );
    if (!onlineAllowed || attempt != playAttempt || !mounted) return [];
    return roadRoutes(list, _lastRoad[(model.workId, source.ruleId)]);
  }

  static List<WorkPlayRouteViewData> roadRoutes(
    List<StreamRuleChapterRoad> list, int? lastIndex,
  ) {
    return [
      for (final road in list)
        if (road.episodes.isNotEmpty) WorkPlayRouteViewData(
          routeId: 'stream-index:${road.index}',
          label: '线路 ${road.number}',
          available: road.episodes.isNotEmpty,
          detailLabel:
              '${road.episodes.length} 集${lastIndex == road.index ? " · 上次成功" : ""}',
        ),
    ];
  }

  ({int generation, VoidCallback open})? failedVerification;
  int _playAttempt = 0;
  int get playAttempt => _playAttempt;

  Future<void> handleWorkPlay(WorkPlayRequest request) async {
    cancelDirectRead();
    await _playWork(request);
  }

  Future<StreamSessionResult?> _playWork(WorkPlayRequest request,
      {CompiledStreamRule? verifiedRule, WorkSourceProbePlaySelection? pending}) async {
    final verifiedRuleId = verifiedRule?.document.id;
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return null;
    if (model.networkScope != store.scope || request.generation != workGeneration || request.workId != model.workId) {
      armedAutoContinue = null;
      return null;
    }
    final origin = store;
    final scope = origin.scope;
    final originWorkGeneration = workGeneration;
    final detailScope = (
      scope: scope,
      changes: Listenable.merge([
        _workChanges, origin.memoryChanges, BangumiDiscoveryCache.changes,
        VelaNetworkSettingsStore.instance.bangumiChanges,
      ]),
      isScopeStillValid: () => mounted && workGeneration == originWorkGeneration && origin.scope == scope,
    );
    final attempt = ++_playAttempt;
    final revision = VelaNetworkSettingsStore.instance.revision;
    if (failedVerification != null) setState(() => failedVerification = null);
    bool current() =>
        mounted &&
        attempt == _playAttempt &&
        request.generation == workGeneration &&
        model.networkScope == store.scope &&
        workModel?.sourceMode == model.sourceMode &&
        revision == VelaNetworkSettingsStore.instance.revision;
    final autoContinue =
        request.reason == WorkPlayReason.autoContinueAfterImport;
    if (autoContinue && verifiedRuleId == null) {
      final armed = armedAutoContinue;
      armedAutoContinue = null;
      if (armed == null ||
          armed.generation != request.generation ||
          armed.workId != request.workId ||
          armed.chapterKey != request.chapterKey) {
        return null;
      }
    } else {
      armedAutoContinue = null;
    }
    final sourceId = request.sourceId;
    if (model.sourceMode != WorkSourceMode.onlineOnly &&
        (sourceId?.startsWith('ls:') == true || request.routeId?.startsWith('lr:') == true)) {
      final binding = widget.localBinding;
      final callback = widget.onPlayLocalTarget;
      if (binding == null || callback == null) {
        if (mounted) setState(() => notice = '本地来源暂不支持播放');
        return null;
      }
      final target = await binding.resolvePlaybackTarget(
        subjectId: subject.id,
        chapterKey: request.chapterKey,
        sourceId: sourceId,
        routeId: request.routeId,
      );
      if (!mounted || !current()) return null;
      if (target == null) {
        setState(() => notice = '本地来源不可用，请重新扫描或选择在线来源');
        return null;
      }
      setState(() => notice = null);
      final shell = context.findAncestorWidgetOfExactType<VelaShellPage>();
      final chapters = _buildPlayChapters(subject, model);
      final selected = chapters.where((c) => c.episode.episodeKey == request.chapterKey).firstOrNull;
      if (shell == null || selected == null) {
        await callback(target);
        return null;
      }
      final snapshot = model.sourceMode == WorkSourceMode.localOnly
          ? StreamRuleBindingSnapshot.empty()
          : cachedRuleSnapshot(await readRuleSnapshotString());
      if (!current()) return null;
      await shell.controller.openStreamPlay(
        PlaybackLaunchIntent.online(
          detailScope: detailScope,
          workId: model.workId,
          selectedEpisode: selected.episode,
          chapters: chapters,
          rules: playableRulesFromSnapshot(snapshot),
          autoSelectSource: snapshot.autoSelectSource,
          sourceMode: StreamSourceMode.values.byName(model.sourceMode.name),
          startPositionMs: request.reason == WorkPlayReason.startFromBeginning ? 0 : null,
          initialLocalTarget: (episode: target.logicalEpisodeKey, source: target.source),
          onVerifiedPlayback: _recordVerifiedPlayback,
        ),
      );
      return null;
    }
    if (model.sourceMode == WorkSourceMode.localOnly) {
      setState(() => notice = '本集没有可用的本地文件');
      return null;
    }
    final snapshot = cachedRuleSnapshot(
      await readRuleSnapshotString(),
    );
    if (!current()) return null;
    final playable = stableRules(snapshot);
    if (verifiedRule != null && !playable.any((r) =>
        catalogRuleRevision(r) == catalogRuleRevision(verifiedRule))) {
      invalidateStreamRule(verifiedRule.document.id);
      rejectStaleChoice();
      return null;
    }
    final selectedSource = decodeStreamRuleSourceId(sourceId);
    final key = (model.workId, model.seasonKeyOfChapter(request.chapterKey));
    final remembered = pending ?? _confirmed[key] ?? (subject.id <= 0 ? fallbackSelection : null);
    if (remembered == null && (subject.id <= 0 || _needsReselect.contains(model.workId))) {
      setState(() => notice = '网络路线已更改，请重新搜索并选择播放来源');
      return null;
    }
    if ((selectedSource != null && !playable.any((r) =>
        r.document.id == selectedSource.ruleId && r.document.version == selectedSource.version)) ||
        (remembered != null && (subject.id <= 0 || remembered.ruleId == (verifiedRuleId ?? selectedSource?.ruleId)) &&
          !playable.any(remembered.matches))) {
      rejectStaleChoice();
      return null;
    }
    if (playable.isEmpty) {
      if (mounted) {
        setState(() => notice = '尚未配置可用的在线播放来源，请先在播放来源设置中导入并启用规则');
      }
      return null;
    }
    var manualRuleId = verifiedRuleId ?? decodeStreamRuleSourceId(sourceId)?.ruleId;
    if (sourceId != null || verifiedRuleId != null) {
      if (manualRuleId == null ||
          !playable.any((rule) => rule.document.id == manualRuleId)) {
        if (mounted) {
          setState(() => notice = '所选播放来源不可用，请重新选择');
        }
        return null;
      }
    } else if (autoContinue &&
        !snapshot.autoSelectSource &&
        playable.isNotEmpty) {
      manualRuleId = playable.last.document.id;
    } else if (subject.id <= 0 && fallbackSelection != null) {
      manualRuleId = (remembered ?? fallbackSelection!).ruleId;
      if (!playable.any((r) => r.document.id == manualRuleId)) {
        if (mounted) setState(() => notice = '该来源已停用，请重新选择');
        return null;
      }
    } else if (!snapshot.autoSelectSource) {
      if (mounted) setState(() => notice = '请选择播放来源');
      return null;
    }
    if (!current()) return null;
    final choice =
        remembered != null &&
            manualRuleId == remembered.ruleId &&
            playable.any(remembered.matches)
        ? remembered
        : null;
    final projected = _buildPlayChapters(subject, model, ruleId: manualRuleId, choice: choice);
    // Keep unverified placeholders visible in the detail, never queue them
    // as chapters of the selected rule item.
    final chapters = choice != null && request.chapterKey.startsWith('provisional:')
        ? projected.where((c) => c.episode.episodeKey == request.chapterKey ||
            model.chapterByKey(c.episode.episodeKey)?.sources.any((s) =>
              decodeStreamRuleSourceId(s.sourceId)?.ruleId == choice.ruleId &&
              s.routes.any((route) => route.routeId.startsWith('stream-index:'))) == true).toList()
        : projected;
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode.episodeKey == request.chapterKey) {
        selected = chapter;
        break;
      }
    }
    if (selected == null) {
      if (mounted) setState(() => notice = '该章节暂不支持在线播放');
      return null;
    }
    final callback = widget.onPlayIntent;
    if (callback == null) {
      if (mounted) setState(() => notice = '在线播放尚未接入播放器');
      return null;
    }
    final explicitStartMs = switch (request.reason) {
      WorkPlayReason.startFromBeginning => 0,
      // A saved zero is authoritative. Without a matching resume entry,
      // leave the source partition free to supply its own breakpoint.
      WorkPlayReason.continueWatching =>
        request.startPositionMs > 0 || (model.resume.chapterKey == request.chapterKey && model.resume.positionMs == 0)
            ? request.startPositionMs
            : null,
      WorkPlayReason.explicitNearby =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.chapterTap =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.autoContinueAfterImport => null,
    };
    final index = request.routeId?.startsWith('stream-index:') == true
        ? int.tryParse(request.routeId!.split(':').last)
        : null;
    // A direct selection can precede the detail preheat that normally
    // installs the session reader. Keep the repository reader for that case.
    final read = snapshotBinding?.readRuleSnapshot ?? workspaceStore.readRuleSnapshot;
    final intent = PlaybackLaunchIntent.online(
      readEnabledRules: () async {
        final raw = await read();
        if (raw == null) return null;
        return playableRulesFromSnapshot(cachedRuleSnapshot(raw));
      },
      detailScope: detailScope,
      ruleNetworkRevision: choice?.ruleNetworkRevision,
      sourceMode: StreamSourceMode.values.byName(model.sourceMode.name),
      manualWorkKeyword: choice?.keyword,
      manualWorkIndex: choice?.workIndex,
      manualWorkItem: choice?.item,
      workId: model.workId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: playable,
      autoSelectSource: snapshot.autoSelectSource,
      manualRuleId: manualRuleId,
      manualRoadName: decodeStreamRoadRouteId(request.routeId),
      manualRoadIndex: index,
      explicitNearbyAttempt: request.reason == WorkPlayReason.explicitNearby,
      automatic: false,
      isPlaying: false,
      startPositionMs: explicitStartMs,
      onVerifiedPlayback: (id, version, uri) {
        if (current() && id == manualRuleId) {
          if (index != null) _lastRoad[(model.workId, id)] = index;
          if (pending != null && choice == pending && pending.currentRoute &&
              playable.any((rule) => rule.document.version == version && pending.matches(rule))) {
            _needsReselect.remove(model.workId);
            _confirmed[key] = pending;
          }
        }
        return _recordVerifiedPlayback(id, version, uri);
      },
    );
    setState(() => notice = null);
    if (callback is! Future<StreamSessionResult?> Function(StreamPlayIntent)) {
      await callback(intent);
      return null;
    }
    final result = await callback(intent);
    if (!current() || result == null) return result;
    if (verifiedRuleId == null && result.outcome == StreamSessionOutcome.failed) {
      final restricted = playable.where((rule) =>
          (manualRuleId == null || manualRuleId == rule.document.id) &&
          (const {'site_blocked','challenge_detected','manual_verification_required'}.contains(
              streamRuleRestriction(rule.document.id)) ||
              (manualRuleId != null && (result.message?.contains('验证') ?? false)))).toList();
      Future<void> choose() async {
        if (!current() || failedVerification == null) return;
        setState(() => failedVerification = null);
        final selectedRule = await showWorkspaceDialog<CompiledStreamRule>(
          (dialog) => workspaceSimpleDialog(dialog, SimpleDialog(
            title: const Text('打开验证窗口'),
            children: [
              for (final rule in restricted)
                SimpleDialogOption(onPressed: () => Navigator.pop(dialog, rule),
                    child: Text(rule.document.name)),
            ],
          )),
        );
        if (selectedRule == null || !current()) return;
        final latest = playableRulesFromSnapshot(
            cachedRuleSnapshot(await readRuleSnapshotString()));
        if (!current()) return;
        if (!latest.any((r) => catalogRuleRevision(r) == catalogRuleRevision(selectedRule))) {
          rejectStaleChoice();
          return;
        }
        final ok = await verifyStreamRule(selectedRule);
        if (ok && current()) {
          await _playWork(request, verifiedRule: selectedRule, pending: selectedRule.document.id == pending?.ruleId ? pending : null);
        }
      }
      if (restricted.isNotEmpty) {
        setState(() => failedVerification = (generation: request.generation, open: choose));
        return result;
      }
    }
    if (!mounted || request.generation != workGeneration) return result;
    final q = selected.query;
    final relative = q.seasonEpisodeNumber;
    final recoverable =
        result.outcome == StreamSessionOutcome.failed &&
        result.stats?.shardFailures == 0 &&
        result.stats?.openAttempts == 0 &&
        result.message?.startsWith('片源中未匹配到第') == true;
    if (result.outcome != StreamSessionOutcome.selectionRequired && !recoverable) return result;
    final absolute = q.episodeNumber;
    if (absolute != null &&
        !q.numberingConfirmed &&
        (relative != null || q.inferredPart != null) &&
        manualRuleId != null) {
      final chosen = await showWorkspaceDialog<int>(
        (ctx) => workspaceSimpleDialog(ctx, SimpleDialog(
          title: Text('确认「${model.title}」在此来源的集号'),
          children: [
            for (final n in {absolute, ?relative})
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, n),
                child: Text('第$n集（${n == relative ? "本季" : "连续"}编号）'),
              ),
            if (q.inferredPart != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: TextField(
                  key: const ValueKey('stream-merged-number'),
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '合并目录集号，按回车确认'),
                  onSubmitted: (value) {
                    final n = int.tryParse(value.trim());
                    if (n != null && n > 0 && n <= 9999) Navigator.pop(ctx, n);
                  },
                ),
              ),
          ],
        )),
      );
      if (!mounted || chosen == null || request.generation != workGeneration) return result;
      _numbering[(model.workId, manualRuleId, q.seasonNumber ?? 1, numberingKey(choice?.item))] =
          chosen - absolute;
      return _playWork(request, pending: pending);
    }
    if (recoverable) return result;
    setState(() => notice = '请选择对应的作品和季度');
    await showWorkspaceDialog<void>(
      (_) => WorkSourceProbeSheet(
        workTitle: '确认作品与季度 · ${model.title}',
        scopeChanges: detailScope.changes,
        allowProbe: () => mounted && request.generation == workGeneration && detailScope.isScopeStillValid(),
        rules: playable,
        keywords: _probeKeywordsForWork(subject, model),
        target: q,
        probePool: widget.sourceProbePool ?? const StreamSourceProbePool(),
        onPlayItem: (item) {
          if (!mounted || request.generation != workGeneration) return;
          cancelDirectRead();
          final rule = playable.firstWhere((r) => r.document.id == item.ruleId);
          unawaited(
            _playWork(
              WorkPlayRequest(
                workId: request.workId,
                seasonKey: request.seasonKey,
                chapterKey: request.chapterKey,
                generation: request.generation,
                startPositionMs: request.startPositionMs,
                sourceId: encodeStreamRuleSourceId(item.ruleId, rule.document.version),
                reason: WorkPlayReason.chapterTap,
              ),
              pending: item.bind(rule),
            ),
          );
        },
      ),
    );
    return result;
  }

  List<CompiledStreamRule> playableRulesFromSnapshot(StreamRuleBindingSnapshot snapshot) => <CompiledStreamRule>[
    for (final source in snapshot.enabledSources)
      if (source.compiled.compatible &&
          (source.compiled.playReady || source.compiled.requiresWebview))
        source.compiled,
  ];

  List<String> _probeKeywordsForWork(BangumiSubjectCandidate subject, WorkDetailViewModel model) {
    final primary = streamWorkTitle(model.title) ?? subjectLabel(subject);
    final aliases = _workAliases(subject, model);
    return StreamWorkAliases({primary, ?aliases.originalTitle, ...aliases},
        originalTitle: aliases.originalTitle);
  }

  Future<T?> showWorkspaceDialog<T>(WidgetBuilder builder, {Color? barrierColor}) {
    final tokens = VelaAppearanceScope.of(context);
    return showDialog<T>(
      context: context,
      barrierColor: barrierColor,
      builder: (_) => VelaAppearanceScope(tokens: tokens, child: Builder(builder: builder)),
    );
  }

  Future<void> openWorkSourceProbeSheet() async {
    if (!onlineAllowed) return;
    cancelDirectRead();
    final attempt = playAttempt;
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return;
    var base = await snapshotBinding?.read().timeout(const Duration(seconds: 2), onTimeout: () => null);
    final rawSnapshot = snapshotBinding == null ? await readRuleSnapshotString() : null;
    final snapshot = base?.top ?? cachedRuleSnapshot(rawSnapshot);
    final playable = playableRulesFromSnapshot(snapshot);
    if (!mounted || !onlineAllowed || attempt != playAttempt) return;
    if (enabledOnlineSourceCount != playable.length) {
      setState(() => enabledOnlineSourceCount = playable.length);
    }
    if (model.generation != workGeneration) return;
    final keywords = _probeKeywordsForWork(subject, model);
    final selected = selectedWorkChapterKey;
    final key = selected ?? model.selectedChapterKey;
    final chapters = _buildPlayChapters(subject, model);
    final target =
        (chapters.where((e) => e.episode.episodeKey == key).firstOrNull ?? chapters.firstOrNull)
            ?.query;
    String stamp() => [
      VelaNetworkSettingsStore.instance.ruleNetworkRevision,
      ...keywords,
      target?.year,
      target?.kind,
      target?.seasonNumber,
      for (final rule in playable) catalogRuleRevision(rule),
    ].join('\u0000');
    final initialRoute = VelaNetworkSettingsStore.instance.ruleNetworkRevision;
    final scopeChanges = Listenable.merge([
      store.memoryChanges, BangumiDiscoveryCache.changes, VelaNetworkSettingsStore.instance.bangumiChanges,
    ]);
    final preferred = base?.aggregate.workPreferences['workPreferredRule:${model.workId}'];
    final cached = _probeContext[model.workId];
    final valid =
        cached != null &&
        cached.$1 == stamp() &&
        (widget.clock ?? DateTime.now)().difference(cached.$2) < const Duration(minutes: 5);
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    await showWorkspaceDialog<void>(
      (_) => WorkSourceProbeSheet(
        workTitle: model.title,
        scopeChanges: scopeChanges,
        allowProbe: () => mounted && attempt == playAttempt && onlineAllowed &&
            model.generation == workGeneration && model.networkScope == store.scope,
        rules: playable,
        keywords: keywords,
        probePool: pool,
        target: target,
        initialCachedResults: valid ? workProbeCache[model.workId] : null,
        preferredRuleId: preferred is String ? preferred : null,
        onResultsUpdated: (results) {
          if (!mounted || !onlineAllowed || attempt != playAttempt ||
              model.generation != workGeneration) {
            return;
          }
          _probeContext[model.workId] = (stamp(), (widget.clock ?? DateTime.now)());
          workProbeCache[model.workId] = results;
        },
        onSetPreferredRule: (ruleId, ruleName) async {
          final rule = playable.singleWhere((r) => r.document.id == ruleId);
          bool current() => mounted && onlineAllowed && attempt == playAttempt &&
              model.generation == workGeneration && model.networkScope == store.scope &&
              initialRoute == VelaNetworkSettingsStore.instance.ruleNetworkRevision;
          base = await saveWorkPreference(model.workId, ruleId, rule.document.version, current, base,
              revision: catalogRuleRevision(rule));
          if (current()) setState(() => notice = '已将「$ruleName」设为本作品偏好来源');
        },
        onPlayItem: (selection) {
          if (!mounted || !onlineAllowed || model.generation != workGeneration ||
              (selection.ruleNetworkRevision != null && !selection.currentRoute)) {
            return;
          }
          final reset = initialRoute != VelaNetworkSettingsStore.instance.ruleNetworkRevision &&
              selectedWorkChapterKey == null;
          if (!reset && selected != selectedWorkChapterKey) return;
          unawaited(
            _handleDirectProbePlay(
              subject: subject,
              model: reset ? workModel! : model,
              playable: playable,
              requestedKey: reset ? null : selected,
              selection: selection,
            ),
          );
        },
      ),
      barrierColor: VelaAppearanceScope.of(context).scrimColor,
    );
  }

  int get ruleRoute => VelaNetworkSettingsStore.instance.ruleNetworkRevision;

  Future<StreamSourceSnapshotDocument> saveWorkPreference(
    String workId, String ruleId, String version, bool Function() current,
    StreamSourceSnapshotDocument? base, {String? revision}
  ) async {
    final binding = snapshotBinding;
    if (binding == null || base == null) throw PreferenceIssue.unavailable;
    final saved = await binding.savePreference(workId, ruleId, version, base: base, current: current, revision: revision);
    if (!current()) throw PreferenceIssue.unknown;
    workPreferredRuleIds[workId] = ruleId;
    return saved;
  }

  Future<StreamSessionResult?> _handleDirectProbePlay({
    required BangumiSubjectCandidate subject,
    required WorkDetailViewModel model,
    required List<CompiledStreamRule> playable,
    required String? requestedKey,
    required WorkSourceProbePlaySelection selection,
  }) async {
    if (!mounted ||
        pane != StreamPane.work ||
        workGeneration != model.generation ||
        subject.id != activeSubject?.id) {
      return null;
    }
    cancelDirectRead();
    final attempt = _playAttempt;
    final settings = VelaNetworkSettingsStore.instance;
    final revision = settings.revision;
    final rule = playable.where((r) => r.document.id == selection.ruleId).singleOrNull;
    if (!onlineAllowed || rule == null) return null;
    selection = selection.bind(rule);
    final matches = selection.matches(rule) && await choiceCurrent(selection);
    if (!mounted || attempt != playAttempt || !onlineAllowed || pane != StreamPane.work ||
        settings.revision != revision || workGeneration != model.generation) {
      return null;
    }
    if (!matches) {
      rejectStaleChoice();
      return null;
    }
    var active = workModel ?? model;
    if (selection.openDetail) {
      setState(() {
        notice = '已选择「${selection.ruleName}」的「${selection.item.name}」';
      });
      return null;
    }
    // The sheet can outlive a provisional -> real catalogue replacement.
    // Resolve the row the user saw before considering the new default.
    final current = active.chapterByKey(requestedKey) ??
        model.chapterByKey(requestedKey) ??
        active.chapterByKey(active.selectedChapterKey);
    var key = current?.chapterKey;
    String? routeId;
    if (current == null || !current.catalogComplete || key!.startsWith('local:') ||
        active.chapterByKey(key) == null) {
      final target = current?.kind == WorkChapterKind.main ? current?.episodeNumber : null;
      final explicitTarget = requestedKey != null && requestedKey == key;
      if (current != null && current.kind != WorkChapterKind.main) {
        setState(() => notice = '请先选择可确认的正片章节');
        return null;
      }
      final cancel = _directRead = StreamRequestCancellation();
      bool valid() =>
          mounted &&
          attempt == _playAttempt &&
          onlineAllowed &&
          !cancel.isCancelled &&
          settings.revision == revision &&
          workGeneration == model.generation &&
          pane == StreamPane.work;
      try {
        final rows = await buildFallbackChapters(
          subject,
          selection,
          [rule],
          cancellation: cancel,
          movie: active.isMovie || activeSubjectDetail?.isMovie == true,
          target: target,
        );
        if (!valid()) return null;
        final latest = playableRulesFromSnapshot(
          cachedRuleSnapshot(await readRuleSnapshotString()),
        );
        if (!valid()) return null;
        if (!latest.any(selection.matches)) {
          rejectStaleChoice();
          return null;
        }
        final selected = rows.where((c) => c.episodeNumber == target).singleOrNull;
        final row = selected ?? (explicitTarget && target != null ? null : rows.firstOrNull);
        if (row == null) {
          setState(
            () =>
                notice = target == null ? '该来源没有可确认的正片线路' : '该来源暂未提供第 ${target.toString().padLeft(2, '0')} 集',
          );
          return null;
        }
        final real = workModel?.allChapters
            .where(
              (c) =>
                  c.catalogComplete &&
                  c.kind == WorkChapterKind.main &&
                  (row.episodeNumber == null
                      ? c.episodeNumber == null
                      : provisionalResumeNumber(c.seasonNumber, c.episodeNumber,
                          c.absoluteEpisodeNumber, c.seasonEpisodeNumber) == row.episodeNumber) &&
                  (c.seasonNumber == row.seasonNumber ||
                      (row.seasonNumber == null && c.seasonNumber == 1 &&
                          streamSubjectSeason(subject, activeSubjectDetail) == null)),
            )
            .singleOrNull;
        final latestModel = workModel ?? active;
        if (real == null && latestModel.allChapters.any((c) => c.catalogComplete)) {
          setState(() => notice = '目录已更新，请重新选择章节');
          return null;
        }
        key = real?.chapterKey ?? row.chapterKey;
        routeId = row.sources.single.routes.first.routeId;
        final id = subject.id > 0 ? active.workId : streamRuleWorkId(rule, selection.item, row.seasonNumber);
        final season = WorkSeasonViewData(
          seasonKey: streamWorkSeasonKey(subject.id),
          label: '播放来源',
          chapters: latestModel.allChapters.isEmpty || latestModel.workId != id
              ? rows
              : [
                  for (final existing in latestModel.allChapters)
                    if (existing.chapterKey != row.chapterKey) existing else row,
                  if (latestModel.chapterByKey(row.chapterKey) == null) row,
                ],
        );
        active = copyWorkModel(
          workModel ?? active,
          workId: id,
          selectedChapterKey: key,
          seasons: real != null ? null : [season],
          isLoading: false,
          clearLoadingStage: true,
          failureMessage: real == null ? '正在使用播放来源提供的章节' : null,
        );
        setState(() {
          workModel = active;
          selectedWorkChapterKey = key;
          if (subject.id <= 0) fallbackSelection = selection;
        });
      } finally {
        if (identical(_directRead, cancel)) _directRead = null;
      }
    }
    return _playWork(
      WorkPlayRequest(
        workId: active.workId,
        seasonKey: active.seasonKeyOfChapter(key),
        routeId: routeId,
        chapterKey: key,
        generation: model.generation,
        startPositionMs: 0,
        reason: WorkPlayReason.chapterTap,
        sourceId: encodeStreamRuleSourceId(selection.ruleId, rule.document.version),
      ),
      pending: selection,
    );
  }

  List<StreamPlayChapter> _buildPlayChapters(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model, {
    String? ruleId,
    WorkSourceProbePlaySelection? choice,
  }) {
    final aliases = _workAliases(subject, model);
    final explicitSeason = streamSubjectSeason(subject, activeSubjectDetail) ?? streamNamedSeason(aliases);
    final seen = <String>{};
    final seriesTitle = streamWorkTitle(model.title) ?? subjectLabel(subject);
    final chapters = <StreamPlayChapter>[];
    final mainNumbers = {
      for (final c in model.allChapters)
        if (c.kind == WorkChapterKind.main && c.catalogComplete) ?c.episodeNumber,
    };
    final detail = activeSubjectDetail ?? model.subjectDetail;
    // Re-read after the async detail load, including a richer concurrent refresh.
    final resolved = widget.localBinding?.resolveSubject(subject, detail) ??
        resolveStreamSubject(subject, detail);
    final authoritative = (resolved.episodeCount ?? 0) > 0 ? resolved.episodeCount : null;
    final movie = model.isMovie ||
        model.allChapters.any((c) => provisionalEpisode(model.workId, c.chapterKey)?.movie == true) ||
        detail?.isMovie == true ||
        MediaTitleSanitizer.hasMovieHint(seriesTitle) ||
        MediaTitleSanitizer.hasMovieHint(subject.name);
    final singleFeature = streamSingleFeature(model, authoritative, movie: movie);
    for (final chapter in model.allChapters) {
      if ((chapter.chapterKey.startsWith('local:') && model.sourceMode != WorkSourceMode.localOnly) ||
          !seen.add(chapter.chapterKey)) {
        continue;
      }
      final season = chapter.seasonNumber ?? explicitSeason;
      final feature = singleFeature && chapter.kind == WorkChapterKind.main;
      final kind = _streamEpisodeKind(chapter, movie && feature);
      final episodeNumber = kind == StreamEpisodeKind.movie ? null : chapter.episodeNumber;
      final ordinal = kind == StreamEpisodeKind.episode ? chapter.seasonEpisodeNumber : null;
      final seasonEpisodeNumber = ordinal != episodeNumber ? ordinal : null;
      final numbering = ruleId == null || kind != StreamEpisodeKind.episode
          ? null
          : _numbering[(model.workId, ruleId, season ?? 1, numberingKey(choice?.item))];
      final title = chapter.displayTitle;
      final binding = widget.localBinding;
      final local = chapter.sources
          .where(
            (s) =>
                s.sourceId.startsWith('ls:') &&
                s.routes.any((r) => r.available),
          )
          .firstOrNull;
      final route = local?.routes
          .where((r) => r.available)
          .firstOrNull
          ?.routeId;
      chapters.add(
        StreamPlayChapter(
          episode: LogicalEpisodeKey(model.workId, chapter.chapterKey),
          subjectId: subject.id,
          subjectEpisodeCount: authoritative,
          catalogComplete: chapter.catalogComplete,
          year: chapter.year,
          originalTitle: chapter.originalTitle,
          absoluteEpisodeNumber: chapter.absoluteEpisodeNumber,
          seasonEpisodeNumber: ordinal,
          resumePreferredRuleId: chapter.resumePreferredRuleId,
          resolveLocalEpisode: () async {
            if (binding == null || route == null) return null;
            final target = await binding.resolvePlaybackTarget(
              subjectId: subject.id,
              chapterKey: chapter.chapterKey,
              routeId: route,
            );
            return target?.logicalEpisodeKey;
          },
          query: StreamEpisodeQuery(
            aliases: aliases,
            year: int.tryParse(chapter.year ?? streamSubjectYear(activeSubjectDetail) ?? ''),
            primaryTitle: seriesTitle,
            singleFeature: feature,
            confirmedSpecialSort:
                kind == StreamEpisodeKind.special &&
                chapter.catalogComplete &&
                episodeNumber != null &&
                mainNumbers.isNotEmpty &&
                mainNumbers.every((n) => n < episodeNumber),
            numberingConfirmed: numbering != null,
            seasonNumber: season,
            kind: kind,
            episodeNumber: numbering == null || episodeNumber == null
                ? episodeNumber
                : episodeNumber + numbering,
            seasonEpisodeNumber: numbering == null ? seasonEpisodeNumber : null,
            episodeTitle: title,
            segmentPart: StreamSegmentPart.none,
          ),
          displayTitle: title,
          seriesTitle: seriesTitle,
          seasonNumber: season,
          episodeNumber: episodeNumber,
          isNonMainFeature: chapter.kind != WorkChapterKind.main,
          duration: _parseDuration(chapter.durationLabel),
        ),
      );
    }
    return chapters;
  }

  StreamWorkAliases _workAliases(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final aliases = expandStreamSearchAliases(<String?>[
      subject.nameCn,
      subject.name,
      ...subject.aliases,
      ...?activeSubjectDetail?.aliases,
      ...seriesQueries,
      model.title,
      model.originalTitle,
    ].map(streamWorkTitle)).toList();
    if (aliases.isEmpty) {
      final fallback = subjectLabel(subject).trim();
      if (fallback.isNotEmpty) aliases.add(fallback);
    }
    final original = streamWorkTitle(model.originalTitle) ??
        streamWorkTitle(activeSubjectDetail?.name) ?? streamWorkTitle(subject.name);
    return StreamWorkAliases(
      expandStreamWorkAliases(aliases, seasonNumber: streamSubjectSeason(subject, activeSubjectDetail)),
      originalTitle: original,
    );
  }

  StreamEpisodeKind _streamEpisodeKind(
    WorkChapterViewData chapter,
    bool isMovie,
  ) {
    if (isMovie) return StreamEpisodeKind.movie;
    return switch (chapter.kind) {
      WorkChapterKind.main => StreamEpisodeKind.episode,
      WorkChapterKind.recap => StreamEpisodeKind.recap,
      WorkChapterKind.special => StreamEpisodeKind.special,
    };
  }

  Duration? _parseDuration(String? label) {
    final text = label?.trim();
    if (text == null || text.isEmpty) return null;
    final parts = text.split(':');
    if (parts.length < 2 || parts.length > 3) return null;
    final numbers = <int>[];
    for (final part in parts) {
      final value = int.tryParse(part.trim());
      if (value == null || value < 0) return null;
      numbers.add(value);
    }
    if (numbers.length == 2) {
      return Duration(minutes: numbers[0], seconds: numbers[1]);
    }
    return Duration(
      hours: numbers[0],
      minutes: numbers[1],
      seconds: numbers[2],
    );
  }

  Future<void> _recordVerifiedPlayback(
    String ruleId,
    String ruleVersion,
    Uri outputUri,
  ) async {
    if (mounted) widget.onPlaybackVerified?.call();
    final playedAt = (widget.clock ?? DateTime.now)().toUtc();
    final snapshot = snapshotBinding;
    var saved = false;
    if (snapshot != null) {
      try {
        saved = await snapshot.recordVerifiedPlayback(
          ruleId: ruleId,
          ruleVersion: ruleVersion,
          playedAt: playedAt,
        );
      } catch (_) {
        return;
      }
    } else {
      try {
        final raw = await workspaceStore.readRuleSnapshot();
        final current = cachedRuleSnapshot(raw);
        final updated = recordVerifiedStreamRulePlayback(
          current,
          ruleId: ruleId,
          ruleVersion: ruleVersion,
          outputUri: outputUri,
          playedAt: playedAt,
        );
        if (identical(updated, current)) return;
        saved = await workspaceStore.writeRuleSnapshot(updated.toJsonString());
      } catch (_) {
        return;
      }
    }
    if (saved && mounted) {
      setState(() => rulesViewRevision++);
    }
  }
}
