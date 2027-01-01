// ignore_for_file: prefer_initializing_formals
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../app/stream_play/management_index.dart' show decodeStreamRuleSourceId;
import '../../media/bangumi/index.dart';
import 'stream_discovery_binding.dart';
import 'work_detail_view.dart';

enum StreamResumeState { none, ready, requiresSelection }

class StreamResumeOption {
  const StreamResumeOption({
    required this.optionId,
    required this.label,
    required this.partKey,
    required this.available,
    required this.preferred,
    required this.positionMs,
    required this.durationMs,
    required this.completed,
    required this.updatedAt,
    required this.trustedTimeline,
    this.sourceId,
  });

  final String optionId;
  final String label;
  final String partKey;
  final bool available;
  final bool preferred;
  final int positionMs;
  final int durationMs;
  final bool completed;
  final DateTime updatedAt;
  final bool trustedTimeline;
  final String? sourceId;
}

class StreamResumeAttempt {
  const StreamResumeAttempt({
    required this.workId,
    required this.chapterKey,
    required this.startPositionMs,
    required this.explicitNearbyAttempt,
    required this.knownCut,
    this.sourceId,
    this.resumePreferredRuleId,
    this.optionId,
  });

  final String workId;
  final String? chapterKey;
  final int startPositionMs;
  final bool explicitNearbyAttempt;
  final bool knownCut;
  final String? sourceId;
  final String? resumePreferredRuleId;
  final String? optionId;

  bool get fromBeginning => startPositionMs == 0 && !explicitNearbyAttempt;
}

class StreamResumeEntry {
  const StreamResumeEntry({
    required this.workId,
    required this.subjectId,
    required this.chapterKey,
    required this.positionMs,
    required this.durationMs,
    required this.completed,
    required this.knownCut,
    required this.nearbyPositionMs,
    required this.state,
    required this.originalUnavailable,
    required this.options,
    required this.updatedAt,
    required this.preferredSourceId,
  });

  final String workId;
  final int? subjectId;
  final String? chapterKey;
  final int positionMs;
  final int durationMs;
  final bool completed;
  final bool knownCut;
  final int? nearbyPositionMs;
  final StreamResumeState state;
  final bool originalUnavailable;
  final List<StreamResumeOption> options;
  final DateTime? updatedAt;
  final String? preferredSourceId;

  WorkResumeViewData toWorkResumeViewData() {
    final chapter = chapterKey;
    if (state == StreamResumeState.none ||
        chapter == null ||
        positionMs <= 0) {
      return const WorkResumeViewData();
    }
    if (state == StreamResumeState.ready && knownCut) {
      return WorkResumeViewData(
        chapterKey: chapter,
        positionMs: positionMs,
        durationMs: durationMs > 0 ? durationMs : null,
        knownCut: true,
      );
    }
    return WorkResumeViewData(
      chapterKey: chapter,
      positionMs: positionMs,
      durationMs: durationMs > 0 ? durationMs : null,
      knownCut: false,
      nearbyPositionMs: nearbyPositionMs ?? positionMs,
    );
  }

  StreamResumeAttempt? continueAttempt() {
    if (state != StreamResumeState.ready ||
        !knownCut ||
        chapterKey == null ||
        positionMs <= 0) {
      return null;
    }
    final rule = decodeStreamRuleSourceId(preferredSourceId);
    return StreamResumeAttempt(
      workId: workId,
      chapterKey: chapterKey,
      startPositionMs: positionMs,
      explicitNearbyAttempt: false,
      knownCut: true,
      sourceId: rule == null ? preferredSourceId : null,
      resumePreferredRuleId: rule?.ruleId,
    );
  }

  StreamResumeAttempt? chooseOption(String optionId) {
    for (final option in options) {
      if (option.optionId != optionId) continue;
      if (!option.available || option.positionMs <= 0 || option.completed) {
        return null;
      }
      return StreamResumeAttempt(
        workId: workId,
        chapterKey: chapterKey,
        startPositionMs: option.positionMs,
        explicitNearbyAttempt: false,
        knownCut: true,
        sourceId: option.sourceId,
        optionId: option.optionId,
      );
    }
    return null;
  }

  StreamResumeAttempt startFromBeginning() => StreamResumeAttempt(
        workId: workId,
        chapterKey: chapterKey,
        startPositionMs: 0,
        explicitNearbyAttempt: false,
        knownCut: false,
      );

  StreamResumeAttempt explicitNearbyAttempt() {
    final nearby = nearbyPositionMs ?? positionMs;
    final hasNearby = nearby > 0;
    return StreamResumeAttempt(
      workId: workId,
      chapterKey: chapterKey,
      startPositionMs: hasNearby ? nearby : 0,
      explicitNearbyAttempt: hasNearby,
      knownCut: false,
    );
  }
}

class StreamWorkResumeProjection {
  const StreamWorkResumeProjection({
    required this.workId,
    required this.subjectId,
    required this.chapters,
    required this.resume,
    required this.state,
    required this.originalUnavailable,
    required this.options,
    required this.updatedAt,
    required this.preferredSourceId,
  });

