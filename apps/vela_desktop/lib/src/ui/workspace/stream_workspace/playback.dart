import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_session_binding.dart';
import '../../../media/stream_episode_match.dart';
import '../../../media/stream_rule_adapter.dart';
import '../../../media/stream_source_probe_pool.dart';
import '../../../storage/sqlite_library_repository.dart';
import '../stream_rule_binding.dart';
import '../work_detail_view.dart';
import '../work_source_probe_sheet.dart';

import 'episodes.dart';
import 'session.dart';

abstract class StreamPlaybackState extends StreamSessionState {
  Future<void> handleWorkPlay(WorkPlayRequest request) async {
    final subject = activeSubject;
    final model = workModel;
    if (subject == null || model == null) return;
    if (request.generation != workGeneration ||
        request.workId != model.workId) {
      armedAutoContinue = null;
      return;
    }
    final autoContinue =
        request.reason == WorkPlayReason.autoContinueAfterImport;
    if (autoContinue) {
      final armed = armedAutoContinue;
      armedAutoContinue = null;
      if (armed == null ||
          armed.generation != request.generation ||
          armed.workId != request.workId ||
          armed.chapterKey != request.chapterKey) {
        return;
      }
    } else {
      armedAutoContinue = null;
    }
    final sourceId = request.sourceId;
    if (sourceId != null && sourceId.startsWith('ls:')) {
      final binding = widget.localBinding;
      final callback = widget.onPlayLocalTarget;
      if (binding == null || callback == null) {
        if (mounted) setState(() => notice = '本地来源暂不支持播放');
        return;
      }
      final target = await binding.resolvePlaybackTarget(
        subjectId: subject.id,
        chapterKey: request.chapterKey,
        sourceId: sourceId,
        routeId: request.routeId,
      );
      if (!mounted) return;
      if (target == null) {
        setState(() => notice = '本地来源不可用，请重新扫描或选择在线来源');
        return;
      }
      setState(() => notice = null);
      await callback(target);
      return;
    }
    final snapshot = StreamRuleBindingSnapshot.parseSnapshot(
      await readRuleSnapshotString(),
    );
    final playable = <CompiledStreamRule>[
      for (final source in snapshot.enabledSources)
        if (source.compiled.compatible &&
            (source.compiled.playReady || source.compiled.requiresWebview))
          source.compiled,
    ];
    if (playable.isEmpty) {
      if (mounted) {
        setState(() => notice = '尚未配置可用的在线播放来源，请先在播放来源设置中导入并启用规则');
      }
      return;
    }
    var manualRuleId = decodeStreamRuleSourceId(sourceId)?.ruleId;
    if (sourceId != null) {
      if (manualRuleId == null ||
          !playable.any((rule) => rule.document.id == manualRuleId)) {
        if (mounted) {
          setState(() => notice = '所选播放来源不可用，请重新选择');
        }
        return;
      }
    } else if (autoContinue && playable.isNotEmpty) {
      manualRuleId = playable.last.document.id;
    } else if (!snapshot.autoSelectSource) {
      if (mounted) setState(() => notice = '请选择播放来源');
      return;
    }
    final chapters = _buildPlayChapters(subject, model);
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode.episodeKey == request.chapterKey) {
        selected = chapter;
        break;
      }
    }
    if (selected == null) {
      if (mounted) setState(() => notice = '该章节暂不支持在线播放');
      return;
    }
    final callback = widget.onPlayIntent;
    if (callback == null) {
      if (mounted) setState(() => notice = '在线播放尚未接入播放器');
      return;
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
    final intent = StreamPlayIntent(
      workId: model.workId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: playable,
      autoSelectSource: snapshot.autoSelectSource,
      manualRuleId: manualRuleId,
      manualRoadName: decodeStreamRoadRouteId(request.routeId),
      manualRoadIndex: null,
      explicitNearbyAttempt: request.reason == WorkPlayReason.explicitNearby,
      automatic: false,
      isPlaying: false,
      startPositionMs: explicitStartMs,
      onVerifiedPlayback: _recordVerifiedPlayback,
    );
    if (mounted) setState(() => notice = null);
    await callback(intent);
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
    final primary = model.title.trim().isNotEmpty
        ? model.title.trim()
        : (subject.nameCn.trim().isNotEmpty
              ? subject.nameCn.trim()
              : subject.name.trim());
    final stripped = stripStreamSeasonBaseAlias(primary);
    final fallbackOriginal = subject.name.trim();
    return StreamSourceProbePool.normalizeKeywords(<String?>[
      primary,
      stripped,
      fallbackOriginal,
    ]);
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
    final keywords = _probeKeywordsForWork(subject, model);
    final pool = widget.sourceProbePool ?? const StreamSourceProbePool();
    await showDialog<void>(
      context: context,
      barrierColor: const Color(0x88000000),
      builder: (_) => WorkSourceProbeSheet(
        workTitle: model.title,
        rules: playable,
        keywords: keywords,
        probePool: pool,
        initialCachedResults: workProbeCache[model.workId],
        preferredRuleId: workPreferredRuleIds[model.workId],
        onResultsUpdated: (results) {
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
              snapshot: snapshot,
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

  Future<void> _handleDirectProbePlay({
    required BangumiSubjectCandidate subject,
    required WorkDetailViewModel model,
    required List<CompiledStreamRule> playable,
    required StreamRuleBindingSnapshot snapshot,
    required WorkSourceProbePlaySelection selection,
  }) async {
    final chapterKey =
        selectedWorkChapterKey ??
        model.selectedChapterKey ??
        model.allChapters.firstOrNull?.chapterKey;
    if (chapterKey == null) {
      if (mounted) setState(() => notice = '该作品暂无可播放章节');
      return;
    }
    final chapters = _buildPlayChapters(subject, model);
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode.episodeKey == chapterKey) {
        selected = chapter;
        break;
      }
    }
    selected ??= chapters.firstOrNull;
    if (selected == null) {
      if (mounted) setState(() => notice = '该章节暂不支持在线播放');
      return;
    }
    final callback = widget.onPlayIntent;
    if (callback == null) {
      if (mounted) setState(() => notice = '在线播放尚未接入播放器');
      return;
    }
    final intent = StreamPlayIntent(
      workId: model.workId,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: playable,
      autoSelectSource: false,
      manualRuleId: selection.ruleId,
      manualWorkKeyword: selection.keyword,
      manualWorkIndex: selection.workIndex,
      manualWorkItem: selection.item,
      explicitNearbyAttempt: false,
      automatic: false,
      isPlaying: false,
      onVerifiedPlayback: _recordVerifiedPlayback,
    );
    if (mounted) setState(() => notice = null);
    await callback(intent);
  }

  List<StreamPlayChapter> _buildPlayChapters(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final aliases = _workAliases(subject, model);
    final seasonEpisodeOrdinals = buildSeasonEpisodeOrdinals(
      <({String key, int? episodeNumber, StreamEpisodeKind kind})>[
        for (final chapter in model.allChapters)
          (
            key: chapter.chapterKey,
            episodeNumber: chapter.episodeNumber,
            kind: _streamEpisodeKind(chapter, model.isMovie),
          ),
      ],
    );
    final seriesTitle = model.title.trim().isNotEmpty
        ? model.title.trim()
        : subjectLabel(subject);
    final chapters = <StreamPlayChapter>[];
    for (final chapter in model.allChapters) {
      final season = _inferSeason(subject, model, chapter: chapter);
      final kind = _streamEpisodeKind(chapter, model.isMovie);
      final episodeNumber = kind == StreamEpisodeKind.movie
          ? null
          : chapter.episodeNumber;
      final relativeEpisodeNumber =
          season >= 2 &&
              kind == StreamEpisodeKind.episode &&
              episodeNumber != null
          ? (chapter.seasonEpisodeNumber ??
                seasonEpisodeOrdinals[chapter.chapterKey])
          : null;
      final seasonEpisodeNumber =
          relativeEpisodeNumber != null &&
              relativeEpisodeNumber != episodeNumber
          ? relativeEpisodeNumber
          : null;
      final title = chapter.displayTitle;
      final binding = widget.localBinding;
      final route = chapter.preferredRouteId;
      chapters.add(
        StreamPlayChapter(
          episode: LogicalEpisodeKey(model.workId, chapter.chapterKey),
          subjectId: subject.id,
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
          isNonMainFeature: chapter.kind != WorkChapterKind.main,
          duration: _parseDuration(chapter.durationLabel),
        ),
      );
    }
    return chapters;
  }

  List<String> _workAliases(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model,
  ) {
    final aliases = expandStreamSearchAliases(<String?>[
      subject.nameCn,
      subject.name,
      ...subject.aliases,
      model.title,
      model.originalTitle,
    ]).toList();
    if (aliases.isEmpty) {
      final fallback = subjectLabel(subject).trim();
      if (fallback.isNotEmpty) aliases.add(fallback);
    }
    return List<String>.unmodifiable(aliases);
  }

  StreamEpisodeKind _streamEpisodeKind(
    WorkChapterViewData chapter,
    bool isMovie,
  ) {
    if (isMovie) return StreamEpisodeKind.movie;
    final title = chapter.displayTitle;
    if (RegExp(r'总集|回顾|recap', caseSensitive: false).hasMatch(title)) {
      return StreamEpisodeKind.recap;
    }
    if (RegExp(r'\b(?:ova|oad)\b', caseSensitive: false).hasMatch(title) ||
        RegExp(r'特典|番外').hasMatch(title)) {
      return StreamEpisodeKind.ova;
    }
    if (RegExp(r'剧场版|电影|全片').hasMatch(title)) {
      return StreamEpisodeKind.movie;
    }
    return switch (chapter.kind) {
      WorkChapterKind.main => StreamEpisodeKind.episode,
      WorkChapterKind.recap => StreamEpisodeKind.recap,
      WorkChapterKind.special => StreamEpisodeKind.special,
    };
  }

  int _inferSeason(
    BangumiSubjectCandidate subject,
    WorkDetailViewModel model, {
    WorkChapterViewData? chapter,
  }) => inferStreamSeason(subject, model, chapter: chapter);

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
