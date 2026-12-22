import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_session_binding.dart';
import '../../../app/stream_directory_discovery.dart';
import '../../../app/stream_play/probe_coordinator.dart' show catalogRuleRevision;
import '../../../media/remote/auth/stream_transport.dart';
import '../../vela_shell_page.dart';
import '../../../media/stream_episode_match.dart';
import '../../../media/bangumi_series_graph.dart';
import '../../../media/stream_rule_adapter.dart';
import '../../../media/stream_source_probe_pool.dart';
import '../../../media/stream_search_query_planner.dart';
import '../../../storage/sqlite_library_repository.dart';
import '../stream_discovery_binding.dart';
import '../stream_rule_binding.dart';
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
    _confirmed.remove('stream:${Uri.encodeComponent(subject.name)}');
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

  final _confirmed = <String, WorkSourceProbePlaySelection>{};
  final _numbering = <(String, String, int, String?), int>{};

  @visibleForTesting
  static String? numberingKey(StreamRuleSearchItem? item) =>
      item?.url?.toString() ?? item?.id ?? item?.source ?? item?.name;

  final _probeContext = <String, (String, DateTime)>{};
  final _lastRoad = <(String, String), int>{};

  Future<List<StreamRuleChapterRoad>> _roads(
    CompiledStreamRule rule,
    LogicalEpisodeKey key,
    StreamEpisodeQuery query,
    WorkSourceProbePlaySelection? choice,
  ) async {
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    var roads = <StreamRuleChapterRoad>[];
    final input = StreamEpisodeProbeInput(
      rules: [rule],
      work: query,
      episode: key,
      manualRuleId: rule.document.id,
      manualWorkKeyword: choice?.keyword,
      manualWorkIndex: choice?.workIndex,
      manualWorkItem: choice?.item,
      httpClient: pool.httpClient,
      transport: pool.transport,
      addressPolicy: pool.addressPolicy.useSystemProxy && pool.resolveProxyForTesting == null
          ? pool.addressPolicy.forRule(StreamRuleRoute(rule)) : pool.addressPolicy,
      resolveProxyForTesting: pool.resolveProxyForTesting,
      httpRequestTimeout: pool.requestTimeout,
      onRoads: (_, list) => roads = list,
    );
    final source = StreamProbeSource(input, rule);
    final cancel = StreamRequestCancellation();
    final timer = Timer(pool.requestTimeout * 2, cancel.cancel);
    try {
      final result = await StreamEpisodeProbe(
        input,
        null,
      ).runProbe(source, cancel);
      return result.match?.chapterRoads ?? roads;
    } catch (_) {
      return [];
    } finally {
      timer.cancel();
      source.session.closeOwnedOnce();
    }
  }

  Future<List<WorkChapterViewData>> buildFallbackChapters(
    BangumiSubjectCandidate subject,
    WorkSourceProbePlaySelection choice,
    List<CompiledStreamRule> rules,
    List<WorkPlaySourceViewData> sources,
  ) async {
    final rule = rules.where((r) => r.document.id == choice.ruleId).firstOrNull;
    if (rule == null) return [];
    final id = 'stream:${Uri.encodeComponent(subject.name)}';
    final query = StreamEpisodeQuery(
      aliases: [subject.name],
      episodeNumber: 1,
      seasonNumber: extractExplicitStreamSeasonNumbers(subject.name)
          .firstOrNull,
    );
    final roads = await _roads(
      rule,
      LogicalEpisodeKey(id, 'ep1'),
      query,
      choice,
    );
    final episodes = roads.expand((road) => road.episodes);
    final chapters = <WorkChapterViewData>[];
    final seen = <int>{};
    for (final entry in episodes) {
      final number =
          MediaTitleSanitizer.parseFilename(entry.name).episodeNumber ??
          int.tryParse(entry.name.trim());
      if (number == null || number <= 0 || !seen.add(number)) continue;
      chapters.add(
        WorkChapterViewData(
          chapterKey: 'ep$number',
          title: entry.name,
          episodeNumber: number,
          sources: sources,
        ),
      );
    }
    if (chapters.isEmpty && roads.any((road) => road.episodes.length == 1)) {
      final only = roads
          .firstWhere((road) => road.episodes.length == 1)
          .episodes
          .single;
      chapters.add(
        WorkChapterViewData(
          chapterKey: 'ep1',
          title: only.name,
          episodeNumber: 1,
          sources: sources,
        ),
      );
    }
    return chapters
      ..sort((a, b) => a.episodeNumber!.compareTo(b.episodeNumber!));
  }

  Future<List<WorkPlayRouteViewData>> loadRoads(
    String sourceId,
    String chapterKey,
  ) async {
    final model = workModel;
    final subject = activeSubject;
    final source = decodeStreamRuleSourceId(sourceId);
    if (model == null || subject == null || source == null) return [];
    final rules = playableRulesFromSnapshot(
      StreamRuleBindingSnapshot.parseSnapshot(await readRuleSnapshotString()),
    );
    final rule = rules
        .where(
          (r) =>
              r.document.id == source.ruleId &&
              r.document.version == source.version,
        )
        .firstOrNull;
    if (rule == null || !mounted || model.generation != workGeneration) {
      return [];
    }
    final chapter = _buildPlayChapters(
      subject,
      model,
    ).where((e) => e.episode.episodeKey == chapterKey).firstOrNull;
    if (chapter == null) return [];
    final choice =
        _confirmed[model.workId] ??
        (subject.id <= 0 ? fallbackSelection : null);
    final session = context
        .findAncestorWidgetOfExactType<VelaShellPage>()
        ?.controller
        .streamPlaybackSession
        .streamSessionBinding;
    final previous = session?.lastIntent;
    final cached =
        previous != null &&
            previous.workId == model.workId &&
            previous.rules.any(
              (r) =>
                  r.document.id == source.ruleId &&
                  r.document.version == source.version,
            ) &&
            (choice == null || identical(previous.manualWorkItem, choice.item))
        ? session?.roads[source.ruleId]
        : null;
    final list =
        cached ??
        await _roads(
          rule,
          chapter.episode,
          chapter.query,
          choice?.ruleId == source.ruleId ? choice : null,
        );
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

  Future<void> handleWorkPlay(WorkPlayRequest request) async {
    await _playWork(request);
  }

  Future<StreamSessionResult?> _playWork(WorkPlayRequest request, {String? verifiedRuleId}) async {
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return null;
    if (request.generation != workGeneration || request.workId != model.workId) {
      armedAutoContinue = null;
      return null;
    }
    final attempt = ++_playAttempt;
    if (failedVerification != null) setState(() => failedVerification = null);
    bool current() => mounted && attempt == _playAttempt && request.generation == workGeneration;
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
      if (!mounted) return null;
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
          : StreamRuleBindingSnapshot.parseSnapshot(await readRuleSnapshotString());
      if (!mounted || request.generation != workGeneration) return null;
      await shell.controller.openStreamPlay(
        StreamPlayIntent(
          workId: model.workId,
          selectedEpisode: selected.episode,
          chapters: chapters,
          rules: playableRulesFromSnapshot(snapshot),
          autoSelectSource: snapshot.autoSelectSource,
          sourceMode: StreamSourceMode.values.byName(model.sourceMode.name),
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
    final snapshot = StreamRuleBindingSnapshot.parseSnapshot(
      await readRuleSnapshotString(),
    );
    final playable = stableRules(snapshot);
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
      manualRuleId = (_confirmed[model.workId] ?? fallbackSelection!).ruleId;
      if (!playable.any((r) => r.document.id == manualRuleId)) {
        if (mounted) setState(() => notice = '该来源已停用，请重新选择');
        return null;
      }
    } else if (!snapshot.autoSelectSource) {
      if (mounted) setState(() => notice = '请选择播放来源');
      return null;
    }
    if (!mounted || workGeneration != request.generation) return null;
    final remembered = _confirmed[model.workId] ?? (subject.id <= 0 ? fallbackSelection : null);
    final choice =
        remembered != null &&
            manualRuleId == remembered.ruleId &&
            playable.any((r) => r.document.id == remembered.ruleId)
        ? remembered
        : null;
    final chapters = _buildPlayChapters(subject, model, ruleId: manualRuleId, choice: choice);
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
      WorkPlayReason.continueWatching => request.startPositionMs,
      WorkPlayReason.explicitNearby =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.chapterTap =>
        request.startPositionMs > 0 ? request.startPositionMs : null,
      WorkPlayReason.autoContinueAfterImport => null,
    };
    final index = request.routeId?.startsWith('stream-index:') == true
        ? int.tryParse(request.routeId!.split(':').last)
        : null;
    final intent = StreamPlayIntent(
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
        if (index != null && id == manualRuleId) {
          _lastRoad[(model.workId, id)] = index;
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
              StreamRuleRoute.restricted[rule.document.id]) ||
              (manualRuleId != null && (result.message?.contains('验证') ?? false)))).toList();
      Future<void> choose() async {
        if (!current() || failedVerification == null) return;
        setState(() => failedVerification = null);
        final selectedRule = await showDialog<CompiledStreamRule>(
          context: context,
          builder: (dialog) => SimpleDialog(
            title: const Text('打开验证窗口'),
            children: [
              for (final rule in restricted)
                SimpleDialogOption(onPressed: () => Navigator.pop(dialog, rule),
                    child: Text(rule.document.name)),
            ],
          ),
        );
        if (selectedRule == null || !current()) return;
        final latest = playableRulesFromSnapshot(
            StreamRuleBindingSnapshot.parseSnapshot(await readRuleSnapshotString()));
        if (!current() || !latest.any((r) => catalogRuleRevision(r) == catalogRuleRevision(selectedRule))) return;
        final ok = await StreamSessionBinding.verifyRule(selectedRule);
        if (ok && current()) {
          await _playWork(request, verifiedRuleId: selectedRule.document.id);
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
      final chosen = await showDialog<int>(
        context: context,
        builder: (ctx) => SimpleDialog(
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
        ),
      );
      if (!mounted || chosen == null || request.generation != workGeneration) return result;
      _numbering[(model.workId, manualRuleId, q.seasonNumber ?? 1, numberingKey(choice?.item))] =
          chosen - absolute;
      return _playWork(request);
    }
    if (recoverable) return result;
    setState(() => notice = '请选择对应的作品和季度');
    await showDialog<void>(
      context: context,
      builder: (_) => WorkSourceProbeSheet(
        workTitle: '确认作品与季度 · ${model.title}',
        rules: playable,
        keywords: _probeKeywordsForWork(subject, model),
        target: q,
        probePool: widget.sourceProbePool ?? const StreamSourceProbePool(),
        onPlayItem: (item) {
          if (!mounted || request.generation != workGeneration) return;
          _confirmed[model.workId] = item;
          final rule = playable.firstWhere((r) => r.document.id == item.ruleId);
          unawaited(
            handleWorkPlay(
              WorkPlayRequest(
                workId: request.workId,
                seasonKey: request.seasonKey,
                chapterKey: request.chapterKey,
                generation: request.generation,
                startPositionMs: request.startPositionMs,
                sourceId: encodeStreamRuleSourceId(
                  item.ruleId,
                  rule.document.version,
                ),
                reason: WorkPlayReason.chapterTap,
              ),
            ),
          );
        },
      ),
    );
    return result;
  }

  List<CompiledStreamRule> playableRulesFromSnapshot(
    StreamRuleBindingSnapshot snapshot,
  ) => <CompiledStreamRule>[
    for (final source in snapshot.enabledSources)
      if (source.compiled.compatible &&
          (source.compiled.playReady || source.compiled.requiresWebview))
        source.compiled,
  ];

  List<String> _probeKeywordsForWork(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final primary = streamWorkTitle(model.title) ?? subjectLabel(subject);
    final aliases = _workAliases(subject, model);
    return StreamWorkAliases({primary, ?aliases.originalTitle, ...aliases},
        originalTitle: aliases.originalTitle);
  }

  Future<void> openWorkSourceProbeSheet() async {
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return;
    final rawSnapshot = await readRuleSnapshotString();
    final snapshot = StreamRuleBindingSnapshot.parseSnapshot(rawSnapshot);
    final playable = playableRulesFromSnapshot(snapshot);
    if (!mounted) return;
    if (enabledOnlineSourceCount != playable.length) {
      setState(() => enabledOnlineSourceCount = playable.length);
    }
    if (model.generation != workGeneration) return;
    final keywords = _probeKeywordsForWork(subject, model);
    final key = selectedWorkChapterKey ?? model.selectedChapterKey;
    final chapters = _buildPlayChapters(subject, model);
    final target =
        (chapters.where((e) => e.episode.episodeKey == key).firstOrNull ?? chapters.firstOrNull)
            ?.query;
    final stamp = [
      ...keywords,
      target?.year,
      target?.kind,
      target?.seasonNumber,
      for (final rule in playable) (rule.document.id, rule.document.version, rule.baseUri),
    ].join('\u0000');
    final cached = _probeContext[model.workId];
    final valid =
        cached != null &&
        cached.$1 == stamp &&
        (widget.clock ?? DateTime.now)().difference(cached.$2) < const Duration(minutes: 5);
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    await showDialog<void>(
      context: context,
      barrierColor: const Color(0x88000000),
      builder: (_) => WorkSourceProbeSheet(
        workTitle: model.title,
        rules: playable,
        keywords: keywords,
        probePool: pool,
        target: target,
        initialCachedResults: valid ? workProbeCache[model.workId] : null,
        preferredRuleId: workPreferredRuleIds[model.workId],
        onResultsUpdated: (results) {
          if (!mounted || model.generation != workGeneration) return;
          _probeContext[model.workId] = (stamp, (widget.clock ?? DateTime.now)());
          workProbeCache[model.workId] = results;
        },
        onSetPreferredRule: (ruleId, ruleName) async {
          await _setWorkPreferredRule(model.workId, ruleId, ruleName);
        },
        onPlayItem: (selection) {
          unawaited(
            _handleDirectProbePlay(
              subject: subject,
              model: model,
              playable: playable,
              selection: selection,
            ),
          );
        },
      ),
    );
  }

  Future<void> _setWorkPreferredRule(
    String workId,
    String ruleId,
    String ruleName,
  ) async {
    workPreferredRuleIds[workId] = ruleId;
    final binding = snapshotBinding;
    if (binding != null) {
      for (var attempt = 0; attempt < 3; attempt++) {
        final preview = await binding.preview((current) {
          final prefs = Map<String, Object?>.from(current.workPreferences);
          prefs['workPreferredRule:$workId'] = ruleId;
          return current.copyWith(workPreferences: prefs);
        });
        if (preview == null) break;
        try {
          final saved = await binding.confirm(preview);
          if (saved.outcome == StreamRuleSnapshotSaveOutcome.added) break;
          if (saved.outcome != StreamRuleSnapshotSaveOutcome.conflict) break;
        } catch (_) {
          break;
        }
      }
    }
    if (mounted) {
      setState(() => notice = '已将「$ruleName」设为本作品偏好来源');
    }
  }

  Future<StreamSessionResult?> _handleDirectProbePlay({
    required BangumiSubjectCandidate subject,
    required WorkDetailViewModel model,
    required List<CompiledStreamRule> playable,
    required WorkSourceProbePlaySelection selection,
  }) async {
    if (!mounted || workGeneration != model.generation || subject.id != activeSubject?.id) {
      return null;
    }
    final key =
        selectedWorkChapterKey ??
        model.selectedChapterKey ??
        model.allChapters.firstOrNull?.chapterKey;
    if (key == null) {
      setState(() => notice = '该作品暂无可播放章节');
      return null;
    }
    final rule = playable.firstWhere((r) => r.document.id == selection.ruleId);
    _confirmed[model.workId] = selection;
    return _playWork(
      WorkPlayRequest(
        workId: model.workId,
        seasonKey: model.seasonKeyOfChapter(key),
        chapterKey: key,
        generation: model.generation,
        startPositionMs: 0,
        reason: WorkPlayReason.chapterTap,
        sourceId: encodeStreamRuleSourceId(selection.ruleId, rule.document.version),
      ),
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
    final main = model.allChapters.where(
      (c) => c.kind == WorkChapterKind.main &&
          (!c.chapterKey.startsWith('local:') || model.sourceMode == WorkSourceMode.localOnly),
    );
    final detail = activeSubjectDetail ?? model.subjectDetail;
    final counts = [subject.episodeCount, detail?.eps].nonNulls.where((n) => n > 0);
    final authoritative = counts.isEmpty ? null : counts.reduce((a, b) => a > b ? a : b);
    final movie = model.isMovie ||
        detail?.isMovie == true ||
        MediaTitleSanitizer.hasMovieHint(seriesTitle) ||
        MediaTitleSanitizer.hasMovieHint(subject.name);
    final singleFeature = main.length == 1 &&
        (authoritative ?? 1) == 1 &&
        (movie || (main.single.episodeNumber == 1 && authoritative == 1));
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
        final current = StreamRuleBindingSnapshot.parseSnapshot(raw);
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