  final String workId;
  final int? subjectId;
  final List<WorkChapterViewData> chapters;
  final WorkResumeViewData resume;
  final StreamResumeState state;
  final bool originalUnavailable;
  final List<StreamResumeOption> options;
  final DateTime? updatedAt;
  final String? preferredSourceId;

  WorkResumeViewData get workResume => resume;

  StreamResumeEntry toEntry() {
    var completed = false;
    final chapter = resume.chapterKey;
    if (chapter != null) {
      for (final item in chapters) {
        if (item.chapterKey == chapter) {
          completed = item.completed;
          break;
        }
      }
    }
    return StreamResumeEntry(
      workId: workId,
      subjectId: subjectId,
      chapterKey: resume.chapterKey,
      positionMs: resume.positionMs,
      durationMs: resume.durationMs ?? 0,
      completed: completed,
      knownCut: resume.knownCut,
      nearbyPositionMs: resume.nearbyPositionMs,
      state: state,
      originalUnavailable: originalUnavailable,
      options: options,
      updatedAt: updatedAt,
      preferredSourceId: preferredSourceId,
    );
  }

  StreamResumeAttempt? continueAttempt() => toEntry().continueAttempt();

  StreamResumeAttempt? chooseOption(String optionId) =>
      toEntry().chooseOption(optionId);

  StreamResumeAttempt startFromBeginning() =>
      toEntry().startFromBeginning();

  StreamResumeAttempt explicitNearbyAttempt() =>
      toEntry().explicitNearbyAttempt();
}

class StreamResumeWorkContext {
  const StreamResumeWorkContext({
    required this.workId,
    this.subjectId,
    this.chapters = const <WorkChapterViewData>[],
  });

  final String workId;
  final int? subjectId;
  final List<WorkChapterViewData> chapters;
}

/// Stateless projection binding over existing v4 stream progress partitions,
/// `StreamLocalBinding` projections and cached Bangumi catalog episodes. It
/// never writes progress, creates a store, scans disk, guesses titles/aliases
/// or exposes media URLs/locators.
final class StreamResumeBinding {
  StreamResumeBinding({
    required Future<LibraryCatalogRepository?> Function() repositoryResolver,
    StreamLocalBinding? localBinding,
    BangumiDiscoveryStore? metadataStore,
  })  : _repositoryResolver = repositoryResolver,
        _localBinding = localBinding,
        _metadataStore = metadataStore;

  StreamResumeBinding.repository(
    LibraryCatalogRepository repository, {
    StreamLocalBinding? localBinding,
    BangumiDiscoveryStore? metadataStore,
  })  : _repositoryResolver = (() async => repository),
        _localBinding = localBinding,
        _metadataStore = metadataStore;

  final Future<LibraryCatalogRepository?> Function() _repositoryResolver;
  final StreamLocalBinding? _localBinding;
  final BangumiDiscoveryStore? _metadataStore;

  StreamWorkResumeLoader get workResumeLoader {
    return (
      BangumiSubjectCandidate subject,
      String workId,
      List<WorkChapterViewData> chapters,
    ) async {
      final projection = await resolveWorkDetail(
        subjectId: subject.id,
        workId: workId,
        chapters: chapters,
      );
      return StreamWorkResumeOverlay(
        resume: projection.resume,
        chapters: projection.chapters,
      );
    };
  }

