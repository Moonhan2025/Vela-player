import 'dart:collection';
import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../media/bangumi/index.dart';
import '../../config/index.dart' show VelaNetworkSettingsStore;
import 'stream_discovery_view.dart';
import '../../app/stream_play/management_index.dart';
import 'work_detail_view.dart';

export '../../app/playback_orchestrator/index.dart'
    show StreamEpisodeCatalog, streamSubjectSeason, streamSubjectYear, streamWorkChapterKey, resolveStreamSubject, StreamWorkLocalChaptersLoader;

/// Retain graph exclusions across the list-based page loader.
final class DiscoverySeriesMembers extends UnmodifiableListView<BangumiSubjectCandidate> {
  DiscoverySeriesMembers(super.items, this.rejectedIds);

  // Keep the original SeriesRejections view, including its overflow flag.
  final Set<int> rejectedIds;
}

BangumiSubjectDetail? resolveStreamDetail(
  BangumiSubjectCandidate subject, BangumiSubjectDetail? detail,
) {
  if (detail == null || detail.subjectId != subject.id) return null;
  final total = subject.episodeCount ?? 0;
  if (total <= detail.eps) return detail;
  return BangumiSubjectDetail(
    subjectId: detail.subjectId, name: detail.name, nameCn: detail.nameCn,
    platform: detail.platform, aliases: detail.aliases, summary: detail.summary,
    date: detail.date, eps: total, studio: detail.studio, coverUrl: detail.coverUrl,
    rating: detail.rating, tags: detail.tags, collection: detail.collection,
  );
}

bool streamSingleFeature(WorkDetailViewModel model, int? authoritative, {required bool movie}) {
  if ((authoritative ?? 1) != 1) return false;
  final main = model.allChapters.where(
    (c) => c.kind == WorkChapterKind.main &&
        (!c.chapterKey.startsWith('local:') || model.sourceMode == WorkSourceMode.localOnly),
  ).singleOrNull;
  return main != null && (movie || (main.episodeNumber == 1 && authoritative == 1));
}

String streamWorkSeasonKey(int subjectId) => 'bangumi:$subjectId:season';

/// Read the identifiers already projected by StreamLocalBinding. These keys
/// are for display only. Opening media still requires resolvePlaybackTarget.
typedef StreamLocalLink = ({LogicalEpisodeKey episode, SourceItemKey source});

StreamLocalLink? streamLocalLink(
  WorkChapterViewData chapter,
  WorkPlaySourceViewData source,
) {
  if (!source.isPlayable || !source.sourceId.startsWith('ls:')) return null;
  final route = source.routes.where((route) => route.available).firstOrNull;
  if (route == null || !route.routeId.startsWith('lr:')) return null;
  Object? decode(String token) =>
      jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(token.substring(3)))));
  try {
    if (decode(source.sourceId) case [String endpoint, String provider]) {
      if (decode(route.routeId) case {'c': String key, 'r': String root, 'e': String episode}) {
        if (key == chapter.chapterKey && endpoint.isNotEmpty && provider.isNotEmpty &&
            LogicalEpisodeKey.isValid(root, episode)) {
          return (
            episode: LogicalEpisodeKey(root, episode),
            source: (endpointId: endpoint, providerItemId: provider),
          );
        }
      }
    }
  } on FormatException {
    return null;
  }
  return null;
}

/// Local chapters match catalogue chapters only by [streamWorkChapterKey];
/// chapters returned with new keys are appended as real local chapters.
typedef StreamWorkSourcesLoader = Future<List<WorkPlaySourceViewData>> Function(
  BangumiSubjectCandidate subject,
  BangumiEpisodeEntry episode,
  Future<void>? abortTrigger,
);

/// Optional F6 overlay applied after the chapter catalogue and local/source
/// callbacks are merged. It only supplies projected resume data and chapter
/// view state for [loadStreamWorkDetail].
class StreamWorkResumeOverlay {
  const StreamWorkResumeOverlay({
    required this.resume,
    required this.chapters,
  });

  final WorkResumeViewData resume;
  final List<WorkChapterViewData> chapters;
}

typedef StreamWorkResumeLoader = Future<StreamWorkResumeOverlay> Function(
  BangumiSubjectCandidate subject,
  String workId,
  List<WorkChapterViewData> chapters,
);

