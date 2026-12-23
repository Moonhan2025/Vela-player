import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../quality/network_settings.dart';
import '../../../media/stream_cover_cache.dart';
import '../../../media/bangumi_search_client.dart' show mergeSearchResults;
import '../stream_discovery_binding.dart' show DiscoverySeriesMembers;
import 'models.dart';
import 'view.dart';

class SectionState {
  bool visited = false;
  List<BangumiSubjectCandidate> items = <BangumiSubjectCandidate>[];
  List<StreamDiscoveryCalendarDay> calendarDays =
      <StreamDiscoveryCalendarDay>[];
  int nextPage = 0;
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
  int? selectedCalendarDayIndex;
  bool calendarSortByScore = false;

  final _network = VelaNetworkSettingsStore.instance;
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
      if (!entry.value.visited || entry.key == StreamDiscoverySection.favorites) {
        continue;
      }
      _invalidateInFlight(entry.value);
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
    if (!_sameIds(oldWidget.favoriteIds, widget.favoriteIds)) {
      favoriteIds
        ..clear()
        ..addAll(widget.favoriteIds);
    }
  }

  static bool _sameIds(Set<int> a, Set<int> b) =>
      a.length == b.length && a.every(b.contains);

  @override
  void dispose() {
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
    if (section == StreamDiscoverySection.search) state.query = normalizedQuery;
    if (reset) {
      state.clearSeries();
      state.items = <BangumiSubjectCandidate>[];
      state.calendarDays = <StreamDiscoveryCalendarDay>[];
      state.nextPage = 0;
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
      result = await loader(request);
    } catch (_) {
      result = const StreamDiscoveryPageResult(
        items: <BangumiSubjectCandidate>[],
        status: StreamDiscoveryPageStatus.failed,
      );
    }
    if (!mounted ||
        state.requestId != id ||
        (request.section != StreamDiscoverySection.favorites &&
            revision != _revision)) {
      return;
    }
    state.abort = null;
    state.offline = result.offline;
    state.outage = result.offline ? result.message : null;
    final more = request.page > 0;
    final hasPayload =
        result.items.isNotEmpty || result.calendarDays.isNotEmpty;
    state.loading = false;
    state.refreshing = false;
    state.loadingMore = false;
    if (result.status == StreamDiscoveryPageStatus.complete ||
        result.status == StreamDiscoveryPageStatus.partial) {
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
    if (section == StreamDiscoverySection.search) {
      final query = state.query.trim().isEmpty
          ? searchController.text.trim()
          : state.query.trim();
      if (query.isEmpty) return;
      _startRequest(section, page: 0, refresh: true, more: false, query: query);
    } else {
      _startRequest(section, page: 0, refresh: true, more: false);
    }
  }

  void retry(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (state.busy) return;
    if (section == StreamDiscoverySection.search) {
      final query = state.query.trim().isEmpty
          ? searchController.text.trim()
          : state.query.trim();
      if (query.isEmpty) return;
      if (state.retryMore && state.items.isNotEmpty) {
        _startRequest(
          section,
          page: state.nextPage,
          refresh: false,
          more: true,
          query: query,
        );
      } else {
        _startRequest(
          section,
          page: 0,
          refresh: state.items.isNotEmpty,
          more: false,
          query: query,
          reset: state.items.isEmpty,
        );
      }
      return;
    }
    if (state.retryMore &&
        (state.items.isNotEmpty || state.calendarDays.isNotEmpty)) {
      _startRequest(section, page: state.nextPage, refresh: false, more: true);
    } else if (state.items.isEmpty && state.calendarDays.isEmpty) {
      _startRequest(section, page: 0, refresh: false, more: false, reset: true);
    } else {
      _startRequest(section, page: 0, refresh: true, more: false);
    }
  }

  void loadMore(StreamDiscoverySection section) {
    final state = sections[section]!;
    if (state.busy || !state.hasMore) return;
    if (section == StreamDiscoverySection.search &&
        state.query.trim().isEmpty) {
      return;
    }
    _startRequest(
      section,
      page: state.nextPage,
      refresh: false,
      more: true,
      query: section == StreamDiscoverySection.search ? state.query : null,
    );
  }

  void submitSearch() {
    final query = searchController.text.trim();
    if (query.isEmpty) return;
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