  Future<StreamWorkResumeProjection> resolveWorkDetail({
    int? subjectId,
    required String workId,
    required List<WorkChapterViewData> chapters,
  }) async {
    final trimmedWorkId = workId.trim();
    if (trimmedWorkId.isEmpty ||
        !_workIdMatchesSubject(trimmedWorkId, subjectId)) {
      return _emptyProjection(
        workId: trimmedWorkId,
        subjectId: subjectId,
        chapters: chapters,
      );
    }
    final repo = await _repository();
    final localTargets = <String, Map<String, StreamLocalLink>>{};
    final onlineOnly = Set<List<WorkPlaySourceViewData>>.identity();
    for (final chapter in chapters) {
      if (onlineOnly.contains(chapter.sources)) continue;
      var hasLocal = false;
      for (final source in chapter.sources) {
        if (!source.sourceId.startsWith('ls:')) continue;
        hasLocal = true;
        final link = streamLocalLink(chapter, source);
        if (link != null) {
          (localTargets[chapter.chapterKey] ??= {})[source.sourceId] = link;
        }
      }
      if (!hasLocal) onlineOnly.add(chapter.sources);
    }
    final progressByEpisode = <(String, String), List<StreamProgress>>{};
    if (repo != null && chapters.isNotEmpty) {
      try {
        final rows = await repo.listStreamProgressForWorks({
          trimmedWorkId,
          for (final links in localTargets.values)
            for (final target in links.values) target.episode.resolvedSeriesId,
        });
        for (final row in rows) {
          (progressByEpisode[(row.workId, row.chapterKey)] ??= []).add(row);
        }
      } catch (_) {
        // Retain legacy progress when the database is unavailable.
      }
    }
    // Project only unique main numbers. The resolved asset still has to pass
    // StreamPartitionBinding's exact source and revision checks before seeking.
    final id = streamWorkSubjectId(trimmedWorkId);
    if (id != null && progressByEpisode.isNotEmpty) {
      final counts = <(int?, int?), int>{};
      for (final c in chapters.where((c) => c.kind == WorkChapterKind.main)) {
        final key = (c.seasonNumber, c.seasonEpisodeNumber ?? c.episodeNumber);
        counts[key] = (counts[key] ?? 0) + 1;
      }
      for (final c in chapters) {
        final n = provisionalResumeNumber(
          c.seasonNumber, c.episodeNumber, c.absoluteEpisodeNumber, c.seasonEpisodeNumber);
        final key = (trimmedWorkId, c.chapterKey);
        if (!c.catalogComplete ||
            c.kind != WorkChapterKind.main ||
            !c.chapterKey.startsWith('$trimmedWorkId:ep:') ||
            n == null ||
            n <= 0 ||
            counts[(c.seasonNumber, n)] != 1 ||
            progressByEpisode.containsKey(key)) {
          continue;
        }
        final provisional = provisionalEpisodeKey(trimmedWorkId, c.seasonNumber, n);
        final prior = progressByEpisode[(trimmedWorkId, provisional)]
            ?.where(
              (r) =>
                  r.continuable &&
                  r.partKey == 'part:null' &&
                  r.sourceEndpointId?.startsWith('stream-rule:') == true &&
                  c.sources.any((s) {
                    final source = decodeStreamRuleSourceId(s.sourceId);
                    return source != null && r.sourceEndpointId == 'stream-rule:${source.ruleId}';
                  }),
            )
            .singleOrNull;
        if (prior != null) progressByEpisode[key] = [prior];
      }
    }
    final infos = <_ChapterProjectionInfo>[];
    for (var index = 0; index < chapters.length; index++) {
      final info = _projectChapter(
        progressByEpisode: progressByEpisode,
        localTargets: localTargets[chapters[index].chapterKey] ?? const {},
        workId: trimmedWorkId,
        chapter: chapters[index],
        chapterIndex: index,
      );
      infos.add(info);
    }

    _ChapterProjectionInfo? chosen;
    for (final info in infos) {
      if (info.state == StreamResumeState.none || info.preferred == null) {
        continue;
      }
      if (chosen == null ||
          _compareCandidates(info.preferred!, chosen.preferred!) < 0) {
        chosen = info;
      }
    }

    final resolvedSubjectId = subjectId ?? _subjectIdFromWorkId(trimmedWorkId);
    if (chosen == null) {
      final projected = <WorkChapterViewData>[
        for (final info in infos)
          _withCurrent(info.projectedChapter, isCurrent: false),
      ];
      return StreamWorkResumeProjection(
        workId: trimmedWorkId,
        subjectId: resolvedSubjectId,
        chapters: List<WorkChapterViewData>.unmodifiable(projected),
        resume: const WorkResumeViewData(),
        state: StreamResumeState.none,
        originalUnavailable: false,
        options: const <StreamResumeOption>[],
        updatedAt: null,
        preferredSourceId: null,
      );
    }

    final preferred = chosen.preferred!;
    // A provisional projection is a display hint only. Never pass its
    // milliseconds as an explicit seek before the handoff checks the partition.
    final chosenKey = chosen.projectedChapter.chapterKey;
    final alias = progressByEpisode[(trimmedWorkId, chosenKey)]
        ?.any((row) => row.chapterKey != chosenKey) == true;
    final ready = chosen.state == StreamResumeState.ready;
    final resume = ready
        ? WorkResumeViewData(
            chapterKey: chosen.projectedChapter.chapterKey,
            positionMs: preferred.positionMs,
            durationMs: preferred.durationMs > 0 ? preferred.durationMs : null,
            knownCut: !alias,
          )
        : WorkResumeViewData(
            chapterKey: chosen.projectedChapter.chapterKey,
            positionMs: preferred.positionMs,
            durationMs: preferred.durationMs > 0 ? preferred.durationMs : null,
            knownCut: false,
            nearbyPositionMs: preferred.positionMs,
          );
    final options = <StreamResumeOption>[
      for (final candidate in chosen.options)
        _optionFor(candidate, preferred: identical(candidate, preferred)),
    ];
    final projected = <WorkChapterViewData>[
      for (var index = 0; index < infos.length; index++)
        _withCurrent(
          infos[index].projectedChapter,
          isCurrent: index == chosen.chapterIndex,
        ),
    ];
    return StreamWorkResumeProjection(
      workId: trimmedWorkId,
      subjectId: resolvedSubjectId,
      chapters: List<WorkChapterViewData>.unmodifiable(projected),
      resume: resume,
      state: chosen.state,
      originalUnavailable: chosen.originalUnavailable,
      options: List<StreamResumeOption>.unmodifiable(options),
      updatedAt: preferred.updatedAt,
      preferredSourceId: ready ? preferred.sourceId : null,
    );
  }