/// F2 `StreamDiscoveryView` loader factories backed by F1's [BangumiDiscoveryStore].
extension BangumiDiscoveryStoreStreamLoaders on BangumiDiscoveryStore {
  StreamDiscoveryPageLoader currentSeasonLoader({
    DateTime? now,
    BangumiDataFallbackClient? fallback,
  }) =>
      (request) => _route(
        request,
        (store) async {
          final refresh = await store.refreshCurrentSeason(
            limit: request.pageSize,
            offset: request.offset,
            now: request.anchor ?? request.requestedAt ?? now,
            forceRefresh: request.refresh,
            abortTrigger: request.abortTrigger,
          );
          final result = _mapSubjectRefresh(refresh);
          if (request.page != 0 || result.status != StreamDiscoveryPageStatus.complete ||
              request.knownSubjects.isEmpty) {
            return result;
          }
          final anchor = request.anchor ?? request.requestedAt ?? now ?? DateTime.now();
          final seen = result.items.map((item) => item.id).toSet();
          return StreamDiscoveryPageResult(
            status: result.status,
            hasMore: result.hasMore,
            items: [
              ...result.items,
              for (final item in request.knownSubjects)
                if (item.id > 0 && item.overlapsQuarter(anchor) == true && seen.add(item.id)) item,
            ],
          );
        },
        now: request.anchor ?? request.requestedAt ?? now,
        fallback: fallback,
      );

  StreamDiscoveryPageLoader calendarLoader({
    BangumiDataFallbackClient? fallback,
    DateTime? now,
  }) =>
      (request) => _route(
        request,
        (store) async {
          final requestedAt = request.requestedAt ?? now ?? DateTime.now();
          final week = request.anchor;
          if (week != null) return store._knownWeek(week, requestedAt, request.knownSubjects);
          final refresh = await store.refreshCalendar(
            forceRefresh: request.refresh,
            abortTrigger: request.abortTrigger,
          );
          return _mapCalendarRefresh(refresh, requestedAt);
        },
        now: request.requestedAt ?? now,
        fallback: fallback,
      );

  // Only in-memory catalogues are evidence. Never shift today's calendar
  // or fan out requests to manufacture a historical schedule.
  StreamDiscoveryPageResult _knownWeek(
    DateTime anchor,
    DateTime requestedAt,
    List<BangumiSubjectCandidate> subjects,
  ) {
    final days = <int, Map<int, BangumiSubjectCandidate>>{};
    DateTime? earliest;
    var stale = false;
    for (final subject in subjects) {
      final snapshot = readEpisodeCatalog(subject.id);
      if (snapshot == null) continue;
      for (final episode in snapshot.value.episodes) {
        final date = episode.airDate;
        if (date != null && (earliest == null || date.isBefore(earliest))) earliest = date;
      }
      for (final episode in snapshot.value.episodesInWeek(anchor)) {
        stale |= snapshot.isExpiredAt(requestedAt);
        final day = episode.airDate!.weekday;
        (days[day] ??= {})[subject.id] = subject;
      }
    }
    final reason = days.isEmpty ? '该周放送表不可用，已知分集中没有该周的放送日期' : null;
    return StreamDiscoveryPageResult(
      status: days.isEmpty ? StreamDiscoveryPageStatus.failed : StreamDiscoveryPageStatus.complete,
      message: reason,
      stale: stale,
      week: DiscoveryWeek(
        date: anchor,
        requestedAt: requestedAt,
        earliest: earliest == null ? null : DiscoveryWeek.monday(earliest),
        source: days.isEmpty ? DiscoveryWeekSource.unavailable : DiscoveryWeekSource.datedEpisodes,
        unavailableReason: reason,
      ),
      items: const [],
      calendarDays: [
        for (final day in days.keys.toList()..sort())
          StreamDiscoveryCalendarDay(
            label: '星期${'一二三四五六日'[day - 1]}',
            items: List.unmodifiable(days[day]!.values),
            weekdayId: day,
          ),
      ],
    );
  }

  StreamDiscoveryPageLoader popularLoader() =>
      (request) => _route(request, (store) async {
        final sort = request.filters?.sort;
        if (sort == 'rank' || sort == 'score') {
          return _mapSubjectRefresh(await store.refreshIndex(
            sort: sort!,
            limit: request.pageSize,
            offset: request.offset,
            forceRefresh: request.refresh,
            abortTrigger: request.abortTrigger,
          ));
        }
        final refresh = await store.refreshPopular(
          limit: request.pageSize,
          offset: request.offset,
          forceRefresh: request.refresh,
          abortTrigger: request.abortTrigger,
        );
        return _mapSubjectRefresh(refresh);
      });

