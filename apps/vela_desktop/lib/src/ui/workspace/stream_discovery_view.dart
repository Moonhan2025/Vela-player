import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../vela_loading_indicator.dart';
import '../vela_micro_widgets.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../../media/stream_cover_cache.dart';
import 'stream_cover_image.dart';

enum StreamDiscoverySection {
  currentSeason('当季'),
  calendar('时间表'),
  popular('热门'),
  favorites('追番/收藏'),
  search('在线搜索');

  const StreamDiscoverySection(this.label);
  final String label;
}

enum StreamDiscoveryPageStatus { complete, partial, failed, cancelled }

class StreamDiscoveryPageRequest {
  const StreamDiscoveryPageRequest({
    required this.section,
    required this.page,
    required this.pageSize,
    required this.query,
    required this.refresh,
    required this.abortTrigger,
  });

  final StreamDiscoverySection section;
  final int page;
  final int pageSize;
  final String query;
  final bool refresh;
  final Future<void> abortTrigger;

  int get offset => page * pageSize;
}

class StreamDiscoveryCalendarDay {
  const StreamDiscoveryCalendarDay({
    required this.label,
    required this.items,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final List<BangumiSubjectCandidate> items;
}

class StreamDiscoveryPageResult {
  const StreamDiscoveryPageResult({
    required this.items,
    required this.status,
    this.hasMore = false,
    this.stale = false,
    this.offline = false,
    this.calendarDays = const <StreamDiscoveryCalendarDay>[],
    this.message,
  });

  final List<BangumiSubjectCandidate> items;
  final StreamDiscoveryPageStatus status;
  final bool hasMore;
  final bool stale;
  final bool offline;
  final List<StreamDiscoveryCalendarDay> calendarDays;
  final String? message;
}

typedef StreamDiscoveryPageLoader = Future<StreamDiscoveryPageResult> Function(
  StreamDiscoveryPageRequest request,
);

class StreamDiscoveryView extends StatefulWidget {
  const StreamDiscoveryView({
    super.key,
    required this.onOpenSubject,
    required this.onManageSources,
    this.onBack,
    this.loadCurrentSeason,
    this.loadCalendar,
    this.loadPopular,
    this.loadFavorites,
    this.loadSearch,
    this.favoriteIds = const <int>{},
    this.onToggleFavorite,
    this.hasConfiguredSources = false,
    this.initialSection = StreamDiscoverySection.currentSeason,
    this.initialSearchQuery,
    this.pageSize = 20,
  });

  final ValueChanged<BangumiSubjectCandidate> onOpenSubject;
  final VoidCallback onManageSources;
  final VoidCallback? onBack;
  final StreamDiscoveryPageLoader? loadCurrentSeason;
  final StreamDiscoveryPageLoader? loadCalendar;
  final StreamDiscoveryPageLoader? loadPopular;
  final StreamDiscoveryPageLoader? loadFavorites;
  final StreamDiscoveryPageLoader? loadSearch;
  final Set<int> favoriteIds;
  final ValueChanged<BangumiSubjectCandidate>? onToggleFavorite;
  final bool hasConfiguredSources;
  final StreamDiscoverySection initialSection;
  final String? initialSearchQuery;
  final int pageSize;

  @override
  State<StreamDiscoveryView> createState() => _StreamDiscoveryViewState();
}

class _SectionState {
  bool visited = false;
  List<BangumiSubjectCandidate> items = <BangumiSubjectCandidate>[];
  List<StreamDiscoveryCalendarDay> calendarDays = <StreamDiscoveryCalendarDay>[];
  int nextPage = 0;
  bool hasMore = false;
  bool loading = false;
  bool refreshing = false;
  bool loadingMore = false;
  bool stale = false;
  bool offline = false;
  bool partial = false;
  String? notice;
  bool errorIsCancelled = false;
  bool retryMore = false;
  int requestId = 0;
  Completer<void>? abort;
  String query = '';

  bool get busy => loading || refreshing || loadingMore;
}

class _StreamDiscoveryViewState extends State<StreamDiscoveryView> {
  late StreamDiscoverySection _active;
  final Map<StreamDiscoverySection, _SectionState> _sections = {
    for (final section in StreamDiscoverySection.values) section: _SectionState(),
  };
  late final TextEditingController _searchController;
  final Set<int> _favoriteIds = <int>{};
  int? _selectedCalendarDayIndex;
  bool _calendarSortByScore = false;

  int get _pageSize => widget.pageSize < 1 ? 20 : widget.pageSize;

  @override
  void initState() {
    super.initState();
    _active = widget.initialSection;
    _searchController = TextEditingController(text: widget.initialSearchQuery ?? '');
    _favoriteIds.addAll(widget.favoriteIds);
    final state = _sections[_active]!;
    state.visited = true;
    if (_active != StreamDiscoverySection.search) {
      _startRequest(
        _active,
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
      _favoriteIds
        ..clear()
        ..addAll(widget.favoriteIds);
    }
  }

  static bool _sameIds(Set<int> a, Set<int> b) =>
      a.length == b.length && a.every(b.contains);

  @override
  void dispose() {
    for (final state in _sections.values) {
      final abort = state.abort;
      state.abort = null;
      if (abort != null && !abort.isCompleted) abort.complete();
      state.requestId++;
    }
    _searchController.dispose();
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

  void _selectSection(StreamDiscoverySection section) {
    if (_active == section) return;
    setState(() => _active = section);
    final state = _sections[section]!;
    if (!state.visited) {
      state.visited = true;
      if (section != StreamDiscoverySection.search) {
        _startRequest(section, page: 0, refresh: false, more: false);
      }
    }
  }

  void _invalidateInFlight(_SectionState state) {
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
    final state = _sections[section]!;
    final loader = _loaderFor(section);
    _invalidateInFlight(state);
    final normalizedQuery = (query ?? state.query).trim();
    if (section == StreamDiscoverySection.search) state.query = normalizedQuery;
    if (reset) {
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
    _SectionState state,
    StreamDiscoveryPageLoader loader,
    StreamDiscoveryPageRequest request,
    int id,
  ) async {
    StreamDiscoveryPageResult result;
    try {
      result = await loader(request);
    } catch (_) {
      result = const StreamDiscoveryPageResult(
        items: <BangumiSubjectCandidate>[],
        status: StreamDiscoveryPageStatus.failed,
      );
    }
    if (!mounted || state.requestId != id) return;
    state.abort = null;
    final more = request.page > 0;
    final hasPayload = result.items.isNotEmpty || result.calendarDays.isNotEmpty;
    state.loading = false;
    state.refreshing = false;
    state.loadingMore = false;
    if (result.status == StreamDiscoveryPageStatus.complete ||
        result.status == StreamDiscoveryPageStatus.partial) {
      if (more) {
        state.items = <BangumiSubjectCandidate>[...state.items, ...result.items];
        state.calendarDays = <StreamDiscoveryCalendarDay>[
          ...state.calendarDays,
          ...result.calendarDays,
        ];
      } else {
        state.items = List<BangumiSubjectCandidate>.unmodifiable(result.items);
        state.calendarDays =
            List<StreamDiscoveryCalendarDay>.unmodifiable(result.calendarDays);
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
      state.calendarDays =
          List<StreamDiscoveryCalendarDay>.unmodifiable(result.calendarDays);
      state.nextPage = request.page + 1;
      state.hasMore = result.hasMore;
      state.stale = true;
      state.offline = result.offline;
      state.partial = false;
      state.notice = result.message ??
          (result.status == StreamDiscoveryPageStatus.cancelled
              ? '已取消加载'
              : '加载失败，显示缓存内容');
      state.errorIsCancelled =
          result.status == StreamDiscoveryPageStatus.cancelled;
      state.retryMore = false;
    } else {
      state.notice = result.message ??
          (result.status == StreamDiscoveryPageStatus.cancelled
              ? '已取消加载'
              : '加载失败，请重试');
      state.errorIsCancelled =
          result.status == StreamDiscoveryPageStatus.cancelled;
      state.retryMore = more;
    }
    setState(() {});
  }

  void _cancel(StreamDiscoverySection section) {
    final state = _sections[section]!;
    if (!state.busy) return;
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

  void _refresh(StreamDiscoverySection section) {
    final state = _sections[section]!;
    if (section == StreamDiscoverySection.search) {
      final query = state.query.trim().isEmpty
          ? _searchController.text.trim()
          : state.query.trim();
      if (query.isEmpty) return;
      _startRequest(
        section,
        page: 0,
        refresh: true,
        more: false,
        query: query,
      );
    } else {
      _startRequest(section, page: 0, refresh: true, more: false);
    }
  }

  void _retry(StreamDiscoverySection section) {
    final state = _sections[section]!;
    if (state.busy) return;
    if (section == StreamDiscoverySection.search) {
      final query = state.query.trim().isEmpty
          ? _searchController.text.trim()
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
    if (state.retryMore && (state.items.isNotEmpty || state.calendarDays.isNotEmpty)) {
      _startRequest(section, page: state.nextPage, refresh: false, more: true);
    } else if (state.items.isEmpty && state.calendarDays.isEmpty) {
      _startRequest(section, page: 0, refresh: false, more: false, reset: true);
    } else {
      _startRequest(section, page: 0, refresh: true, more: false);
    }
  }

  void _loadMore(StreamDiscoverySection section) {
    final state = _sections[section]!;
    if (state.busy || !state.hasMore) return;
    if (section == StreamDiscoverySection.search && state.query.trim().isEmpty) {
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

  void _submitSearch() {
    final query = _searchController.text.trim();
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

  void _toggleFavorite(BangumiSubjectCandidate subject) {
    final callback = widget.onToggleFavorite;
    if (callback == null) return;
    setState(() {
      if (!_favoriteIds.add(subject.id)) _favoriteIds.remove(subject.id);
    });
    callback(subject);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 600;
    final horizontalPad = width >= 1600 ? 36.0 : (compact ? 16.0 : 28.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildHeader(tokens, compact: compact, horizontalPad: horizontalPad),
        if (!widget.hasConfiguredSources)
          _buildNoSourcesBanner(tokens, horizontalPad),
        _buildTabBar(tokens, horizontalPad),
        const SizedBox(height: 4),
        Expanded(
          child: IndexedStack(
            index: _active.index,
            children: <Widget>[
              for (final section in StreamDiscoverySection.values)
                _buildSection(section, tokens, horizontalPad),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(
    VelaVisualTokens tokens, {
    required bool compact,
    required double horizontalPad,
  }) {
    final onBack = widget.onBack;
    final backButton = onBack == null
        ? null
        : VelaFocusableButton(
            key: const ValueKey<String>('stream-discovery-back'),
            label: '返回',
            onActivate: onBack,
            child: ExcludeSemantics(
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onBack,
                  child: Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: tokens.insetSurfaceColor,
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      border: Border.all(color: tokens.hairlineBorderColor),
                    ),
                    child: const Icon(
                      Icons.arrow_back_rounded,
                      size: 19,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ),
            ),
          );
    final manageButton = OutlinedButton.icon(
      key: const ValueKey<String>('stream-discovery-manage-sources'),
      style: OutlinedButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: 0.04),
        foregroundColor: Colors.white70,
        side: BorderSide(color: tokens.hairlineBorderColor),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: const StadiumBorder(),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      ),
      onPressed: widget.onManageSources,
      icon: const Icon(Icons.add_rounded, size: 16, color: Colors.white70),
      label: const Text('添加播放来源'),
    );
    final titleBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: const <Widget>[
        Text(
          '发现',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        SizedBox(height: 3),
        Text(
          '按需浏览当季、日历与热门，搜索并收藏作品',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white54,
            fontSize: VelaTypographyTokens.label,
            height: 1.35,
          ),
        ),
      ],
    );
    if (compact) {
      return Padding(
        padding: EdgeInsets.fromLTRB(horizontalPad, 12, horizontalPad, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (backButton != null) ...<Widget>[
                  backButton,
                  const SizedBox(width: 10),
                ],
                Expanded(child: titleBlock),
              ],
            ),
            const SizedBox(height: 10),
            manageButton,
          ],
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 20, horizontalPad, 12),
      child: Row(
        children: <Widget>[
          if (backButton != null) ...<Widget>[
            backButton,
            const SizedBox(width: 12),
          ],
          Expanded(child: titleBlock),
          const SizedBox(width: 12),
          manageButton,
        ],
      ),
    );
  }

  Widget _buildNoSourcesBanner(VelaVisualTokens tokens, double horizontalPad) {
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 10),
      child: Container(
        key: const ValueKey<String>('stream-discovery-no-sources-banner'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: tokens.accentColor.withValues(alpha: 0.10),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.accentColor.withValues(alpha: 0.32)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.info_outline_rounded,
              size: 16,
              color: tokens.accentSoftColor,
            ),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '尚未配置播放来源。仍可浏览发现、在线搜索、查看作品与收藏；添加来源后即可播放本地或远程媒体。',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: VelaTypographyTokens.label,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTabBar(VelaVisualTokens tokens, double horizontalPad) {
    final values = StreamDiscoverySection.values;
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPad, 0, horizontalPad, 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            for (var i = 0; i < values.length; i++) ...<Widget>[
              _SectionTabButton(
                section: values[i],
                selected: _active == values[i],
                tokens: tokens,
                onTap: () => _selectSection(values[i]),
              ),
              if (i != values.length - 1) const SizedBox(width: 8),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSection(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
    double horizontalPad,
  ) {
    final state = _sections[section]!;
    if (!state.visited) return const SizedBox.shrink();
    if (section == StreamDiscoverySection.search) {
      return _buildSearchPage(tokens, horizontalPad);
    }
    return _buildStandardPage(section, state, tokens, horizontalPad);
  }

  Widget _buildStandardPage(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens,
    double horizontalPad,
  ) {
    final children = <Widget>[
      _buildToolbar(section, state, tokens),
    ];
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    if (state.stale || state.offline) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildStaleBanner(section, state, tokens),
      ));
    }
    if (state.partial) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildInfoBanner(
          key: ValueKey<String>('stream-discovery-partial-${section.name}'),
          tokens: tokens,
          icon: Icons.incomplete_circle_outlined,
          color: const Color(0xFFFFCA58),
          text: '结果不完整，可重试或继续加载',
        ),
      ));
    }
    if (state.notice != null) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildNoticeBanner(section, state, tokens),
      ));
    }
    if (state.loading && !hasPayload) {
      children.add(_buildLoadingBlock(section, tokens));
    } else if (!hasPayload && !state.busy && state.notice == null) {
      children.add(_buildEmptyState(section, tokens));
    } else if (hasPayload) {
      if (state.busy) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _buildInlineLoading(),
        ));
      }
      if (section == StreamDiscoverySection.calendar) {
        children.addAll(_buildCalendarContent(section, state, tokens));
      } else {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 12),
          child: _buildSubjectGrid(section, state.items, tokens),
        ));
      }
      if (state.hasMore && !state.busy) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Center(
            child: OutlinedButton.icon(
              key: ValueKey<String>('stream-discovery-more-${section.name}'),
              style: _compactButtonStyle(tokens),
              onPressed: () => _loadMore(section),
              icon: const Icon(Icons.expand_more_rounded, size: 17),
              label: const Text('加载更多'),
            ),
          ),
        ));
      } else if (!state.hasMore && !state.busy) {
        children.add(const Padding(
          padding: EdgeInsets.only(top: 16),
          child: Center(
            child: Text(
              '已加载全部',
              style: TextStyle(
                color: Colors.white38,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
        ));
      }
    }
    return SingleChildScrollView(
      key: ValueKey<String>('stream-discovery-scroll-${section.name}'),
      padding: EdgeInsets.fromLTRB(horizontalPad, 6, horizontalPad, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _buildToolbar(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens, {
    String? title,
  }) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(
          title ?? _sectionTitle(section),
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (state.busy)
          OutlinedButton.icon(
            key: ValueKey<String>('stream-discovery-cancel-${section.name}'),
            style: _compactButtonStyle(tokens),
            onPressed: () => _cancel(section),
            icon: const Icon(Icons.stop_circle_outlined, size: 15),
            label: const Text('取消'),
          ),
        OutlinedButton.icon(
          key: ValueKey<String>('stream-discovery-refresh-${section.name}'),
          style: _compactButtonStyle(tokens),
          onPressed: () => _refresh(section),
          icon: const Icon(Icons.refresh_rounded, size: 15),
          label: const Text('刷新'),
        ),
      ],
    );
  }

  ButtonStyle _compactButtonStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: Colors.white,
        side: BorderSide(color: tokens.hairlineBorderColor),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      );

  Widget _buildStaleBanner(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens,
  ) {
    final String text;
    if (state.offline && state.stale) {
      text = '离线中 · 显示已过期的缓存内容';
    } else if (state.offline) {
      text = '离线中 · 显示缓存内容';
    } else {
      text = '缓存已过期 · 仍可查看，可点击刷新';
    }
    return _buildInfoBanner(
      key: ValueKey<String>('stream-discovery-stale-${section.name}'),
      tokens: tokens,
      icon: state.offline ? Icons.wifi_off_rounded : Icons.history_toggle_off_rounded,
      color: const Color(0xFFFFCA58),
      text: text,
    );
  }

  Widget _buildInfoBanner({
    required Key key,
    required VelaVisualTokens tokens,
    required IconData icon,
    required Color color,
    required String text,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoticeBanner(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens,
  ) {
    final cancelled = state.errorIsCancelled;
    final color = cancelled ? const Color(0xFFFFCA58) : const Color(0xFFFF6B6B);
    return Container(
      key: ValueKey<String>('stream-discovery-error-${section.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            cancelled ? Icons.info_outline_rounded : Icons.error_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              state.notice ?? '',
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            key: ValueKey<String>('stream-discovery-retry-${section.name}'),
            style: _compactButtonStyle(tokens),
            onPressed: state.busy ? null : () => _retry(section),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingBlock(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
  ) {
    return Padding(
      key: ValueKey<String>('stream-discovery-loading-${section.name}'),
      padding: const EdgeInsets.symmetric(vertical: 44),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: const <Widget>[
          VelaLoadingIndicator(size: 28),
          SizedBox(height: 12),
          Text(
            '加载中…',
            style: TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInlineLoading() => Row(
        children: const <Widget>[
          SizedBox(
            width: 16,
            height: 16,
            child: VelaLoadingIndicator(size: 16),
          ),
          SizedBox(width: 8),
          Text(
            '正在更新…',
            style: TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ],
      );

  Widget _buildEmptyState(
    StreamDiscoverySection section,
    VelaVisualTokens tokens,
  ) {
    final message = switch (section) {
      StreamDiscoverySection.currentSeason => '本季暂无内容',
      StreamDiscoverySection.calendar => '日历暂无内容',
      StreamDiscoverySection.popular => '暂无热门内容',
      StreamDiscoverySection.favorites => '还没有追番或收藏',
      StreamDiscoverySection.search => '没有找到相关作品，试试中文、日文或别名',
    };
    return Padding(
      key: ValueKey<String>('stream-discovery-empty-${section.name}'),
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(_emptyIcon(section), size: 34, color: Colors.white24),
          const SizedBox(height: 10),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.body,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchPrompt() => Padding(
        padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: const <Widget>[
            Icon(Icons.travel_explore_rounded, size: 34, color: Colors.white24),
            SizedBox(height: 10),
            Text(
              '输入关键词开始在线搜索',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ],
        ),
      );

  List<Widget> _buildCalendarContent(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens,
  ) {
    if (state.calendarDays.isEmpty) {
      if (state.items.isEmpty) return const <Widget>[];
      return <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: _buildSubjectGrid(section, state.items, tokens),
        ),
      ];
    }
    final days = state.calendarDays;
    final now = DateTime.now();
    final todayIdx = (now.weekday - 1).clamp(0, days.length - 1);
    final activeIdx = (_selectedCalendarDayIndex ?? todayIdx).clamp(
      0,
      days.length - 1,
    );
    final activeDay = days[activeIdx];
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final seasonName = switch (quarter) {
      1 => '冬季',
      2 => '春季',
      3 => '夏季',
      _ => '秋季',
    };
    final sortedItems = List<BangumiSubjectCandidate>.of(activeDay.items);
    if (_calendarSortByScore) {
      sortedItems.sort((a, b) {
        final scoreCmp = (b.score ?? -1.0).compareTo(a.score ?? -1.0);
        if (scoreCmp != 0) return scoreCmp;
        final epCmp = (b.episodeCount ?? 0).compareTo(a.episodeCount ?? 0);
        if (epCmp != 0) return epCmp;
        return a.id.compareTo(b.id);
      });
    }

    return <Widget>[
      const SizedBox(height: 12),
      Row(
        children: <Widget>[
          Expanded(
            child: Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(
                  '${now.year} 年$seasonName新番时间表',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.accentColor.withValues(alpha: 0.14),
                    borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      '${activeDay.label} · ${activeDay.items.length} 部更新',
                      style: TextStyle(
                        color: tokens.accentColor,
                        fontSize: VelaTypographyTokens.caption,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: tokens.surfaceColor,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Padding(
              padding: const EdgeInsets.all(3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  _CalendarSortPill(
                    key: const ValueKey<String>(
                      'stream-calendar-sort-popular',
                    ),
                    label: '热度优先',
                    selected: !_calendarSortByScore,
                    tokens: tokens,
                    onTap: () => setState(() => _calendarSortByScore = false),
                  ),
                  _CalendarSortPill(
                    key: const ValueKey<String>(
                      'stream-calendar-sort-score',
                    ),
                    label: '评分优先',
                    selected: _calendarSortByScore,
                    tokens: tokens,
                    onTap: () => setState(() => _calendarSortByScore = true),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          for (var i = 0; i < days.length; i++)
            _CalendarDayPill(
              key: ValueKey<String>('stream-calendar-day-$i'),
              label: days[i].label,
              count: days[i].items.length,
              isToday: i == todayIdx,
              selected: i == activeIdx,
              tokens: tokens,
              onTap: () => setState(() => _selectedCalendarDayIndex = i),
            ),
        ],
      ),
      const SizedBox(height: 16),
      if (sortedItems.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 28),
          child: Center(
            child: Text(
              '当天暂无更新',
              style: TextStyle(
                color: Colors.white38,
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ),
        )
      else
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            if (width <= 0) return const SizedBox.shrink();
            final columns = width >= 1040 ? 3 : (width >= 660 ? 2 : 1);
            const gap = 14.0;
            final itemWidth = (width - gap * (columns - 1)) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: <Widget>[
                for (final item in sortedItems)
                  SizedBox(
                    width: itemWidth > 0 ? itemWidth : 0,
                    child: _CalendarHorizontalCard(
                      subject: item,
                      tokens: tokens,
                      isFavorite: _favoriteIds.contains(item.id),
                      onOpen: () => widget.onOpenSubject(item),
                      onToggleFavorite: widget.onToggleFavorite == null
                          ? null
                          : () => _toggleFavorite(item),
                    ),
                  ),
              ],
            );
          },
        ),
    ];
  }

  Widget _buildSubjectGrid(
    StreamDiscoverySection section,
    List<BangumiSubjectCandidate> items,
    VelaVisualTokens tokens,
  ) {
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (width <= 0) return const SizedBox.shrink();
        final columns = width >= 1500
            ? 6
            : width >= 1100
                ? 5
                : width >= 820
                    ? 4
                    : width >= 560
                        ? 3
                        : width >= 360
                            ? 2
                            : 1;
        const gap = 12.0;
        final itemWidth = (width - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: <Widget>[
            for (final item in items)
              SizedBox(
                width: itemWidth > 0 ? itemWidth : 0,
                child: _SubjectCard(
                  section: section,
                  subject: item,
                  tokens: tokens,
                  isFavorite: _favoriteIds.contains(item.id),
                  onOpen: () => widget.onOpenSubject(item),
                  onToggleFavorite: widget.onToggleFavorite == null
                      ? null
                      : () => _toggleFavorite(item),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildSearchPage(VelaVisualTokens tokens, double horizontalPad) {
    const section = StreamDiscoverySection.search;
    final state = _sections[section]!;
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    final children = <Widget>[
      _buildToolbar(section, state, tokens, title: '在线搜索'),
      const SizedBox(height: 12),
      _buildSearchControls(tokens),
    ];
    if (state.query.trim().isNotEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text(
          hasPayload
              ? '搜索“${state.query}” · ${state.items.length} 部作品'
              : '搜索“${state.query}”',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white54,
            fontSize: VelaTypographyTokens.label,
          ),
        ),
      ));
    }
    if (state.stale || state.offline) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildStaleBanner(section, state, tokens),
      ));
    }
    if (state.partial) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildInfoBanner(
          key: const ValueKey<String>('stream-discovery-partial-search'),
          tokens: tokens,
          icon: Icons.incomplete_circle_outlined,
          color: const Color(0xFFFFCA58),
          text: '结果不完整，可重试或继续加载',
        ),
      ));
    }
    if (state.notice != null) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _buildNoticeBanner(section, state, tokens),
      ));
    }
    if (state.loading && !hasPayload) {
      children.add(_buildLoadingBlock(section, tokens));
    } else if (!hasPayload && !state.busy && state.notice == null) {
      if (state.query.trim().isEmpty) {
        children.add(_buildSearchPrompt());
      } else {
        children.add(_buildEmptyState(section, tokens));
      }
    } else if (hasPayload) {
      if (state.busy) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 10),
          child: _buildInlineLoading(),
        ));
      }
      children.add(const SizedBox(height: 12));
      children.addAll(_buildSearchResults(section, state, tokens));
      if (state.hasMore && !state.busy) {
        children.add(Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Center(
            child: OutlinedButton.icon(
              key: const ValueKey<String>('stream-discovery-more-search'),
              style: _compactButtonStyle(tokens),
              onPressed: () => _loadMore(section),
              icon: const Icon(Icons.expand_more_rounded, size: 17),
              label: const Text('加载更多'),
            ),
          ),
        ));
      } else if (!state.hasMore && !state.busy) {
        children.add(const Padding(
          padding: EdgeInsets.only(top: 16),
          child: Center(
            child: Text(
              '已加载全部',
              style: TextStyle(
                color: Colors.white38,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
        ));
      }
    }
    return SingleChildScrollView(
      key: const ValueKey<String>('stream-discovery-scroll-search'),
      padding: EdgeInsets.fromLTRB(horizontalPad, 6, horizontalPad, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _buildSearchControls(VelaVisualTokens tokens) {
    final field = TextField(
      key: const ValueKey<String>('stream-discovery-search-field'),
      controller: _searchController,
      textInputAction: TextInputAction.search,
      onSubmitted: (_) => _submitSearch(),
      cursorColor: tokens.accentColor,
      style: const TextStyle(
        color: Colors.white,
        fontSize: VelaTypographyTokens.body,
      ),
      decoration: InputDecoration(
        hintText: '输入中文、日文或别名，或带第二季、剧场版等关键词',
        hintStyle: const TextStyle(
          color: Colors.white38,
          fontSize: VelaTypographyTokens.label,
        ),
        prefixIcon: const Icon(
          Icons.search_rounded,
          size: 18,
          color: Colors.white54,
        ),
        filled: true,
        fillColor: tokens.insetSurfaceColor,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        enabledBorder: OutlineInputBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(color: tokens.hairlineBorderColor),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(color: tokens.accentColor),
        ),
      ),
    );
    final button = FilledButton.icon(
      key: const ValueKey<String>('stream-discovery-search-submit'),
      style: FilledButton.styleFrom(
        backgroundColor: tokens.accentColor,
        foregroundColor: tokens.onAccentColor,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.body,
          fontWeight: FontWeight.w700,
        ),
      ),
      onPressed: _submitSearch,
      icon: const Icon(Icons.search_rounded, size: 16),
      label: const Text('搜索'),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 520) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              field,
              const SizedBox(height: 8),
              button,
            ],
          );
        }
        return Row(
          children: <Widget>[
            Expanded(child: field),
            const SizedBox(width: 8),
            button,
          ],
        );
      },
    );
  }

  List<Widget> _buildSearchResults(
    StreamDiscoverySection section,
    _SectionState state,
    VelaVisualTokens tokens,
  ) {
    final ranked = _rankSearchResults(state.items, state.query);
    if (!_isBroadQuery(state.query)) {
      return <Widget>[_buildSubjectGrid(section, ranked, tokens)];
    }
    final queryNorm = _normalizeSearchText(_stripQueryHints(state.query));
    final groups =
        <String, ({String label, List<BangumiSubjectCandidate> items})>{};
    final standalone = <BangumiSubjectCandidate>[];
    for (final item in ranked) {
      final family = _familyInfo(item, queryNorm);
      if (family.matches) {
        final existing = groups[family.key];
        if (existing == null) {
          groups[family.key] =
              (label: family.label, items: <BangumiSubjectCandidate>[item]);
        } else {
          existing.items.add(item);
        }
      } else {
        standalone.add(item);
      }
    }
    final children = <Widget>[];
    for (final group in groups.values) {
      children.add(Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          '系列入口 · ${group.label}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
      ));
      children.add(_buildSubjectGrid(section, group.items, tokens));
      children.add(const SizedBox(height: 14));
    }
    if (standalone.isNotEmpty) {
      children.add(const Padding(
        padding: EdgeInsets.only(bottom: 8),
        child: Text(
          '独立作品',
          style: TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
      ));
      children.add(_buildSubjectGrid(section, standalone, tokens));
    }
    return children;
  }

  List<BangumiSubjectCandidate> _rankSearchResults(
    List<BangumiSubjectCandidate> items,
    String query,
  ) {
    final hints = _SearchHints.fromQuery(query);
    final indexed =
        <({int index, BangumiSubjectCandidate item, int score})>[];
    for (var i = 0; i < items.length; i++) {
      indexed.add((
        index: i,
        item: items[i],
        score: _scoreSearchCandidate(items[i], hints),
      ));
    }
    indexed.sort((a, b) {
      final score = b.score.compareTo(a.score);
      return score != 0 ? score : a.index.compareTo(b.index);
    });
    return <BangumiSubjectCandidate>[for (final entry in indexed) entry.item];
  }

  int _scoreSearchCandidate(
    BangumiSubjectCandidate candidate,
    _SearchHints hints,
  ) {
    final fields = <String>[
      candidate.nameCn,
      candidate.name,
      ...candidate.aliases,
    ];
    var best = 0;
    void consider(String field, {required bool primary}) {
      final normalized = _normalizeSearchText(field);
      if (normalized.isEmpty) return;
      if (normalized == hints.base ||
          (hints.full.isNotEmpty && normalized == hints.full)) {
        final value = primary ? 100 : 95;
        if (best < value) best = value;
      } else if (normalized.startsWith(hints.base) ||
          (hints.full.isNotEmpty && normalized.startsWith(hints.full))) {
        final value = primary ? 90 : 80;
        if (best < value) best = value;
      } else if (normalized.contains(hints.base) ||
          (hints.full.isNotEmpty && normalized.contains(hints.full))) {
        final value = primary ? 70 : 60;
        if (best < value) best = value;
      }
    }
    consider(candidate.nameCn, primary: true);
    consider(candidate.name, primary: true);
    for (final alias in candidate.aliases) {
      consider(alias, primary: false);
    }
    if (hints.season != null) {
      final seasons = <int>{
        for (final field in fields) ?_extractSeasonHint(field),
      };
      if (seasons.contains(hints.season)) {
        best += 50;
      } else if (seasons.isNotEmpty) {
        best -= 20;
      }
    }
    if (hints.movie) {
      final hasMovie = fields.any(_containsMovieMarker);
      if (hasMovie) best += 50;
    }
    return best;
  }
}

class _SectionTabButton extends StatelessWidget {
  const _SectionTabButton({
    required this.section,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final StreamDiscoverySection section;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return VelaFocusableButton(
      key: ValueKey<String>('stream-discovery-tab-${section.name}'),
      label: section.label,
      selected: selected,
      onActivate: onTap,
      child: ExcludeSemantics(
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: AnimatedContainer(
              duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
              decoration: BoxDecoration(
                color: selected
                    ? tokens.accentColor.withValues(alpha: 0.20)
                    : tokens.insetSurfaceColor,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: selected
                      ? tokens.accentColor.withValues(alpha: 0.72)
                      : tokens.hairlineBorderColor,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    _sectionIcon(section),
                    size: 15,
                    color: selected ? tokens.accentSoftColor : Colors.white54,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    section.label,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      color: selected ? Colors.white : Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SubjectCard extends StatefulWidget {
  const _SubjectCard({
    required this.section,
    required this.subject,
    required this.tokens,
    required this.isFavorite,
    required this.onOpen,
    required this.onToggleFavorite,
  });

  final StreamDiscoverySection section;
  final BangumiSubjectCandidate subject;
  final VelaVisualTokens tokens;
  final bool isFavorite;
  final VoidCallback onOpen;
  final VoidCallback? onToggleFavorite;

  @override
  State<_SubjectCard> createState() => _SubjectCardState();
}

class _SubjectCardState extends State<_SubjectCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final tokens = widget.tokens;
    final isFavorite = widget.isFavorite;
    final onToggleFavorite = widget.onToggleFavorite;
    final nameCn = subject.nameCn.trim();
    final name = subject.name.trim();
    final title = nameCn.isNotEmpty ? nameCn : (name.isNotEmpty ? name : '未命名作品');
    final favoriteButton = onToggleFavorite == null
        ? null
        : AnimatedOpacity(
            duration: tokens.effectiveDuration(
              const Duration(milliseconds: 140),
            ),
            opacity: isFavorite || _hovered ? 1.0 : 0.0,
            alwaysIncludeSemantics: true,
            child: VelaFocusableButton(
              key: ValueKey<String>(
                'stream-discovery-favorite-${widget.section.name}-${subject.id}',
              ),
              label: isFavorite ? '取消收藏 $title' : '收藏 $title',
              onActivate: onToggleFavorite,
              child: ExcludeSemantics(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onToggleFavorite,
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: isFavorite
                            ? tokens.accentColor.withValues(alpha: 0.90)
                            : const Color(0xA60D0F14),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isFavorite
                              ? tokens.accentColor
                              : Colors.white.withValues(alpha: 0.18),
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        isFavorite
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                        size: 16,
                        color: isFavorite
                            ? tokens.onAccentColor
                            : Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
    const posterRadius = BorderRadius.all(Radius.circular(14));
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          AnimatedContainer(
            duration: tokens.effectiveDuration(
              const Duration(milliseconds: 140),
            ),
            decoration: BoxDecoration(
              borderRadius: posterRadius,
              border: Border.all(
                color: _hovered
                    ? tokens.accentColor.withValues(alpha: 0.48)
                    : Colors.transparent,
                width: 1.2,
              ),
            ),
            child: ClipRRect(
              borderRadius: posterRadius,
              child: AspectRatio(
                aspectRatio: 3 / 4,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    VelaFocusableButton(
                      key: ValueKey<String>(
                        'stream-discovery-subject-${widget.section.name}-${subject.id}',
                      ),
                      label: '查看作品：$title',
                      onActivate: widget.onOpen,
                      child: ExcludeSemantics(
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onOpen,
                            child: _SubjectCover(coverUrl: subject.coverUrl),
                          ),
                        ),
                      ),
                    ),
                    if (favoriteButton != null)
                      Positioned(
                        right: 8,
                        top: 8,
                        child: favoriteButton,
                      ),
                  ],
                ),
              ),
            ),
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onOpen,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 8, 2, 0),
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                    height: 1.25,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SubjectCover extends StatelessWidget {
  const _SubjectCover({required this.coverUrl});

  final String? coverUrl;

  @override
  Widget build(BuildContext context) {
    const placeholder = ColoredBox(
      color: Color(0xFF1B1D23),
      child: Center(
        child: Icon(Icons.movie_outlined, color: Colors.white24, size: 28),
      ),
    );
    final url = streamDiscoveryCoverUrl(coverUrl);
    if (url.isEmpty) return placeholder;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 160.0;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final cacheWidth = (width * dpr).round().clamp(400, 720);
        return StreamCoverImage(
          url: url,
          cacheWidth: cacheWidth,
          fit: BoxFit.cover,
          alignment: Alignment.topCenter,
          gaplessPlayback: true,
          placeholder: placeholder,
        );
      },
    );
  }
}


class _CalendarSortPill extends StatelessWidget {
  const _CalendarSortPill({
    super.key,
    required this.label,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(
            const Duration(milliseconds: 140),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          decoration: BoxDecoration(
            color: selected
                ? tokens.accentColor.withValues(alpha: 0.22)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white60,
              fontSize: VelaTypographyTokens.caption,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _CalendarDayPill extends StatefulWidget {
  const _CalendarDayPill({
    super.key,
    required this.label,
    required this.count,
    required this.isToday,
    required this.selected,
    required this.tokens,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool isToday;
  final bool selected;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  State<_CalendarDayPill> createState() => _CalendarDayPillState();
}

class _CalendarDayPillState extends State<_CalendarDayPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = widget.tokens;
    final bg = widget.selected
        ? tokens.accentColor
        : (_hovered
              ? Colors.white.withValues(alpha: 0.08)
              : tokens.surfaceColor);
    final fg = widget.selected
        ? tokens.onAccentColor
        : (widget.isToday ? tokens.accentColor : Colors.white70);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(
            const Duration(milliseconds: 140),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: widget.selected
                  ? tokens.accentColor
                  : (widget.isToday
                        ? tokens.accentColor.withValues(alpha: 0.45)
                        : tokens.hairlineBorderColor),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                widget.label,
                style: TextStyle(
                  color: fg,
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: widget.selected || widget.isToday
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
              ),
              if (widget.isToday) ...<Widget>[
                const SizedBox(width: 4),
                Text(
                  '今天',
                  style: TextStyle(
                    color: widget.selected
                        ? tokens.onAccentColor.withValues(alpha: 0.85)
                        : tokens.accentColor,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(width: 6),
              Text(
                '${widget.count}',
                style: TextStyle(
                  color: widget.selected
                      ? tokens.onAccentColor.withValues(alpha: 0.78)
                      : Colors.white38,
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CalendarHorizontalCard extends StatefulWidget {
  const _CalendarHorizontalCard({
    required this.subject,
    required this.tokens,
    required this.isFavorite,
    required this.onOpen,
    this.onToggleFavorite,
  });

  final BangumiSubjectCandidate subject;
  final VelaVisualTokens tokens;
  final bool isFavorite;
  final VoidCallback onOpen;
  final VoidCallback? onToggleFavorite;

  @override
  State<_CalendarHorizontalCard> createState() =>
      _CalendarHorizontalCardState();
}

class _CalendarHorizontalCardState extends State<_CalendarHorizontalCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final tokens = widget.tokens;
    final title = subject.nameCn.trim().isNotEmpty
        ? subject.nameCn.trim()
        : subject.name.trim();
    final subtitle = subject.nameCn.trim().isNotEmpty &&
            subject.name.trim() != subject.nameCn.trim()
        ? subject.name.trim()
        : null;
    final gradient = CoverGradientSpec.fromTitle(
      title,
      fallbackKey: 'bangumi:${subject.id}',
    );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: ValueKey<String>('stream-calendar-card-${subject.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: widget.onOpen,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(
            const Duration(milliseconds: 140),
          ),
          height: 132,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _hovered
                ? Colors.white.withValues(alpha: 0.06)
                : tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(
              color: _hovered
                  ? tokens.accentColor.withValues(alpha: 0.42)
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: Row(
            children: <Widget>[
              ClipRRect(
                borderRadius: const BorderRadius.all(Radius.circular(12)),
                child: SizedBox(
                  width: 82,
                  height: 112,
                  child: StreamCoverImage(
                    url: subject.coverUrl,
                    placeholder: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: <Color>[
                            Color(gradient.startColorArgb),
                            Color(gradient.endColorArgb),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: VelaTypographyTokens.title,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                    if (subtitle != null) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ],
                    const Spacer(),
                    Row(
                      children: <Widget>[
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: subject.score != null && subject.score! > 0
                                ? const Color(0x26FFCA61)
                                : Colors.white.withValues(alpha: 0.07),
                            borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 3,
                            ),
                            child: Text(
                              subject.score != null && subject.score! > 0
                                  ? '★ ${subject.score!.toStringAsFixed(1)}'
                                  : (subject.episodeCount != null &&
                                          subject.episodeCount! > 0
                                      ? '共 ${subject.episodeCount} 集'
                                      : '当季热播'),
                              style: TextStyle(
                                color: subject.score != null &&
                                        subject.score! > 0
                                    ? const Color(0xFFFFCA61)
                                    : Colors.white70,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const Spacer(),
                        if (widget.onToggleFavorite != null)
                          Tooltip(
                            message: widget.isFavorite ? '取消追番' : '追番',
                            child: InkResponse(
                              radius: 16,
                              onTap: widget.onToggleFavorite,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  widget.isFavorite
                                      ? Icons.bookmark_rounded
                                      : Icons.bookmark_border_rounded,
                                  size: 18,
                                  color: widget.isFavorite
                                      ? tokens.accentColor
                                      : Colors.white54,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _sectionTitle(StreamDiscoverySection section) => switch (section) {
      StreamDiscoverySection.currentSeason => '本季新番',
      StreamDiscoverySection.calendar => '新番时间表',
      StreamDiscoverySection.popular => '热门作品',
      StreamDiscoverySection.favorites => '追番与收藏',
      StreamDiscoverySection.search => '在线搜索',
    };

IconData _sectionIcon(StreamDiscoverySection section) => switch (section) {
      StreamDiscoverySection.currentSeason => Icons.auto_awesome_rounded,
      StreamDiscoverySection.calendar => Icons.calendar_month_rounded,
      StreamDiscoverySection.popular => Icons.local_fire_department_rounded,
      StreamDiscoverySection.favorites => Icons.bookmark_rounded,
      StreamDiscoverySection.search => Icons.search_rounded,
    };

IconData _emptyIcon(StreamDiscoverySection section) => switch (section) {
      StreamDiscoverySection.currentSeason => Icons.auto_awesome_outlined,
      StreamDiscoverySection.calendar => Icons.calendar_today_outlined,
      StreamDiscoverySection.popular => Icons.whatshot_outlined,
      StreamDiscoverySection.favorites => Icons.bookmark_border_rounded,
      StreamDiscoverySection.search => Icons.search_off_rounded,
    };

final class _SearchHints {
  const _SearchHints({
    required this.base,
    required this.full,
    required this.season,
    required this.movie,
  });

  final String base;
  final String full;
  final int? season;
  final bool movie;

  factory _SearchHints.fromQuery(String query) {
    final full = _normalizeSearchText(query);
    final stripped = _stripQueryHints(query);
    return _SearchHints(
      base: stripped.isEmpty ? full : stripped,
      full: full,
      season: _extractSeasonHint(query),
      movie: _containsMovieMarker(query),
    );
  }
}

bool _isBroadQuery(String query) =>
    _normalizeSearchText(query).runes.length <= 4;

final RegExp _movieMarker = RegExp(
  r'剧场版|劇場版|电影|電影|\bmovie\b|\bfilm\b',
  caseSensitive: false,
);

bool _containsMovieMarker(String value) => _movieMarker.hasMatch(value);

String _normalizeSearchText(String input) => input
    .trim()
    .toLowerCase()
    .replaceAll(
      RegExp(
        r'[\s\-_~·・:：,，\.。!！\?？\(\)（）\[\]【】「」『』/／\\|｜]+',
      ),
      '',
    );

String _stripTitleMarkers(String input) {
  var value = input;
  value = value.replaceAll(
    RegExp(r'第\s*[一二三四五六七八九十百零〇0-9]+\s*[季期部]'),
    ' ',
  );
  value = value.replaceAll(
    RegExp(
      r'(?:season\s*\d{1,2}|\bs\d{1,2}\b|\d{1,2}(?:st|nd|rd|th)\s+season)',
      caseSensitive: false,
    ),
    ' ',
  );
  value = value.replaceAll(_movieMarker, ' ');
  value = value.replaceAll(
    RegExp(r'\b(?:ii|iii|iv|v|vi|vii|viii|ix|x)\b', caseSensitive: false),
    ' ',
  );
  return value;
}

String _stripQueryHints(String query) =>
    _normalizeSearchText(_stripTitleMarkers(query));

String _seriesStem(String title) {
  final stripped = _stripTitleMarkers(title).trim();
  final parts = stripped
      .split(RegExp(r'[\/／:：|｜\-–—·・,，\s　]+'))
      .where((part) => part.trim().isNotEmpty)
      .toList();
  if (parts.isEmpty) return title.trim();
  return parts.first.trim();
}

({String key, String label, bool matches}) _familyInfo(
  BangumiSubjectCandidate candidate,
  String queryNorm,
) {
  final titles = <String>[
    if (candidate.name.trim().isNotEmpty) candidate.name.trim(),
    if (candidate.nameCn.trim().isNotEmpty) candidate.nameCn.trim(),
  ];
  for (final title in titles) {
    final stem = _seriesStem(title);
    final norm = _normalizeSearchText(stem);
    if (norm.isNotEmpty && (queryNorm.isEmpty || norm.contains(queryNorm))) {
      return (key: norm, label: stem, matches: true);
    }
  }
  final fallback = titles.isEmpty ? '' : _seriesStem(titles.first);
  return (key: _normalizeSearchText(fallback), label: fallback, matches: false);
}

int? _extractSeasonHint(String input) {
  final chinese = RegExp(r'第\s*([一二三四五六七八九十百零〇0-9]+)\s*[季期部]')
      .firstMatch(input);
  if (chinese != null) {
    final parsed = _parseChineseNumber(chinese.group(1)!);
    if (parsed != null) return parsed;
  }
  final season = RegExp(r'(?:\bseason\s*|\bs)\s*(\d{1,2})\b', caseSensitive: false)
      .firstMatch(input);
  if (season != null) return int.tryParse(season.group(1)!);
  final ordinal = RegExp(r'\b(\d{1,2})(?:st|nd|rd|th)\s+season\b', caseSensitive: false)
      .firstMatch(input);
  if (ordinal != null) return int.tryParse(ordinal.group(1)!);
  final roman = RegExp(r'\b(ii|iii|iv|v|vi|vii|viii|ix|x)\b', caseSensitive: false)
      .firstMatch(input);
  if (roman != null) {
    return const <String, int>{
      'ii': 2,
      'iii': 3,
      'iv': 4,
      'v': 5,
      'vi': 6,
      'vii': 7,
      'viii': 8,
      'ix': 9,
      'x': 10,
    }[roman.group(1)!.toLowerCase()];
  }
  return null;
}

int? _parseChineseNumber(String raw) {
  final digits = int.tryParse(raw);
  if (digits != null) return digits;
  const map = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  if (raw == '十') return 10;
  if (raw.length == 1) return map[raw];
  final tenIndex = raw.indexOf('十');
  if (tenIndex >= 0) {
    final tens =
        tenIndex == 0 ? 1 : (map[raw.substring(0, tenIndex)] ?? 0);
    final ones = tenIndex == raw.length - 1
        ? 0
        : (map[raw.substring(tenIndex + 1)] ?? 0);
    return tens * 10 + ones;
  }
  return null;
}