  Future<StreamResumeEntry?> recentForWork({
    required String workId,
    int? subjectId,
    List<WorkChapterViewData> chapters = const <WorkChapterViewData>[],
  }) async {
    final trimmed = workId.trim();
    if (trimmed.isEmpty) return null;
    if (chapters.isNotEmpty) {
      final projection = await resolveWorkDetail(
        subjectId: subjectId,
        workId: trimmed,
        chapters: chapters,
      );
      return _entryFromProjection(projection);
    }
    final repo = await _repository();
    if (repo == null) return null;
    final resolvedSubjectId = subjectId ?? _subjectIdFromWorkId(trimmed);
    try {
      final progresses = await repo.listStreamProgressForWorks({trimmed});
      return await _directEntryFromProgresses(
        repo: repo,
        workId: trimmed,
        progresses: progresses,
        subjectId: resolvedSubjectId,
      );
    } catch (_) {
      return null;
    }
  }

  Future<List<StreamResumeEntry>> recentContinueWatching({
    Iterable<StreamResumeWorkContext> works =
        const <StreamResumeWorkContext>[],
    int limit = 20,
  }) async {
    if (limit <= 0) return const <StreamResumeEntry>[];
    final contextByWork = <String, StreamResumeWorkContext>{};
    for (final context in works) {
      final id = context.workId.trim();
      if (id.isNotEmpty) contextByWork.putIfAbsent(id, () => context);
    }
    final entries = <StreamResumeEntry>[];
    final seenWorks = <String>{};
    void addEntry(StreamResumeEntry? entry) {
      if (entry == null ||
          entry.state == StreamResumeState.none ||
          entry.completed ||
          entry.positionMs <= 0) {
        return;
      }
      if (!seenWorks.add(entry.workId)) return;
      entries.add(entry);
    }

    for (final context in contextByWork.values) {
      final workId = context.workId.trim();
      StreamResumeEntry? entry;
      if (context.chapters.isNotEmpty) {
        final projection = await resolveWorkDetail(
          subjectId: context.subjectId,
          workId: workId,
          chapters: context.chapters,
        );
        entry = _entryFromProjection(projection);
      } else {
        entry = await recentForWork(
          workId: workId,
          subjectId: context.subjectId,
        );
      }
      addEntry(entry);
    }

    final repo = await _repository();
    if (repo != null) {
      try {
        final progresses = <StreamProgress>[];
        var offset = 0;
        for (var pageIndex = 0; pageIndex < _recentMaxPages; pageIndex++) {
          final page = await repo.listRecentStreamProgress(
            limit: _recentPageSize,
            offset: offset,
            continuableOnly: true,
          );
          progresses.addAll(page);
          if (page.length < _recentPageSize) break;
          offset += page.length;
        }
        final byWork = <String, List<StreamProgress>>{};
        final order = <String>[];
        for (final progress in progresses) {
          final workId = progress.workId;
          if (seenWorks.contains(workId)) continue;
          final bucket = byWork[workId];
          if (bucket == null) {
            byWork[workId] = <StreamProgress>[progress];
            order.add(workId);
          } else {
            bucket.add(progress);
          }
        }
        for (final workId in order) {
          if (entries.length >= limit) break;
          final rows = byWork[workId]!;
          final entry = await _directEntryFromProgresses(
            repo: repo,
            workId: workId,
            progresses: rows,
            subjectId: _subjectIdFromWorkId(workId),
          );
          addEntry(entry);
        }
      } catch (_) {}
    }

    entries.sort((a, b) {
      final updated = (b.updatedAt?.millisecondsSinceEpoch ?? 0)
          .compareTo(a.updatedAt?.millisecondsSinceEpoch ?? 0);
      if (updated != 0) return updated;
      return a.workId.compareTo(b.workId);
    });
    return entries.take(limit).toList(growable: false);
  }

  Future<WorkspaceResumeReader?> _repository() async {
    try {
      return WorkspaceResumeReader.from(await _repositoryResolver());
    } catch (_) {
      return null;
    }
  }

  StreamWorkResumeProjection _emptyProjection({
    required String workId,
    required int? subjectId,
    required List<WorkChapterViewData> chapters,
  }) =>
      StreamWorkResumeProjection(
        workId: workId,
        subjectId: subjectId ?? _subjectIdFromWorkId(workId),
        chapters: List<WorkChapterViewData>.unmodifiable(chapters),
        resume: const WorkResumeViewData(),
        state: StreamResumeState.none,
        originalUnavailable: false,
        options: const <StreamResumeOption>[],
        updatedAt: null,
        preferredSourceId: null,
      );