  StreamDiscoveryPageLoader searchLoader() =>
      (request) => _route(request, (store) async {
        final filters = request.filters;
        if (filters != null || request.query.trim().isEmpty) {
          return _mapSubjectRefresh(await store.refreshIndex(
            keyword: request.query.trim(),
            tagGroups: filters?.tagGroups ?? const [],
            from: filters?.from,
            until: filters?.until,
            minScore: filters?.minScore,
            platform: filters?.platform,
            sort: filters?.sort ?? 'default',
            forceRefresh: request.refresh,
            limit: request.pageSize,
            offset: request.offset,
            abortTrigger: request.abortTrigger,
          ));
        }
        final refresh = await store.refreshSearchPage(
          request.query,
          bypassCache: request.refresh,
          limit: request.pageSize,
          offset: request.offset,
          abortTrigger: request.abortTrigger,
        );
        final page = _mapSubjectRefresh(refresh);
        final root = page.items.where((item) => item.type == 2).firstOrNull;
        if (request.page != 0 || root == null ||
            page.status != StreamDiscoveryPageStatus.complete) { return page; }
        return StreamDiscoveryPageResult(
          items: page.items,
          status: page.status,
          hasMore: page.hasMore,
          loadSeries: (abort) async {
            final graph = await store.client.fetchSeriesGraph(
              root, abortTrigger: abort, bypassCache: request.refresh,
            );
            if (graph == null) return const [];
            return DiscoverySeriesMembers(
              graph.nodes.map((n) => n.subject)
                  .where((item) => !graph.rejectedIds.contains(item.id)),
              graph.rejectedIds,
            );
          },
        );
      });

  Future<StreamDiscoveryPageResult> _route(
    StreamDiscoveryPageRequest request,
    Future<StreamDiscoveryPageResult> Function(BangumiDiscoveryStore) fetch, {
    DateTime? now,
    BangumiDataFallbackClient? fallback,
  }) async {
    var cancelled = false;
    request.abortTrigger.then((_) => cancelled = true);
    final primary = await fetch(this);
    if (!cancelled) {
      diskCache?.rememberSubjects(primary.items);
      for (final day in primary.calendarDays) {
        diskCache?.rememberSubjects(day.items);
      }
    }
    if (!client.officialDefault || !primary.offline || cancelled) return primary;
    final calendar = request.section == StreamDiscoverySection.calendar;
    if (cancelled ||
        request.page != 0 ||
        primary.hasMore ||
        primary.items.isNotEmpty ||
        primary.calendarDays.isNotEmpty ||
        (!calendar &&
            request.section != StreamDiscoverySection.currentSeason)) {
      return primary;
    }
    final schedule = fallback ?? BangumiDataFallbackClient.shared;
    final date = now ?? DateTime.now();
    final rows = await schedule.load(now: date);
    if (cancelled) {
      return const StreamDiscoveryPageResult(
        items: [],
        status: StreamDiscoveryPageStatus.cancelled,
      );
    }
    if (rows.isEmpty) {
      final reason = '${primary.message ?? "数据源不可用"} · ${schedule.diagnostic}';
      return StreamDiscoveryPageResult(
        items: const [],
        status: StreamDiscoveryPageStatus.failed,
        offline: true,
        message: reason,
        week: calendar ? DiscoveryWeek(date: date, requestedAt: date,
            source: DiscoveryWeekSource.unavailable, unavailableReason: reason) : null,
      );
    }
    return StreamDiscoveryPageResult(
      status: StreamDiscoveryPageStatus.complete,
      offline: true,
      stale: schedule.usingStale,
      week: calendar ? DiscoveryWeek(date: date, requestedAt: date,
          source: DiscoveryWeekSource.bangumiData) : null,
      message: primary.message,
      items: calendar ? const [] : rows.map((r) => r.subject).toList(),
      calendarDays: [
        if (calendar)
          for (var day = 1; day <= 7; day++)
            if (rows.any((r) => r.weekday == day))
              StreamDiscoveryCalendarDay(
                label: '星期${'一二三四五六日'[day - 1]}',
                items: [
                  for (final row in rows)
                    if (row.weekday == day) row.subject,
                ],
                weekdayId: day,
              ),
      ],
    );
  }
}

bool _unavailable<T>(BangumiDiscoveryRefresh<T> refresh) =>
    refresh.issue == BangumiFetchIssue.invalidPayload ||
    refresh.issue == BangumiFetchIssue.timeout ||
    refresh.issue == BangumiFetchIssue.offline ||
    (refresh.httpStatus ?? 0) >= 500;

