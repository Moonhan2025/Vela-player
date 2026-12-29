import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart';
import '../stream_discovery_binding.dart' show DiscoverySeriesMembers;
import '../stream_workspace/session.dart' show StreamSessionState;
import 'models.dart';
import 'view.dart';

class SectionState {
  bool visited = false;
  List<BangumiSubjectCandidate> items = <BangumiSubjectCandidate>[];
  List<StreamDiscoveryCalendarDay> calendarDays =
      <StreamDiscoveryCalendarDay>[];
  int nextPage = 0;
  String? cursor;
  DiscoveryIndexFilters? filters;
  DateTime? anchor, requestedAt;
  DiscoveryWeek? week;
  List<BangumiSubjectCandidate> weekSubjects = const [];
  bool restarting = false;
  int emptyPages = 0;
  bool hasMore = false;
  bool loading = false;
  bool refreshing = false;
  bool loadingMore = false;
  bool stale = false;
  bool offline = false;
  String? outage;
  bool partial = false;
  String? notice;
  bool errorIsCancelled = false;
  bool retryMore = false;
  int requestId = 0;
  Completer<void>? abort;
  String query = '';
  int generation = 0;
  Completer<void>? graphAbort;
  Map<int, int> timeline = const {};
  Set<int> rejectedIds = const {};
  void clearSeries() {
    timeline = const {};
    rejectedIds = const {};
  }

  void cancelSeries() {
    generation++;
    graphAbort?.complete();
    graphAbort = null;
  }

  bool get busy => loading || refreshing || loadingMore;
}

abstract class DiscoveryRequestState extends State<StreamDiscoveryView> {
  late StreamDiscoverySection active;
  final Map<StreamDiscoverySection, SectionState> sections = {
    for (final section in StreamDiscoverySection.values)
      section: SectionState(),
  };
  late final TextEditingController searchController;
  final Set<int> favoriteIds = <int>{};
  int? _favoriteRevision;
  int? selectedCalendarDayIndex;
  bool calendarSortByScore = false;