  _ChapterProjectionInfo _projectChapter({
    required Map<(String, String), List<StreamProgress>> progressByEpisode,
    required Map<String, StreamLocalLink> localTargets,
    required String workId,
    required WorkChapterViewData chapter,
    required int chapterIndex,
  }) {
    if (localTargets.isEmpty && !progressByEpisode.containsKey((workId, chapter.chapterKey)) &&
        !chapter.completed && (chapter.progress ?? 0) <= 0) {
      return _ChapterProjectionInfo(
        chapterIndex: chapterIndex,
        projectedChapter: chapter,
        preferred: null,
        state: StreamResumeState.none,
        originalUnavailable: false,
        options: const [],
      );
    }
    final sourceBindings = <_SourceBinding>[];
    final bySourceKey = <String, _SourceBinding>{};
    final byStreamRuleEndpoint = <String, _SourceBinding>{};
    for (final source in chapter.sources) {
      final available = source.availability ==
              SourceItemAvailability.available &&
          (source.routes.isEmpty ||
              source.routes.any((route) => route.available));
      StreamLocalLink? target;
      SourceItemKey? ruleKey;
      String? ruleEndpoint;
      if (source.sourceId.startsWith('ls:')) {
        target = localTargets[source.sourceId];
      } else {
        final decoded = decodeStreamRuleSourceId(source.sourceId);
        if (decoded != null) {
          ruleEndpoint = 'stream-rule:${decoded.ruleId}';
          ruleKey = (
            endpointId: ruleEndpoint,
            providerItemId: decoded.ruleId,
          );
        }
      }
      final key = target?.source ?? ruleKey;
      final binding = _SourceBinding(
        source: source,
        available: available,
        sourceKey: key,
        localEpisode: target?.episode,
      );
      sourceBindings.add(binding);
      if (key != null) {
        bySourceKey.putIfAbsent(_sourceKeyToken(key), () => binding);
      }
      if (ruleEndpoint != null) {
        byStreamRuleEndpoint.putIfAbsent(ruleEndpoint, () => binding);
      }
    }

    final episodes = {
      (workId, chapter.chapterKey),
      for (final binding in sourceBindings)
        if (binding.localEpisode case final local?)
          (local.resolvedSeriesId, local.episodeKey),
    };
    final found = <String, StreamProgress>{
      for (final episode in episodes)
        for (final progress in progressByEpisode[episode] ?? const <StreamProgress>[])
          _partitionToken(progress.partition): progress,
    };

    final candidates = <_ResumeCandidate>[];
    var fallbackIndex = 0;
    for (final progress in found.values) {
      if (!progress.continuable) continue;
      final trustedTimeline =
          progress.timelineKind == StreamProgressTimelineKind.timeline;
      _SourceBinding? sourceBinding;
      if (!trustedTimeline) {
        final endpoint = progress.sourceEndpointId;
        final provider = progress.sourceProviderItemId;
        if (endpoint != null && provider != null) {
          sourceBinding = bySourceKey[_sourceKeyToken((
            endpointId: endpoint,
            providerItemId: provider,
          ))];
          if (sourceBinding == null &&
              endpoint.startsWith('stream-rule:') &&
              (provider.startsWith('stream:') ||
                  provider.startsWith('pending:'))) {
            sourceBinding = byStreamRuleEndpoint[endpoint];
          }
        }
      }
      final available = trustedTimeline
          ? sourceBindings.any((binding) => binding.available)
          : (sourceBinding?.available ?? false);
      final sourceId = trustedTimeline
          ? null
          : _safeOpaqueId(sourceBinding?.source.sourceId);
      final label = _safeLabel(
        sourceBinding?.source.displayName,
        index: fallbackIndex,
        trustedTimeline: trustedTimeline,
      );
      fallbackIndex++;
      candidates.add(_ResumeCandidate(
        optionId: _optionIdForToken(_partitionToken(progress.partition)),
        partKey: progress.partKey,
        positionMs: progress.positionMs,
        durationMs: progress.durationMs,
        completed: progress.completed,
        updatedAt: progress.updatedAt,
        revision: progress.revision,
        trustedTimeline: trustedTimeline,
        available: available,
        sourceId: sourceId,
        label: label,
      ));
    }
    if (candidates.isEmpty) {
      final legacy = _legacyCandidate(
        workId: workId,
        chapter: chapter,
        bindings: sourceBindings,
        fallbackIndex: fallbackIndex,
      );
      if (legacy != null) candidates.add(legacy);
    }
    candidates.sort(_compareCandidates);

    final preferred = candidates.isEmpty ? null : candidates.first;
    final activeOptions = candidates
        .where((candidate) =>
            !candidate.completed && candidate.positionMs > 0)
        .toList(growable: false);
    var state = StreamResumeState.none;
    var originalUnavailable = false;
    var options = const <_ResumeCandidate>[];
    if (preferred != null &&
        !preferred.completed &&
        preferred.positionMs > 0) {
      originalUnavailable = !preferred.available;
      if (activeOptions.length > 1 || !preferred.available) {
        state = StreamResumeState.requiresSelection;
        options = activeOptions;
      } else {
        state = StreamResumeState.ready;
        options = activeOptions;
      }
    }
    final projected = _projectChapterView(
      chapter: chapter,
      preferred: preferred,
      state: state,
    );
    return _ChapterProjectionInfo(
      chapterIndex: chapterIndex,
      projectedChapter: projected,
      preferred: preferred,
      state: state,
      originalUnavailable: originalUnavailable,
      options: options,
    );
  }