StreamDiscoveryPageResult _mapSubjectRefresh(
  BangumiDiscoveryRefresh<BangumiSubjectPage> refresh,
) {
  final issue = refresh.issue;
  if (issue == BangumiFetchIssue.cancelled) {
    return const StreamDiscoveryPageResult(
      items: <BangumiSubjectCandidate>[],
      status: StreamDiscoveryPageStatus.cancelled,
      message: '已取消加载',
    );
  }
  final attempted = refresh.attemptedValue;
  final cached = refresh.snapshot?.value;
  if (refresh.status == BangumiFetchStatus.complete) {
    final page = attempted ?? cached;
    return StreamDiscoveryPageResult(
      items: page?.items ?? const <BangumiSubjectCandidate>[],
      status: StreamDiscoveryPageStatus.complete,
      hasMore: page != null && _pageHasMore(page),
    );
  }
  if (refresh.status == BangumiFetchStatus.partial) {
    final page = cached ?? attempted;
    return StreamDiscoveryPageResult(
      items: page?.items ?? const <BangumiSubjectCandidate>[],
      status: StreamDiscoveryPageStatus.partial,
      hasMore: page != null && _pageHasMore(page),
      stale: cached != null && refresh.stale,
      offline: _unavailable(refresh),
    );
  }
  final page = cached ?? attempted;
  final items = page?.items ?? const <BangumiSubjectCandidate>[];
  final hasCached = cached != null || items.isNotEmpty;
  return StreamDiscoveryPageResult(
    items: items,
    status: StreamDiscoveryPageStatus.failed,
    hasMore: page != null && _pageHasMore(page),
    stale: hasCached || refresh.stale,
    offline: _unavailable(refresh),
    message: _discoveryFailureMessage(issue, status: refresh.httpStatus, hasCached: hasCached),
  );
}

StreamDiscoveryPageResult _mapCalendarRefresh(
  BangumiDiscoveryRefresh<BangumiCalendarResult> refresh,
  DateTime requestedAt,
) {
  final issue = refresh.issue;
  if (issue == BangumiFetchIssue.cancelled) {
    return const StreamDiscoveryPageResult(
      items: <BangumiSubjectCandidate>[],
      status: StreamDiscoveryPageStatus.cancelled,
      message: '已取消加载',
    );
  }
  final cached = refresh.snapshot?.value;
  final attempted = refresh.attemptedValue;
  final complete = refresh.status == BangumiFetchStatus.complete;
  final result = complete ? (attempted ?? cached) : (cached ?? attempted);
  final days = <StreamDiscoveryCalendarDay>[
    if (result != null)
      for (final day in result.days)
        StreamDiscoveryCalendarDay(
          label: _calendarDayLabel(day),
          items: List<BangumiSubjectCandidate>.unmodifiable(day.items),
          weekdayId: day.weekdayId,
        ),
  ];
  return StreamDiscoveryPageResult(
    items: const <BangumiSubjectCandidate>[],
    calendarDays: List<StreamDiscoveryCalendarDay>.unmodifiable(days),
    week: DiscoveryWeek(
      date: requestedAt,
      requestedAt: requestedAt,
      source: result == null ? DiscoveryWeekSource.unavailable
          : refresh.preservedPrevious ? DiscoveryWeekSource.cachedCalendar : DiscoveryWeekSource.calendar,
      unavailableReason: result == null
          ? _discoveryFailureMessage(issue, status: refresh.httpStatus, hasCached: false) : null,
    ),
    status: complete
        ? StreamDiscoveryPageStatus.complete
        : StreamDiscoveryPageStatus.failed,
    stale: !complete && cached != null,
    offline: _unavailable(refresh),
    message: complete
        ? null
        : _discoveryFailureMessage(issue, status: refresh.httpStatus, hasCached: cached != null),
  );
}

bool _pageHasMore(BangumiSubjectPage page) {
  final rows = page.searchRowCount ?? page.items.length;
  return rows > 0 && page.offset + rows < page.total;
}

String _calendarDayLabel(BangumiCalendarDay day) {
  final cn = day.weekdayCn.trim();
  if (cn.isNotEmpty) return cn;
  final en = day.weekdayEn.trim();
  if (en.isNotEmpty) return en;
  final ja = day.weekdayJa.trim();
  if (ja.isNotEmpty) return ja;
  return '星期${day.weekdayId}';
}