  final _network = VelaNetworkSettingsStore.instance;
  Listenable? _memoryChanges;
  late int _revision = _network.revision;
  final _dirty = <StreamDiscoverySection>{};

  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    if (!_visible) sections[StreamDiscoverySection.search]!.cancelSeries();
    if (_visible && _dirty.remove(active)) refresh(active);
  }

  void _networkChanged() {
    _revision = _network.revision;
    StreamCoverCache.instance.syncNetwork();
    for (final entry in sections.entries) {
      if (!entry.value.visited ||
          (entry.key == StreamDiscoverySection.favorites && !entry.value.busy) ||
          (entry.key == StreamDiscoverySection.search && !entry.value.busy &&
              entry.value.nextPage == 0 && entry.value.query.isEmpty)) {
        continue;
      }
      _invalidateInFlight(entry.value);
      entry.value.weekSubjects = const [];
      entry.value
        ..loading = false
        ..refreshing = false
        ..loadingMore = false;
      _dirty.add(entry.key);
    }
    if (_visible && _dirty.remove(active)) refresh(active);
  }

  int get _pageSize => widget.pageSize < 1 ? 20 : widget.pageSize;

  @override
  void initState() {
    super.initState();
    _network.listenable.addListener(_networkChanged);
    active = widget.initialSection;
    searchController = TextEditingController(
      text: widget.initialSearchQuery ?? '',
    );
    favoriteIds.addAll(widget.favoriteIds);
    _favoriteRevision = context.findAncestorStateOfType<StreamSessionState>()?.favoriteRevision;
    final state = sections[active]!;
    state.visited = true;
    if (active != StreamDiscoverySection.search) {
      _startRequest(
        active,
        page: 0,
        refresh: false,
        more: false,
        notify: false,
      );
    }
  }

  @override
  void didUpdateWidget(covariant StreamDiscoveryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.favoriteIds, widget.favoriteIds)) {
      favoriteIds
        ..clear()
        ..addAll(widget.favoriteIds);
      const section = StreamDiscoverySection.favorites;
      final state = sections[section]!;
      final revision = context.findAncestorStateOfType<StreamSessionState>()?.favoriteRevision;
      final changed = revision == null ? !_sameIds(oldWidget.favoriteIds, favoriteIds)
          : revision != _favoriteRevision;
      _favoriteRevision = revision;
      if (state.visited && (changed || state.items.isEmpty && !state.busy &&
          favoriteIds.isNotEmpty && oldWidget.favoriteIds.isEmpty)) {
        _startRequest(section, page: 0, refresh: true, more: false, reset: true, notify: false);
      }
    }
  }

  static bool _sameIds(Set<int> a, Set<int> b) =>
      a.length == b.length && a.every(b.contains);

  @override
  void dispose() {
    _memoryChanges?.removeListener(_networkChanged);
    _network.listenable.removeListener(_networkChanged);
    for (final state in sections.values) {
      state.cancelSeries();
      final abort = state.abort;
      state.abort = null;
      if (abort != null && !abort.isCompleted) abort.complete();
      state.requestId++;
    }
    searchController.dispose();
    super.dispose();
  }

  StreamDiscoveryPageLoader? _loaderFor(StreamDiscoverySection section) =>
      switch (section) {
        StreamDiscoverySection.currentSeason => widget.loadCurrentSeason,
        StreamDiscoverySection.calendar => widget.loadCalendar,
        StreamDiscoverySection.popular => widget.loadPopular,
        StreamDiscoverySection.favorites => widget.loadFavorites,
        StreamDiscoverySection.search => widget.loadSearch,
      };

  void selectSection(StreamDiscoverySection section) {
    if (active == section) return;
    sections[active]!.cancelSeries();
    setState(() => active = section);
    final state = sections[section]!;
    if (_dirty.remove(section)) {
      refresh(section);
    } else if (!state.visited) {
      state.visited = true;
      if (section != StreamDiscoverySection.search) {
        _startRequest(section, page: 0, refresh: false, more: false);
      }
    }
  }

  void _invalidateInFlight(SectionState state, {bool more = false}) {
    if (!more) state.cancelSeries();
    final abort = state.abort;
    state.abort = null;
    if (abort != null && !abort.isCompleted) abort.complete();
    state.requestId++;
  }

  void _startRequest(
    StreamDiscoverySection section, {
    required int page,
    required bool refresh,
    required bool more,
    String? query,
    bool reset = false,
    bool notify = true,
  }) {
    final state = sections[section]!;
    final loader = _loaderFor(section);
    _invalidateInFlight(state, more: more);
    final normalizedQuery = (query ?? state.query).trim();
    final calendar = section == StreamDiscoverySection.calendar;
    if (!more) {
      final now = DateTime.now();
      if (calendar && state.anchor == null && state.week != null && state.week!.start != DiscoveryWeek.monday(now)) reset = true;
      state.requestedAt = now;
    }
    final known = <int, BangumiSubjectCandidate>{};
    if (!more && (section == StreamDiscoverySection.currentSeason ||
        section == StreamDiscoverySection.calendar && state.anchor != null)) {
      for (final item in state.weekSubjects) {
        known[item.id] = item;
      }
      for (final other in sections.values) {
        if (state.weekSubjects.isNotEmpty) break;
        for (final item in other.items.followedBy(other.calendarDays.expand((day) => day.items))) {
          if (item.id > 0) known.putIfAbsent(item.id, () => item);
        }
      }
    }
    // Keep the original subject set through gaps, never projected weekday rows as evidence.
    if (calendar) {
      state.weekSubjects = state.anchor == null ? const [] : List.unmodifiable(known.values);
      if (reset) state.week = null;
    }
    if (section == StreamDiscoverySection.search) state.query = normalizedQuery;
    if (!more) state.emptyPages = 0;
    if (reset) {
      state.clearSeries();
      state.items = <BangumiSubjectCandidate>[];
      state.calendarDays = <StreamDiscoveryCalendarDay>[];
      state.nextPage = 0;
      state.cursor = null;
      state.hasMore = false;
      state.stale = false;
      state.offline = false;
      state.partial = false;
      state.notice = null;
      state.errorIsCancelled = false;
      state.retryMore = false;
    } else {
      state.notice = null;
      state.errorIsCancelled = false;
      state.retryMore = false;
    }
    if (loader == null) {
      state
        ..loading = false
        ..refreshing = false
        ..loadingMore = false;
      if (notify) setState(() {});
      return;
    }
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    state.loading = state.refreshing = state.loadingMore = false;
    if (more) {
      state.loadingMore = true;
    } else if (refresh && hasPayload) {
      state.refreshing = true;
    } else {
      state.loading = true;
    }
    final abort = Completer<void>();
    state.abort = abort;
    final id = state.requestId;
    final request = StreamDiscoveryPageRequest(
      section: section,
      page: page,
      pageSize: _pageSize,
      query: normalizedQuery,
      refresh: refresh,
      abortTrigger: abort.future,
      cursor: more ? state.cursor : null,
      filters: state.filters,
      anchor: state.anchor,
      requestedAt: state.requestedAt,
      knownSubjects: calendar ? state.weekSubjects : known.values.toList(),
    );
    if (notify) setState(() {});
    unawaited(_runRequest(state, loader, request, id));
  }

  Future<void> _runRequest(
    SectionState state,
    StreamDiscoveryPageLoader loader,
    StreamDiscoveryPageRequest request,
    int id,
  ) async {
    final revision = _revision;
    StreamDiscoveryPageResult result;
    try {
      final pending = loader(request);
      if (_memoryChanges == null) {
        final session = context.findAncestorStateOfType<StreamSessionState>();
        _memoryChanges = session?.storeInstance?.memoryChanges;
        _memoryChanges?.addListener(_networkChanged);
      }
      result = await pending;
    } catch (_) {
      result = const StreamDiscoveryPageResult(
        items: <BangumiSubjectCandidate>[],
        status: StreamDiscoveryPageStatus.failed,
      );
    }
    if (!mounted || state.requestId != id || revision != _revision) {
      return;
    }
    if (result.invalidated) {
      if (!state.restarting) {
        state.restarting = true;
        _startRequest(request.section, page: 0, refresh: true, more: false, reset: true);
        return;
      }
      result = const StreamDiscoveryPageResult(
        items: [], status: StreamDiscoveryPageStatus.failed,
        message: '收藏记录有更新，请重试',
      );
    }
    state.restarting = false;
    state.week = result.week;
    if (result.week?.unavailableReason != null) state.calendarDays = const [];
    state.abort = null;
    state.offline = result.offline;
    state.outage = result.offline ? result.message : null;
    final more = request.page > 0;
    final hasPayload =
        result.items.isNotEmpty || result.calendarDays.isNotEmpty;
    state.loading = false;
    state.refreshing = false;
    state.loadingMore = false;
    // An expired but readable page still owns its upstream pagination,
    // including a first page whose entire payload was filtered out.
    final cachedPage = result.status == StreamDiscoveryPageStatus.failed &&
        result.stale && (more || !hasPayload && result.hasMore);
    if (result.status == StreamDiscoveryPageStatus.complete ||
        result.status == StreamDiscoveryPageStatus.partial || cachedPage) {
      if (more) {
        state.items = <BangumiSubjectCandidate>[
          ...state.items,
          ...result.items,
        ];
        state.calendarDays = <StreamDiscoveryCalendarDay>[
          ...state.calendarDays,
          ...result.calendarDays,
        ];
      } else {
        state.items = List<BangumiSubjectCandidate>.unmodifiable(result.items);
        state.calendarDays = List<StreamDiscoveryCalendarDay>.unmodifiable(
          result.calendarDays,
        );
      }
      if (request.section == StreamDiscoverySection.favorites ||
          request.section == StreamDiscoverySection.popular ||
          request.section == StreamDiscoverySection.currentSeason) {
        state.cursor = result.nextCursor;
        final seen = <int>{};
        state.items = state.items.where((item) => item.id <= 0 || seen.add(item.id)).toList();
      }
      if (request.section == StreamDiscoverySection.search) {
        if (!more) state.clearSeries();
        state.items = mergeSearchResults(state.items);
      }
      state.nextPage = request.page + 1;
      state.hasMore = result.hasMore;
      state.stale = result.stale;
      state.offline = result.offline;
      state.partial = result.status == StreamDiscoveryPageStatus.partial;
      state.notice = null;
      state.errorIsCancelled = false;
      state.retryMore = false;
    } else if (hasPayload && !more) {
      state.items = List<BangumiSubjectCandidate>.unmodifiable(result.items);
      state.calendarDays = List<StreamDiscoveryCalendarDay>.unmodifiable(
        result.calendarDays,
      );
      state.nextPage = request.page + 1;
      state.hasMore = result.hasMore;
      state.stale = true;
      state.offline = result.offline;
      state.partial = false;
      state.notice =
          result.message ??
          (result.status == StreamDiscoveryPageStatus.cancelled
              ? '已取消加载'
              : '加载失败，显示缓存内容');
      state.errorIsCancelled =
          result.status == StreamDiscoveryPageStatus.cancelled;
      state.retryMore = false;
    } else {
      state.notice =
          result.message ??
          (result.status == StreamDiscoveryPageStatus.cancelled
              ? '已取消加载'
              : '加载失败，请重试');
      state.errorIsCancelled =
          result.status == StreamDiscoveryPageStatus.cancelled;
      state.retryMore = more;
    }
    // Bound automatic advancement for very sparse filters. The empty state
    // keeps the manual continuation available after the first skipped page.
    if (result.items.isNotEmpty) state.emptyPages = 0;
    if (state.hasMore && result.items.isEmpty && state.notice == null &&
        ++state.emptyPages == 1 &&
        (request.section != StreamDiscoverySection.favorites ||
            state.cursor != request.cursor)) {
      _startRequest(request.section, page: state.nextPage, refresh: request.refresh, more: true);
      return;
    }
    setState(() {});
    final load = result.loadSeries;
    if (load == null || more || !_visible || active != request.section) return;
    final token = state.graphAbort = Completer<void>();
    final generation = state.generation;
    try {
      final series = await load(token.future);
      if (!mounted || token.isCompleted || state.generation != generation ||
          revision != _revision || state.query != request.query || series.isEmpty) { return; }
      setState(() {
        state.rejectedIds = series is DiscoverySeriesMembers ? series.rejectedIds : const {};
        state.timeline = {for (var i = 0; i < series.length; i++) series[i].id: i};
        state.items = mergeSearchResults([...state.items, ...series]);
      });
    } catch (_) {
      // The committed base page remains usable when enrichment fails.
    } finally {
      if (identical(state.graphAbort, token)) state.graphAbort = null;
    }
  }

  void cancel(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (!state.busy) return state.cancelSeries();
    final more = state.loadingMore;
    _invalidateInFlight(state);
    setState(() {
      state.loading = false;
      state.refreshing = false;
      state.loadingMore = false;
      state.notice = '已取消加载';
      state.errorIsCancelled = true;
      state.retryMore = more;
    });
  }

  void refresh(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (section == StreamDiscoverySection.search && state.nextPage == 0 &&
        state.query.isEmpty && state.filters == null) {
      submitSearch();
      return;
    }
    _startRequest(section, page: 0, refresh: true, more: false);
  }

  void retry(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (state.busy) return;
    if (state.retryMore) {
      _startRequest(section, page: state.nextPage, refresh: false, more: true);
    } else {
      _startRequest(section, page: 0, refresh: state.items.isNotEmpty, more: false);
    }
  }

  void loadMore(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (state.busy || !state.hasMore) return;
    state.emptyPages = 0;
    _startRequest(
      section,
      page: state.nextPage,
      refresh: false,
      more: true,
      query: section == StreamDiscoverySection.search ? state.query : null,
    );
  }

  void clearSearchIfBlank(String text) {
    if (text.trim().isNotEmpty) return;
    const section = StreamDiscoverySection.search;
    _invalidateInFlight(sections[section]!);
    setState(() => sections[section] = SectionState()
      ..visited = true
      ..filters = sections[section]!.filters);
  }

  Widget dateControls(StreamDiscoverySection section, SectionState state) {
    final week = section == StreamDiscoverySection.calendar;
    final anchor = state.anchor ?? state.requestedAt ?? DateTime.now();
    final start = DiscoveryWeek.monday(anchor);
    final q = (anchor.month - 1) ~/ 3;
    void select(DateTime? date) {
      state.anchor = date;
      if (week && (selectedCalendarDayIndex ?? -1) >= 0) selectedCalendarDayIndex = null;
      _startRequest(section, page: 0, refresh: false, more: false, reset: true);
    }
    return Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
      TextButton(
        onPressed: week && state.week?.canPrevious == false ? null :
            () => select(week ? DateTime(start.year, start.month, start.day - 7)
            : DateTime(anchor.year, q * 3 - 2)),
        child: Text(week ? '上一周' : '上一季'),
      ),
      Text(week ? (state.anchor == null ? '本周' :
          '${start.year}/${start.month}/${start.day} 起 · 仅已知分集，缺失日期未知')
          : '${anchor.year} 年第${q + 1}季'),
      if (state.anchor != null) ...[
        TextButton(
          onPressed: () {
            final next = week ? DateTime(start.year, start.month, start.day + 7)
                : DateTime(anchor.year, q * 3 + 4);
            final now = DateTime.now();
            select((week ? !next.isBefore(DiscoveryWeek.monday(now)) :
                next.year == now.year && next.month + 2 >= now.month) ? null : next);
          },
          child: Text(week ? '下一周' : '下一季'),
        ),
        TextButton(onPressed: () => select(null), child: Text(week ? '本周' : '本季')),
      ]
    ]);
  }

  Future<void> chooseFilters() async {
    final state = sections[StreamDiscoverySection.search]!;
    final filters = await showDialog<DiscoveryIndexFilters>(
      context: context,
      builder: (_) => DiscoveryFilterDialog(initial: state.filters),
    );
    if (!mounted || filters == null) return;
    sections[StreamDiscoverySection.search]!.filters = filters.tagGroups.isEmpty &&
        (filters.platform ?? '').isEmpty && filters.minScore == null &&
        filters.from == null && filters.sort == 'default' ? null : filters;
    submitSearch();
  }

  Widget rankedCard(StreamDiscoverySection section, BangumiSubjectCandidate item, Widget card) {
    final rank = item.discoveryRank;
    if (rank == null || section != StreamDiscoverySection.popular) return card;
    return Stack(fit: StackFit.expand, children: [
      card,
      Positioned(left: 6, top: 6, child: IgnorePointer(child: Material(
        borderRadius: BorderRadius.circular(6),
        child: Padding(padding: const EdgeInsets.all(4), child: Text('#$rank')),
      ))),
    ]);
  }

  Widget rankingControls(SectionState state) => Wrap(spacing: 8, children: [
    for (final entry in const {'default': '热度', 'rank': '页内排名', 'score': '页内评分'}.entries)
      ChoiceChip(
        showCheckmark: false,
        label: Text(entry.value),
        selected: (state.filters?.sort ?? 'default') == entry.key,
        onSelected: (selected) {
          if (!selected) return;
          state.filters = entry.key == 'default' ? null : (
            sort: entry.key, from: null, until: null, tagGroups: const <List<String>>[],
            minScore: null, platform: null,
          );
          _startRequest(StreamDiscoverySection.popular, page: 0, refresh: false, more: false, reset: true);
        },
      ),
  ]);

  void submitSearch() {
    final query = searchController.text.trim();
    _startRequest(
      StreamDiscoverySection.search,
      page: 0,
      refresh: false,
      more: false,
      query: query,
      reset: true,
    );
  }

  void toggleFavorite(BangumiSubjectCandidate subject) {
    final callback = widget.onToggleFavorite;
    if (callback == null) return;
    setState(() {
      if (!favoriteIds.add(subject.id)) favoriteIds.remove(subject.id);
    });
    callback(subject);
  }
}