  _ResumeCandidate? _legacyCandidate({
    required String workId,
    required WorkChapterViewData chapter,
    required List<_SourceBinding> bindings,
    required int fallbackIndex,
  }) {
    final progress = chapter.progress;
    final completed = chapter.completed;
    if (!completed && (progress == null || progress <= 0)) return null;
    final durationMs = _parseDurationMs(chapter.durationLabel) ?? 0;
    final positionMs = completed && durationMs > 0
        ? durationMs
        : (durationMs > 0 && progress != null
            ? (progress.clamp(0.0, 1.0) * durationMs).round()
            : 0);
    if (!completed && positionMs <= 0) return null;
    final available = bindings.any((binding) => binding.available);
    final preferredSource = _preferredBinding(bindings);
    final sourceId = _safeOpaqueId(preferredSource?.source.sourceId);
    final label = _safeLabel(
      preferredSource?.source.displayName,
      index: fallbackIndex,
      trustedTimeline: false,
      fallback: '本地记录',
    );
    return _ResumeCandidate(
      optionId: _optionIdForToken('legacy|$workId|${chapter.chapterKey}'),
      partKey: '',
      positionMs: positionMs,
      durationMs: durationMs,
      completed: completed,
      updatedAt: null,
      revision: 0,
      trustedTimeline: false,
      available: available,
      sourceId: sourceId,
      label: label,
    );
  }

  WorkChapterViewData _projectChapterView({
    required WorkChapterViewData chapter,
    required _ResumeCandidate? preferred,
    required StreamResumeState state,
  }) {
    var progress = chapter.progress;
    var completed = chapter.completed;
    if (preferred != null) {
      completed = preferred.completed;
      if (preferred.completed) {
        progress = 1.0;
      } else if (preferred.durationMs > 0) {
        progress = (preferred.positionMs / preferred.durationMs)
            .clamp(0.0, 1.0)
            .toDouble();
      } else if (preferred.positionMs <= 0) {
        progress = chapter.progress;
      }
    }
    var preferredSourceId = chapter.preferredSourceId;
    var preferredRouteId = chapter.preferredRouteId;
    final candidateSourceId = preferred?.sourceId;
    if (state == StreamResumeState.ready && candidateSourceId != null) {
      final match = _chapterSource(chapter, candidateSourceId);
      if (match != null) {
        preferredSourceId = match.sourceId;
        preferredRouteId = _preferredRouteId(match);
      }
    }
    return chapter.copyWith(
      resumePreferredRuleId: state == StreamResumeState.ready
          ? decodeStreamRuleSourceId(candidateSourceId)?.ruleId : null,
      durationLabel: preferred != null && preferred.durationMs > 0
          ? formatWorkTime(preferred.durationMs)
          : chapter.durationLabel,
      progress: progress,
      completed: completed,
      isCurrent: false,
      preferredSourceId: preferredSourceId,
      preferredRouteId: preferredRouteId,
      sources: chapter.sources,
    );
  }

  Future<StreamResumeEntry?> _directEntryFromProgresses({
    required WorkspaceResumeReader repo,
    required String workId,
    required List<StreamProgress> progresses,
    required int? subjectId,
  }) async {
    final active = progresses
        .where((progress) =>
            progress.continuable &&
            !progress.completed &&
            progress.positionMs > 0)
        .toList(growable: false);
    if (active.isEmpty) return null;
    active.sort(_compareProgresses);
    final preferred = active.first;
    final chapterProgresses = active
        .where((progress) => progress.chapterKey == preferred.chapterKey)
        .toList(growable: false);
    final options = <StreamResumeOption>[];
    for (var index = 0; index < chapterProgresses.length; index++) {
      final progress = chapterProgresses[index];
      final trustedTimeline =
          progress.timelineKind == StreamProgressTimelineKind.timeline;
      final availability = await _directAvailability(repo, progress);
      final label = _safeLabel(
        availability.label,
        index: index,
        trustedTimeline: trustedTimeline,
      );
      options.add(StreamResumeOption(
        optionId: _optionIdForToken(_partitionToken(progress.partition)),
        label: label,
        partKey: progress.partKey,
        available: availability.available,
        preferred: index == 0,
        positionMs: progress.positionMs,
        durationMs: progress.durationMs,
        completed: progress.completed,
        updatedAt: progress.updatedAt,
        trustedTimeline: trustedTimeline,
        sourceId: availability.sourceId,
      ));
    }
    final preferredAvailable = options.first.available;
    final ready = options.length == 1 && preferredAvailable;
    final state = ready
        ? StreamResumeState.ready
        : StreamResumeState.requiresSelection;
    final chapterKey = await _mappedChapterKey(
      subjectId: subjectId,
      workId: workId,
      chapterKey: preferred.chapterKey,
    );
    return StreamResumeEntry(
      workId: workId,
      subjectId: subjectId,
      chapterKey: chapterKey,
      positionMs: preferred.positionMs,
      durationMs: preferred.durationMs,
      completed: false,
      knownCut: ready,
      nearbyPositionMs: ready ? null : preferred.positionMs,
      state: state,
      originalUnavailable:
          state == StreamResumeState.requiresSelection && !preferredAvailable,
      options: List<StreamResumeOption>.unmodifiable(options),
      updatedAt: preferred.updatedAt,
      preferredSourceId: ready ? options.first.sourceId : null,
    );
  }