String _discoveryFailureMessage(BangumiFetchIssue? issue, {int? status, required bool hasCached}) =>
    switch (issue) {
      BangumiFetchIssue.httpError when status == 429 =>
        hasCached ? 'Bangumi 请求频率受限，正在显示本地缓存' : 'Bangumi 请求频率受限，请稍后重试',
      BangumiFetchIssue.httpError when status != null && status >= 500 =>
        hasCached ? 'Bangumi 服务暂时不可用，正在显示本地缓存' : 'Bangumi 服务暂时不可用（HTTP $status）',
      BangumiFetchIssue.httpError when status != null =>
        hasCached ? 'Bangumi 请求失败，正在显示本地缓存' : 'Bangumi 请求失败（HTTP $status）',
      BangumiFetchIssue.configuration => 'Bangumi 配置损坏，请在网络设置中重新设置',
      BangumiFetchIssue.cancelled => '已取消加载',
      BangumiFetchIssue.timeout => hasCached ? 'Bangumi 服务响应超时，正在显示本地缓存' : 'Bangumi 服务响应超时，请稍后重试',
      BangumiFetchIssue.offline => hasCached ? '当前离线，展示本地缓存（可重试）' : '网络不可用，请检查连接',
      BangumiFetchIssue.httpError => hasCached ? 'Bangumi 请求失败，正在显示本地缓存' : '服务暂时不可用，请稍后重试',
      BangumiFetchIssue.invalidPayload => hasCached ? 'Bangumi 返回数据异常，正在显示本地缓存' : '返回数据格式异常',
      BangumiFetchIssue.invalidArgument => '请求参数无效',
      _ => hasCached ? '当前离线，展示本地缓存（可重试）' : '加载失败，请重试',
    };

WorkDetailViewModel buildStreamWorkLoadingModel({
  required BangumiSubjectCandidate subject,
  String? workId,
  bool isMovie = false,
  bool isFavorite = false,
  WorkSourceMode sourceMode = WorkSourceMode.localFirst,
  int generation = 0,
  double initialScrollOffset = 0,
  WorkResumeViewData resume = const WorkResumeViewData(),
  String? subtitle,
  String? selectedChapterKey,
  List<String> metadata = const <String>[],
  String loadingStageLabel = '正在加载完整章节…',
}) {
  return WorkDetailViewModel(
    workId: _workIdFor(subject, workId),
    title: _displayTitle(subject),
    originalTitle: _originalTitle(subject),
    subtitle: subtitle ?? '',
    metadata: metadata,
    posterUrl: subject.coverUrl,
    isFavorite: isFavorite,
    sourceMode: sourceMode,
    selectedChapterKey: selectedChapterKey,
    initialScrollOffset: initialScrollOffset,
    resume: resume,
    isMovie: isMovie,
    generation: generation,
    isLoading: true,
    loadingStageLabel: loadingStageLabel,
  );
}