  Future<({bool available, String label, String? sourceId})>
      _directAvailability(
    WorkspaceResumeReader repo,
    StreamProgress progress,
  ) async {
    if (progress.timelineKind == StreamProgressTimelineKind.timeline) {
      return (available: true, label: '可信时间线', sourceId: null);
    }
    final endpointId = progress.sourceEndpointId;
    final providerItemId = progress.sourceProviderItemId;
    if (endpointId == null || providerItemId == null) {
      return (available: false, label: '版本 1', sourceId: null);
    }
    final key = (endpointId: endpointId, providerItemId: providerItemId);
    try {
      return await repo.readCatalogSnapshot((view) async {
        final endpoints = await view.endpoints();
        final sources = await view.sourceItems(
          seriesCanonicalId: progress.workId,
        );
        final facts = await view.factsForKeys(<SourceItemKey>[key]);
        final endpoint = _firstWhereOrNull(
          endpoints,
          (item) => item.endpointId == endpointId,
        );
        final hasSource = sources.any((source) => source.key == key);
        final fact = facts[key];
        final available = endpoint != null &&
            endpoint.enabled &&
            hasSource &&
            fact != null &&
            fact.availability == SourceItemAvailability.available &&
            fact.directPlay != false;
        return (
          available: available,
          label: endpoint?.displayName ?? '',
          sourceId: null,
        );
      });
    } catch (_) {
      return (available: false, label: '版本 1', sourceId: null);
    }
  }

  StreamResumeEntry? _entryFromProjection(
    StreamWorkResumeProjection projection,
  ) {
    if (projection.state == StreamResumeState.none ||
        projection.resume.chapterKey == null ||
        projection.resume.positionMs <= 0) {
      return null;
    }
    final entry = projection.toEntry();
    if (entry.completed) return null;
    return entry;
  }

  Future<String> _mappedChapterKey({
    required int? subjectId,
    required String workId,
    required String chapterKey,
  }) async {
    if (subjectId == null) return chapterKey;
    final map = await _localChapterKeyMap(subjectId);
    if (map.isEmpty) return chapterKey;
    if (LogicalEpisodeKey.isValid(workId, chapterKey)) {
      final mapped = map[LogicalEpisodeKey(workId, chapterKey)];
      if (mapped != null) return mapped;
    }
    return chapterKey;
  }

  Future<Map<LogicalEpisodeKey, String>> _localChapterKeyMap(
    int subjectId,
  ) async {
    final local = _localBinding;
    if (local == null) return const {};
    final cached = local.cachedCatalog(subjectId);
    final catalog = _metadataStore?.readEpisodeCatalog(subjectId)?.value;
    try {
      final targets = await local.playbackTargets(subjectId,
        catalog: cached != null && cached.isNotEmpty ? cached :
            StreamEpisodeCatalog.fromCatalog(catalog,
              subjectId: subjectId, season: local.targetSeason(subjectId)));
      return {
        for (final entry in targets.entries) entry.value.logicalEpisodeKey: entry.key.$1,
      };
    } catch (_) {
      return const <LogicalEpisodeKey, String>{};
    }
  }

  StreamResumeOption _optionFor(
    _ResumeCandidate candidate, {
    required bool preferred,
  }) =>
      StreamResumeOption(
        optionId: candidate.optionId,
        label: candidate.label,
        partKey: candidate.partKey,
        available: candidate.available,
        preferred: preferred,
        positionMs: candidate.positionMs,
        durationMs: candidate.durationMs,
        completed: candidate.completed,
        updatedAt:
            candidate.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        trustedTimeline: candidate.trustedTimeline,
        sourceId: _safeOpaqueId(candidate.sourceId),
      );
}

class _ChapterProjectionInfo {
  const _ChapterProjectionInfo({
    required this.chapterIndex,
    required this.projectedChapter,
    required this.preferred,
    required this.state,
    required this.originalUnavailable,
    required this.options,
  });

  final int chapterIndex;
  final WorkChapterViewData projectedChapter;
  final _ResumeCandidate? preferred;
  final StreamResumeState state;
  final bool originalUnavailable;
  final List<_ResumeCandidate> options;
}

class _ResumeCandidate {
  const _ResumeCandidate({
    required this.optionId,
    required this.partKey,
    required this.positionMs,
    required this.durationMs,
    required this.completed,
    required this.updatedAt,
    required this.revision,
    required this.trustedTimeline,
    required this.available,
    required this.sourceId,
    required this.label,
  });

  final String optionId;
  final String partKey;
  final int positionMs;
  final int durationMs;
  final bool completed;
  final DateTime? updatedAt;
  final int revision;
  final bool trustedTimeline;
  final bool available;
  final String? sourceId;
  final String label;
}

class _SourceBinding {
  const _SourceBinding({
    required this.source,
    required this.available,
    required this.sourceKey,
    required this.localEpisode,
  });

  final WorkPlaySourceViewData source;
  final bool available;
  final SourceItemKey? sourceKey;
  final LogicalEpisodeKey? localEpisode;
}

const int _recentPageSize = 100;
const int _recentMaxPages = 2;

int _compareCandidates(_ResumeCandidate a, _ResumeCandidate b) {
  final updated = (b.updatedAt?.millisecondsSinceEpoch ?? 0)
      .compareTo(a.updatedAt?.millisecondsSinceEpoch ?? 0);
  if (updated != 0) return updated;
  final timeline = (a.trustedTimeline ? 0 : 1)
      .compareTo(b.trustedTimeline ? 0 : 1);
  if (timeline != 0) return timeline;
  final revision = b.revision.compareTo(a.revision);
  if (revision != 0) return revision;
  return a.optionId.compareTo(b.optionId);
}

int _compareProgresses(StreamProgress a, StreamProgress b) {
  final updated = b.updatedAt.millisecondsSinceEpoch
      .compareTo(a.updatedAt.millisecondsSinceEpoch);
  if (updated != 0) return updated;
  final timeline = (a.timelineKind == StreamProgressTimelineKind.timeline
          ? 0
          : 1)
      .compareTo(b.timelineKind == StreamProgressTimelineKind.timeline
          ? 0
          : 1);
  if (timeline != 0) return timeline;
  final revision = b.revision.compareTo(a.revision);
  if (revision != 0) return revision;
  return _partitionToken(a.partition).compareTo(_partitionToken(b.partition));
}

WorkChapterViewData _withCurrent(
  WorkChapterViewData chapter, {
  required bool isCurrent,
}) =>
    chapter.isCurrent == isCurrent ? chapter : chapter.copyWith(isCurrent: isCurrent);

WorkPlaySourceViewData? _chapterSource(
  WorkChapterViewData chapter,
  String sourceId,
) {
  for (final source in chapter.sources) {
    if (source.sourceId == sourceId) return source;
  }
  return null;
}

String? _preferredRouteId(WorkPlaySourceViewData source) {
  if (source.routes.isEmpty) return null;
  for (final route in source.routes) {
    if (route.available) return route.routeId;
  }
  return source.routes.first.routeId;
}

_SourceBinding? _preferredBinding(List<_SourceBinding> bindings) {
  for (final binding in bindings) {
    if (binding.available) return binding;
  }
  return bindings.isEmpty ? null : bindings.first;
}

T? _firstWhereOrNull<T>(Iterable<T> values, bool Function(T value) test) {
  for (final value in values) {
    if (test(value)) return value;
  }
  return null;
}

int? _subjectIdFromWorkId(String workId) {
  final match = RegExp(r'^bangumi:(\d+)$').firstMatch(workId.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

bool _workIdMatchesSubject(String workId, int? subjectId) {
  if (subjectId == null) return true;
  final parsed = _subjectIdFromWorkId(workId);
  return parsed == null || parsed == subjectId;
}

int? _parseDurationMs(String? label) {
  final trimmed = label?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final parts = trimmed.split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  final numbers = <int>[];
  for (final part in parts) {
    final number = int.tryParse(part);
    if (number == null || number < 0) return null;
    numbers.add(number);
  }
  final seconds = parts.length == 3
      ? numbers[0] * 3600 + numbers[1] * 60 + numbers[2]
      : numbers[0] * 60 + numbers[1];
  return seconds * 1000;
}

String _sourceKeyToken(SourceItemKey key) =>
    '${key.endpointId}\u0000${key.providerItemId}';

String _partitionToken(StreamProgressPartition partition) =>
    '${partition.workId}\u0000${partition.chapterKey}\u0000'
    '${partition.timelineKind.dbValue}\u0000${partition.timelineRef}\u0000'
    '${partition.partKey}\u0000${partition.bindingRevision ?? ''}';

String _optionIdForToken(String token) {
  var first = 0x811c9dc5;
  var second = 0x9e3779b9;
  for (final unit in token.codeUnits) {
    first = ((first ^ unit) * 0x01000193) & 0xffffffff;
    second = ((second + unit) * 33) & 0xffffffff;
    second ^= second >> 13;
  }
  final hex = '${first.toRadixString(16).padLeft(8, '0')}'
      '${second.toRadixString(16).padLeft(8, '0')}';
  return 'resume-$hex';
}

String? _safeOpaqueId(String? value) {
  final trimmed = value?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower.contains('://') ||
      lower.contains('%3a%2f%2f') ||
      lower.contains('%2f%2f') ||
      trimmed.contains('\\') ||
      trimmed.contains('/') ||
      trimmed.contains(' ')) {
    return null;
  }
  return trimmed;
}

String _safeLabel(
  String? raw, {
  required int index,
  required bool trustedTimeline,
  String? fallback,
}) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isNotEmpty && _looksSafeLabel(trimmed)) return trimmed;
  if (trustedTimeline) return '可信时间线';
  if (fallback != null && fallback.trim().isNotEmpty) return fallback.trim();
  return '版本 ${index + 1}';
}

bool _looksSafeLabel(String value) {
  if (value.length > 48) return false;
  final lower = value.toLowerCase();
  if (lower.contains('://') ||
      lower.contains('http:') ||
      lower.contains('https:') ||
      lower.contains('www.') ||
      lower.contains('%3a%2f%2f') ||
      lower.contains('%2f%2f')) {
    return false;
  }
  return !value.contains('/') &&
      !value.contains('\\') &&
      !value.contains('\n') &&
      !value.contains('\r');
}