/// Maps a full Bangumi episode catalogue (all types/pages) into U1's
/// [WorkDetailViewModel]. [isMovie] is explicit, never inferred from title.
/// Catalogue chapters always remain even when no source is available.
Future<WorkDetailViewModel> loadStreamWorkDetail({
  required BangumiDiscoveryStore store,
  required BangumiSubjectCandidate subject,
  String? workId,
  bool isMovie = false,
  bool isFavorite = false,
  WorkSourceMode sourceMode = WorkSourceMode.localFirst,
  int generation = 0,
  int episodePageSize = 100,
  int maxEpisodePages = 20,
  WorkResumeViewData resume = const WorkResumeViewData(),
  String? selectedChapterKey,
  String? subtitle,
  List<String> metadata = const <String>[],
  Future<void>? abortTrigger,
  BangumiSubjectDetail? subjectDetail,
  StreamSeasonRelations? relations,
  StreamEpisodeCatalog? previousCatalog,
  bool previewOnly = false,
  BangumiEpisodeCatalog? previewCatalog,
  Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>>? pendingCatalog,
  StreamWorkLocalChaptersLoader? localChaptersLoader,
  StreamWorkSourcesLoader? sourcesLoader,
  List<WorkPlaySourceViewData> sharedSources = const [],
  StreamWorkResumeLoader? resumeLoader,
}) async {
  if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
  final initial = store.scope;
  WorkDetailViewModel stale() => buildStreamWorkLoadingModel(
    subject: subject, generation: generation, workId: workId, sourceMode: sourceMode,
    loadingStageLabel: '来源或缓存已变更，请重新加载',
  );
  final seasonKey = streamWorkSeasonKey(subject.id);
  BangumiDiscoveryRefresh<BangumiEpisodeCatalog>? refresh;
  if (!previewOnly && subject.id > 0) {
    try {
      refresh =
          await (pendingCatalog ??
              store.refreshEpisodeCatalog(
                subject.id,
                knownCount: subjectDetail?.subjectId == subject.id ? subjectDetail?.eps : null,
                pageSize: episodePageSize,
                maxPages: maxEpisodePages,
                abortTrigger: abortTrigger,
              ));
    } catch (_) {
      // Keep local chapters and title-based source search available offline.
    }
  }
  if (initial != store.scope) return stale();
  final cancelled = refresh?.issue == BangumiFetchIssue.cancelled;
  final cachedCatalog = refresh?.snapshot?.value;
  final attemptedCatalog = refresh?.attemptedValue;
  final catalog = previewOnly
      ? previewCatalog
      : refresh?.preservedPrevious == true
      ? cachedCatalog
      : refresh?.status == BangumiFetchStatus.complete
      ? (attemptedCatalog ?? cachedCatalog)
      : (cachedCatalog ?? attemptedCatalog);
  final detail = subjectDetail?.subjectId == subject.id ? subjectDetail : null;
  final previous = previousCatalog?.subject?.id == subject.id ? previousCatalog : null;
  final links = relations ?? previous?.relations;
  final entries = catalog?.subjectId == subject.id ? catalog!.episodes : const <BangumiEpisodeEntry>[];
  final candidate = resolveStreamSubject(subject, detail,
      minimumEpisodeCount: previous?.subject?.episodeCount);
  final confirmedYear = previous?.verifiedYear(subject.id) ?? streamSubjectYear(detail);
  final keepPrevious = previous != null && previous.isNotEmpty &&
      (entries.isEmpty || (catalog?.isComplete != true && previous.alignment.catalogComplete));
  final episodes = keepPrevious
      ? previous.withEvidence(candidate: candidate, confirmedYear: confirmedYear, links: links)
      : StreamEpisodeCatalog.fromCatalog(
          catalog,
          subjectId: subject.id,
          // A translated search result may carry the only season marker.
          // Retain that evidence for alignment, never as the display name.
          season: streamSubjectSeason(subject, detail, entries, links),
          subject: candidate,
          year: confirmedYear,
          relations: links,
        );
  final alignment = episodes.alignment;
  final original = (detail?.name.trim().isNotEmpty ?? false)
      ? detail!.name.trim() : candidate.name.trim();
  String? failure;
  if (cancelled) {
    failure = '已取消加载';
  } else if (refresh?.status == BangumiFetchStatus.partial) {
    failure = '章节未能完整加载，请重试';
  } else if (refresh?.status == BangumiFetchStatus.failed) {
    failure = _detailFailureMessage(
      refresh!.issue,
      status: refresh.httpStatus,
      hasCached: cachedCatalog != null,
    );
  } else if (!previewOnly && catalog == null && subject.id > 0) {
    failure = '章节加载失败，请重试';
  }

  var localChapters = const <WorkChapterViewData>[];
  if (!cancelled && localChaptersLoader != null) {
    try {
      localChapters = await SourceSelectionPolicy.withSharedFacts(
        () => localChaptersLoader(candidate, episodes, abortTrigger),
      );
    } catch (_) {
      failure ??= '部分本地数据加载失败';
    }
  }

  if (initial != store.scope) return stale();
  // Keep the requested year on the chapter so the binding guard can
  // compare it with the independently confirmed catalogue year.
  final year = streamSubjectYear(detail) ?? episodes.year;
  final localByKey = <String, WorkChapterViewData>{};
  for (final chapter in localChapters) {
    localByKey.putIfAbsent(chapter.chapterKey, () => chapter);
  }
  final chapters = <WorkChapterViewData>[];
  final catalogKeys = <String>{};
  final rules = WorkChapterViewData.freezeSources(sharedSources);
  for (final entry in episodes) {
    final key = streamWorkChapterKey(subject.id, entry.externalId);
    if (!catalogKeys.add(key)) continue;
    // A catalogue key already passed EpisodeAlignment (including its
    // single-root scanner default S1 rule). Filter only unmatched extras.
    final local = localByKey[key];
    var sources = local?.sources ?? const <WorkPlaySourceViewData>[];
    if (!cancelled && sourcesLoader != null) {
      try {
        if (initial != store.scope) return stale();
        final loaded = await sourcesLoader(candidate, entry, abortTrigger);
        if (initial != store.scope) return stale();
        if (loaded.isNotEmpty) sources = loaded;
      } catch (_) {
        failure ??= '部分来源加载失败';
        sources = local?.sources ?? const <WorkPlaySourceViewData>[];
      }
    }
    chapters.add(_mergeCatalogChapter(
      chapterKey: key,
      entry: entry,
      local: local,
      sources: rules.isEmpty || cancelled
          ? sources
          : sources.isEmpty ? rules : [...sources, ...rules],
      alignment: alignment,
      year: year,
      originalTitle: original.isEmpty ? null : original,
    ));
  }
  final seasonNumber = alignment.targetSeasonNumber;
  for (final chapter in localByKey.values) {
    if (catalogKeys.contains(chapter.chapterKey)) continue;
    if (seasonNumber != null &&
        chapter.seasonNumber != null &&
        chapter.seasonNumber != seasonNumber) {
      continue;
    }
    chapters.add(chapter);
  }
  final resolvedWorkId = _workIdFor(subject, workId);
  final count = detail?.eps ?? 0;
  final titles = [subject.name, subject.nameCn, ?detail?.name, ?detail?.nameCn, ?detail?.platform];
  final seasons = titles.expand(extractExplicitStreamSeasonNumbers).toSet();
  final special = RegExp(r'剧场版|劇場版|电影|映画|特典|合集|\b(?:ova|oad|sp|movie|pv|special)\b', caseSensitive: false);
  if (!cancelled &&
      subject.id > 0 &&
      !isMovie &&
      detail?.isMovie != true &&
      count > 0 &&
      count <= 2000 &&
      seasons.length <= 1 &&
      !titles.any(special.hasMatch) &&
      (episodes.isEmpty || !alignment.catalogComplete) &&
      !chapters.any((c) => c.kind == WorkChapterKind.main && (c.episodeNumber ?? 0) > count)) {
    final known = chapters.where((c) => c.kind == WorkChapterKind.main).map((c) => c.episodeNumber).toSet();
    for (var n = 1; n <= count; n++) {
      if (known.contains(n)) continue;
      chapters.add(
        WorkChapterViewData(
          chapterKey: provisionalEpisodeKey(resolvedWorkId, seasonNumber, n),
          title: '第 ${n.toString().padLeft(2, '0')} 集',
          episodeNumber: n,
          seasonNumber: seasonNumber,
          year: year,
          originalTitle: original,
          sources: rules,
        ),
      );
    }
    if (chapters.any((c) => c.chapterKey.startsWith('provisional:'))) {
      failure = '${failure == null ? '' : '$failure · '}暂按集数显示，可从播放来源选集';
    }
  }
  if (initial != store.scope) return stale();
  var appliedChapters = List<WorkChapterViewData>.unmodifiable(chapters);
  var appliedResume = resume;
  if (!cancelled && resumeLoader != null) {
    try {
      final overlay = await resumeLoader(
        candidate,
        resolvedWorkId,
        appliedChapters,
      );
      appliedChapters = List<WorkChapterViewData>.unmodifiable(overlay.chapters);
      appliedResume = overlay.resume;
    } catch (_) {
      failure ??= '继续观看信息加载失败';
    }
  }
  if (initial != store.scope) return stale();
  final orderedChapters = appliedChapters;
  final season = WorkSeasonViewData(
    seasonKey: seasonKey,
    label: isMovie ? '正片' : '完整条目',
    chapters: orderedChapters,
  );
  final chapterKeys = orderedChapters.map((c) => c.chapterKey).toSet();
  final selected = selectedChapterKey != null &&
          chapterKeys.contains(selectedChapterKey)
      ? selectedChapterKey
      : (appliedResume.chapterKey != null &&
              chapterKeys.contains(appliedResume.chapterKey)
          ? appliedResume.chapterKey
          : (orderedChapters.isEmpty ? null : orderedChapters.first.chapterKey));
  return WorkDetailViewModel(
    workId: resolvedWorkId,
    networkScope: initial,
    title: _displayTitle(candidate),
    originalTitle: _originalTitle(candidate),
    subjectDetail: resolveStreamDetail(candidate, detail),
    subtitle: subtitle ?? '',
    metadata: metadata,
    posterUrl: candidate.coverUrl,
    isFavorite: isFavorite,
    sourceMode: sourceMode,
    seasons: <WorkSeasonViewData>[season],
    selectedSeasonKey: seasonKey,
    selectedChapterKey: selected,
    resume: appliedResume,
    isMovie: isMovie,
    generation: generation,
    isLoading: false,
    failureMessage: failure,
  );
}

WorkChapterViewData _mergeCatalogChapter({
  required String chapterKey,
  required BangumiEpisodeEntry entry,
  required WorkChapterViewData? local,
  required List<WorkPlaySourceViewData> sources,
  required EpisodeAlignment alignment,
  required String? year,
  required String? originalTitle,
}) {
  final catalogTitle = entry.title.trim();
  final localTitle = local?.title.trim() ?? '';
  final title = catalogTitle.isNotEmpty
      ? catalogTitle
      : (localTitle.isNotEmpty ? localTitle : entry.displayNumber);
  return WorkChapterViewData(
    chapterKey: chapterKey,
    title: title,
    episodeNumber: _strictEpisodeNumber(entry.rawSort),
    catalogComplete: alignment.catalogComplete,
    year: year,
    originalTitle: originalTitle,
    seasonNumber: alignment.targetSeasonNumber,
    absoluteEpisodeNumber: alignment.absoluteEpisodeNumbers[entry.externalId],
    seasonEpisodeNumber: alignment.seasonEpisodeNumbers[entry.externalId],
    stillUrl: local?.stillUrl,
    thumbnailFile: local?.thumbnailFile,
    kind: entry.type == 0 ? WorkChapterKind.main : WorkChapterKind.special,
    durationLabel: local?.durationLabel,
    progress: local?.progress,
    completed: local?.completed ?? false,
    isCurrent: local?.isCurrent ?? false,
    preferredSourceId: local?.preferredSourceId,
    preferredRouteId: local?.preferredRouteId,
    sources: sources,
  );
}

int? _strictEpisodeNumber(num rawSort) {
  if (!rawSort.isFinite || rawSort < 0) return null;
  if (rawSort != rawSort.truncate()) return null;
  return rawSort.toInt();
}

String _detailFailureMessage(BangumiFetchIssue? issue, {int? status, required bool hasCached}) =>
    switch (issue) {
      BangumiFetchIssue.httpError when status == 429 =>
        hasCached ? 'Bangumi 请求频率受限，正在显示本地缓存' : 'Bangumi 请求频率受限，请稍后重试',
      BangumiFetchIssue.httpError when status != null && status >= 500 =>
        hasCached ? 'Bangumi 服务暂时不可用，正在显示本地缓存' : 'Bangumi 服务暂时不可用（HTTP $status）',
      BangumiFetchIssue.httpError when status != null =>
        hasCached ? 'Bangumi 请求失败，正在显示本地缓存' : 'Bangumi 请求失败（HTTP $status）',
      BangumiFetchIssue.configuration => 'Bangumi 配置损坏，请在网络设置中重新设置',
      BangumiFetchIssue.cancelled => '已取消加载',
      BangumiFetchIssue.timeout => hasCached ? 'Bangumi 服务响应超时，正在显示本地缓存' : 'Bangumi 服务响应超时，请稍后重试',
      BangumiFetchIssue.offline => hasCached ? '网络不可用，显示已缓存章节' : '网络不可用，请检查连接',
      BangumiFetchIssue.httpError => hasCached ? '服务响应异常，显示已缓存章节' : '服务暂时不可用，请稍后重试',
      BangumiFetchIssue.invalidPayload => hasCached ? '章节数据异常，显示已缓存章节' : '返回章节数据异常',
      BangumiFetchIssue.invalidArgument => '请求参数无效',
      _ => hasCached ? '章节加载失败，显示已缓存章节' : '章节加载失败，请重试',
    };

String _workIdFor(BangumiSubjectCandidate subject, String? workId) {
  final trimmed = workId?.trim();
  return trimmed != null && trimmed.isNotEmpty
      ? trimmed
      : subject.id > 0
      ? 'bangumi:${subject.id}'
      : 'stream:${Uri.encodeComponent(_displayTitle(subject))}';
}

String _displayTitle(BangumiSubjectCandidate subject) {
  return streamSubjectTitle(subject) ?? '';
}

String? _originalTitle(BangumiSubjectCandidate subject) {
  final name = streamWorkTitle(subject.name);
  if (name == null) return null;
  return name == _displayTitle(subject) ? null : name;
}
