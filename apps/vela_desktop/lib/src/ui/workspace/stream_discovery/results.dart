// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SliverConstraints, SliverGridLayout;
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart'
    show BangumiSearchMetadata, SeriesRejectionEvidence;
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_spring_motion.dart';

import '../stream_workspace/navigation.dart';
import 'cards.dart';
import 'feedback.dart';
import 'models.dart';
import 'requests.dart';

abstract class DiscoveryResultsState extends DiscoveryFeedbackState {
  @override
  Iterable<Widget> buildMessages(StreamDiscoverySection section, SectionState state,
      VelaVisualTokens tokens) => [
    if (section == StreamDiscoverySection.currentSeason || section == StreamDiscoverySection.calendar)
      periodStyle(tokens, dateControls(section, state)),
    if (section == StreamDiscoverySection.popular) rankingStyle(tokens, rankingControls(state)),
    ...super.buildMessages(section, state, tokens),
  ];

  @override
  Widget buildEmptyState(StreamDiscoverySection section, VelaVisualTokens tokens) =>
      sections[section]!.hasMore ? buildFooter(section, sections[section]!, tokens)
          : section == StreamDiscoverySection.calendar && sections[section]!.anchor != null
              ? const Center(child: Text('暂无已知分集记录，本周放送情况未知'))
              : super.buildEmptyState(section, tokens);

  int _localRequest = 0;
  List<LibrarySeriesRecord>? _matches;
  String? _localNotice;

  Future<void> _searchLibrary(String query) async {
    final id = ++_localRequest;
    final workspace = context.findAncestorStateOfType<StreamNavigationState>();
    setState(() {
      _matches = null;
      _localNotice = '正在搜索本地番剧库…';
    });
    try {
      final repo = await workspace?.resolveRepo();
      final rows = await repo?.readCatalogSnapshot((view) => view.series());
      if (!mounted || id != _localRequest) return;
      final key = _normalizeSearchText(query);
      final matches = rows
          ?.where(
            (r) => [
              r.displayTitle,
              ?r.originalTitle,
            ].any((name) => _normalizeSearchText(name).contains(key)),
          )
          .toList();
      setState(() {
        _matches = matches;
        _localNotice = matches == null
            ? '本地番剧库暂不可用'
            : matches.isEmpty
            ? '本地番剧库中没有找到匹配作品'
            : '本地番剧库';
      });
    } catch (_) {
      if (mounted && id == _localRequest) {
        setState(() => _localNotice = '本地番剧库暂不可用');
      }
    }
  }

  void _directSearch(String query) {
    if (query.isEmpty) return;
    final workspace = context.findAncestorStateOfType<StreamNavigationState>();
    _searchLibrary(query);
    (widget.onFallbackSearch ?? workspace?.searchSources)?.call(query);
  }

  int? _countRequest;
  Future<int>? _count;
  List<Widget> buildCalendarContent(
    StreamDiscoverySection section,
    SectionState state,
    VelaVisualTokens tokens,
  ) {
    if (state.calendarDays.isEmpty) {
      if (state.items.isEmpty) return const <Widget>[];
      return <Widget>[
        const SizedBox(height: 12),
        buildSubjectGrid(section, state.items, tokens),
      ];
    }
    final days = state.calendarDays;
    final now = state.anchor ?? state.requestedAt ?? DateTime.now();
    final (:todayIdx, :activeIdx) = resolveCalendarDaySelection(
        days, now: now, hasAnchor: state.anchor != null, selected: selectedCalendarDayIndex);
    final activeDay = days[activeIdx];
    final date = state.week?.dateOf(activeDay.weekdayId);
    final stamp = date == null ? '' : '${date.month}/${date.day} · ';
    final status = tokens.statusColors(tokens.accentColor);
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final seasonName = ['冬季', '春季', '夏季', '秋季'][quarter - 1];
    final sortedItems = List<BangumiSubjectCandidate>.of(activeDay.items);
    if (calendarSortByScore) {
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
                  state.anchor == null ? '${now.year} 年$seasonName新番时间表' : '已知放送记录',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: status.bg,
                    borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      '$stamp${activeDay.label} · ${activeDay.items.length} 部更新',
                      style: TextStyle(
                        color: status.fg,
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
                  CalendarSortPill(
                    key: const ValueKey<String>('stream-calendar-sort-popular'),
                    label: '热度优先',
                    selected: !calendarSortByScore,
                    tokens: tokens,
                    onTap: () => setState(() => calendarSortByScore = false),
                  ),
                  CalendarSortPill(
                    key: const ValueKey<String>('stream-calendar-sort-score'),
                    label: '评分优先',
                    selected: calendarSortByScore,
                    tokens: tokens,
                    onTap: () => setState(() => calendarSortByScore = true),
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
            CalendarDayPill(
              key: ValueKey<String>('stream-calendar-day-$i'),
              label: days[i].label,
              count: days[i].items.length,
              isToday: i == todayIdx,
              selected: i == activeIdx,
              tokens: tokens,
              onTap: () => setState(() => selectedCalendarDayIndex = calendarDaySelectionToken(days[i], i)),
            ),
        ],
      ),
      const SizedBox(height: 16),
      if (sortedItems.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 28),
          child: Center(
            child: Text(
              state.anchor == null ? '当天暂无更新' : '当天放送情况未知',
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ),
        )
      else
        buildSubjectGrid(section, sortedItems, tokens, calendar: true),
    ];
  }

  Widget _stagger(int index, BangumiSubjectCandidate item, Widget card) =>
      index < VelaFirstScreenStagger.maxAnimatedIndex
      ? VelaFirstScreenStagger(
          index: index,
          itemKey: (item.id, item.name),
          child: card,
        )
      : card;

  Widget buildSubjectGrid(
    StreamDiscoverySection section,
    List<BangumiSubjectCandidate> items,
    VelaVisualTokens tokens, {
    int offset = 0,
    bool calendar = false,
  }) {
    return SliverGrid.builder(
      gridDelegate: _DiscoveryGridDelegate(
        calendar,
        MediaQuery.textScalerOf(context).scale(VelaTypographyTokens.body),
      ),
      itemCount: items.length,
      itemBuilder: (_, index) {
        final item = items[index];
        final favorite = favoriteIds.contains(item.id);
        void open() => widget.onOpenSubject(item);
        final toggle = item.id <= 0 || widget.onToggleFavorite == null
            ? null
            : () => toggleFavorite(item);
        return _stagger(offset + index, item, themedRankedCard(section, item, tokens,
          calendar
              ? CalendarHorizontalCard(
                  subject: item,
                  tokens: tokens,
                  isFavorite: favorite,
                  onOpen: open,
                  onToggleFavorite: toggle,
                )
              : SubjectCard(
                  section: section,
                  subject: item,
                  tokens: tokens,
                  isFavorite: favorite,
                  onOpen: open,
                  onToggleFavorite: toggle,
                ),
        ));
      },
    );
  }

  Widget buildSearchPage(VelaVisualTokens tokens, double horizontalPad) {
    const section = StreamDiscoverySection.search;
    final state = sections[section]!;
    final hasPayload = state.items.isNotEmpty || state.calendarDays.isNotEmpty;
    final children = <Widget>[
      buildToolbar(section, state, tokens, title: '在线搜索'),
      const SizedBox(height: 12),
      _buildSearchControls(tokens),
      Wrap(
        children: [
          TextButton(onPressed: chooseFilters, child: Text(state.filters == null ? '筛选' : '已筛选 · 页内排序')),
          TextButton.icon(
            style: tokens.workspaceActionStyle,
            onPressed: () => _directSearch(searchController.text.trim()),
            icon: const Icon(Icons.travel_explore),
            label: const Text('直搜播放来源和本地番剧库'),
          ),
          TextButton(
            style: tokens.workspaceActionStyle,
            onPressed: () {
              final query = searchController.text.trim();
              if (query.isNotEmpty) _searchLibrary(query);
            },
            child: const Text('仅搜本地'),
          ),
        ],
      ),
      if (_localNotice != null)
        Text(_localNotice!, style: TextStyle(color: tokens.textSecondaryColor)),
      if (_matches case final matches? when matches.isNotEmpty)
        SliverList.builder(
          itemCount: matches.length,
          itemBuilder: (_, index) {
            final row = matches[index];
            return Material(
              type: MaterialType.transparency,
              child: ListTile(
                textColor: tokens.textPrimaryColor,
                title: Text(row.displayTitle),
                subtitle: Text(row.originalTitle ?? ''),
                onTap: () => widget.onOpenSubject(
                  BangumiSubjectCandidate(
                    id: int.tryParse(row.externalIds['bangumi'] ?? '') ?? 0,
                    name: row.originalTitle ?? row.displayTitle,
                    nameCn: row.displayTitle,
                  ),
                ),
              ),
            );
          },
        ),
    ];
    if (state.query.trim().isNotEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            hasPayload
                ? '搜索“${state.query}” · ${state.items.length} 部作品'
                : '搜索“${state.query}”',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ),
      );
    }
    children.addAll(buildMessages(section, state, tokens));
    if ((!hasPayload || state.offline) &&
        !state.busy &&
        !state.errorIsCancelled &&
        state.query.trim().isNotEmpty) {
      final workspace = context
          .findAncestorStateOfType<StreamNavigationState>();
      if (_countRequest != state.requestId) {
        _countRequest = state.requestId;
        _count = workspace?.fallbackSourceCount();
      }
      children.add(
        FutureBuilder<int>(
          future: _count,
          builder: (_, snapshot) {
            final count = widget.fallbackSourceCount ?? snapshot.data ?? 0;
            if (count == 0) return const SizedBox.shrink();
            return Center(
              child: FilledButton.icon(
                icon: const Icon(Icons.travel_explore),
                onPressed: () =>
                    (widget.onFallbackSearch ?? workspace?.searchSources)?.call(
                      state.query,
                    ),
                label: Text('在已启用的 $count 个播放来源中查找'),
              ),
            );
          },
        ),
      );
    }
    if (state.loading && !hasPayload) {
      children.add(buildLoadingBlock(section, tokens));
    } else if (!hasPayload && !state.busy && state.notice == null) {
      if (state.query.trim().isEmpty && state.nextPage == 0) {
        children.add(buildSearchPrompt(tokens));
      } else {
        children.add(buildEmptyState(section, tokens));
      }
    } else if (hasPayload) {
      if (state.busy) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: buildInlineLoading(tokens),
          ),
        );
      }
      children.add(const SizedBox(height: 12));
      children.addAll(_buildSearchResults(section, state, tokens));
      if (!state.busy) children.add(buildFooter(section, state, tokens));
    }
    return buildScrollPage(section, horizontalPad, children);
  }

  Widget _buildSearchControls(VelaVisualTokens tokens) {
    final field = TextField(
      key: const ValueKey<String>('stream-discovery-search-field'),
      controller: searchController,
      onChanged: (text) {
        clearSearchIfBlank(text);
        if (_localNotice != null) {
          setState(() {
            _localRequest++;
            _matches = null;
            _localNotice = null;
          });
        }
      },
      textInputAction: TextInputAction.search,
      onSubmitted: (_) => submitSearch(),
      cursorColor: tokens.accentColor,
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.body,
      ),
      decoration: InputDecoration(
        hintText: '输入中文、日文或别名，或带第二季、剧场版等关键词',
        hintStyle: TextStyle(
          color: tokens.textMutedColor,
          fontSize: VelaTypographyTokens.label,
        ),
        prefixIcon: Icon(
          Icons.search_rounded,
          size: 18,
          color: tokens.textSecondaryColor,
        ),
        filled: true,
        fillColor: tokens.insetSurfaceColor,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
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
      onPressed: submitSearch,
      icon: const Icon(Icons.search_rounded, size: 16),
      label: const Text('搜索'),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 520) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[field, const SizedBox(height: 8), button],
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
    SectionState state,
    VelaVisualTokens tokens,
  ) {
    if (state.filters != null || state.query.isEmpty) return [buildSubjectGrid(section, state.items, tokens)];
    final ranked = _rankSearchResults(state.items, state.query);
    final broad = _isBroadQuery(state.query);
    if (!broad && state.timeline.isEmpty) {
      return <Widget>[buildSubjectGrid(section, ranked, tokens)];
    }
    final queryNorm = _normalizeSearchText(_stripQueryHints(state.query));
    final labels = broad && !state.rejectedIds.rejectOverflow
        ? _seriesLabels(ranked, queryNorm)
        : <BangumiSubjectCandidate, String>{};
    final timeline = state.timeline;
    final root = state.items
        .where((item) => timeline.containsKey(item.id))
        .firstOrNull;
    if (root != null) {
      final label =
          labels[root] ??
          _seriesStem(root.nameCn.isEmpty ? root.name : root.nameCn);
      for (final item in ranked) {
        if (timeline.containsKey(item.id)) labels[item] = label;
      }
    }
    final groups = <String, List<BangumiSubjectCandidate>>{};
    for (final item in ranked) {
      final label = labels[item];
      if (label == null || state.rejectedIds.contains(item.id)) continue;
      final key = timeline.containsKey(item.id)
          ? 'graph:${root!.id}'
          : 'label:${_normalizeSearchText(label)}';
      groups.putIfAbsent(key, () => []).add(item);
    }
    groups.removeWhere(
      (_, items) => items.map((item) => item.id).toSet().length < 2,
    );
    if (groups.isEmpty) {
      return <Widget>[buildSubjectGrid(section, ranked, tokens)];
    }
    final grouped = groups.values.expand((items) => items).toSet();
    final standalone = ranked.where((item) => !grouped.contains(item)).toList();
    final children = <Widget>[];
    // Keep a direct search hit visible even when a large older timeline arrives.
    final full = _normalizeSearchText(state.query);
    final top = ranked.first;
    final exact =
        timeline.isNotEmpty &&
        [
          top.name,
          top.nameCn,
          ...top.aliases,
        ].any((name) => _normalizeSearchText(name) == full);
    var offset = 0;
    Widget grid(List<BangumiSubjectCandidate> items) {
      final child = buildSubjectGrid(section, items, tokens, offset: offset);
      offset += items.length;
      return child;
    }

    if (exact && standalone.remove(top)) {
      children.add(grid([top]));
      children.add(const SizedBox(height: 14));
    }
    for (final group in groups.values) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            '系列入口 · ${labels[group.first]}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      );
      bool participates(BangumiSubjectCandidate item) =>
          timeline.containsKey(item.id) && !(exact && item.id == top.id);
      final ordered = group.where(participates).toList()
        ..sort((a, b) => timeline[a.id]!.compareTo(timeline[b.id]!));
      var index = 0;
      children.add(
        grid([
          for (final item in group)
            participates(item) ? ordered[index++] : item,
        ]),
      );
      children.add(const SizedBox(height: 14));
    }
    if (standalone.isNotEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            '独立作品',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      );
      children.add(grid(standalone));
    }
    return children;
  }

  List<BangumiSubjectCandidate> _rankSearchResults(
    List<BangumiSubjectCandidate> items,
    String query,
  ) {
    final hints = _SearchHints.fromQuery(query);
    final indexed = <({int index, BangumiSubjectCandidate item, int score})>[];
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
    .replaceAll(RegExp(r'[\s\-_~·・:：,，\.。!！\?？\(\)（）\[\]【】「」『』/／\\|｜]+'), '');

String _stripTitleMarkers(String input) {
  var value = input;
  value = value.replaceAll(RegExp(r'第\s*[一二三四五六七八九十百零〇0-9]+\s*[季期部]'), ' ');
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

final _cjkPrefix = RegExp(r'^[\u3400-\u9fff]{6,}');

String _sharedPrefix(String a, String b) {
  var i = 0;
  while (i < a.length && i < b.length && a.codeUnitAt(i) == b.codeUnitAt(i)) {
    i++;
  }
  return a.substring(0, i);
}

/// Resolve the whole result page before rendering, so that short standalone
/// titles never create their own gateways and card order stays ranked.
Map<BangumiSubjectCandidate, String> _seriesLabels(
  List<BangumiSubjectCandidate> items,
  String queryNorm,
) {
  final labels = <BangumiSubjectCandidate, String>{};
  final tagIds = <String, Set<int>>{};
  final prefixes = <String, String>{};
  final keys = <BangumiSubjectCandidate, String>{};
  final prefixTags = <String, Set<String>>{};
  for (final item in items) {
    final known =
        AnimeAliasCatalog.franchiseLabelFor(item.nameCn) ??
        AnimeAliasCatalog.franchiseLabelFor(item.name);
    if (known != null) {
      labels[item] = known;
      continue;
    }
    for (final tag in item.seriesTags) {
      tagIds.putIfAbsent(tag, () => {}).add(item.id);
    }
  }
  for (final item in items) {
    if (labels.containsKey(item)) continue;
    final tag = item.seriesTags.where((t) => tagIds[t]!.length > 1).firstOrNull;
    if (tag != null) labels[item] = tag;
    for (final title in [item.nameCn, item.name]) {
      final stem = _seriesStem(title);
      final norm = _normalizeSearchText(stem);
      if (norm.isEmpty || !norm.contains(queryNorm)) continue;
      labels[item] ??= stem;
      final prefix = _cjkPrefix.firstMatch(stem)?[0];
      if (prefix != null) {
        final key = prefix.substring(0, 6);
        if (tag != null) {
          prefixTags.putIfAbsent(key, () => {}).add(tag);
          break;
        }
        keys[item] = key;
        prefixes.update(
          key,
          (old) => _sharedPrefix(old, prefix),
          ifAbsent: () => prefix,
        );
      }
      break;
    }
  }
  for (final entry in keys.entries) {
    final tags = prefixTags[entry.value];
    labels[entry.key] = tags != null && tags.length == 1
        ? tags.single
        : prefixes[entry.value]!;
  }
  return labels;
}

int? _extractSeasonHint(String input) {
  final chinese = RegExp(r'第\s*([一二三四五六七八九十百零〇0-9]+)\s*[季期部]')
      .firstMatch(input);
  if (chinese != null) {
    final parsed = _parseChineseNumber(chinese.group(1)!);
    if (parsed != null) return parsed;
  }
  final season = RegExp(
    r'(?:\bseason\s*|\bs)\s*(\d{1,2})\b',
    caseSensitive: false,
  ).firstMatch(input);
  if (season != null) return int.tryParse(season.group(1)!);
  final ordinal = RegExp(
    r'\b(\d{1,2})(?:st|nd|rd|th)\s+season\b',
    caseSensitive: false,
  ).firstMatch(input);
  if (ordinal != null) return int.tryParse(ordinal.group(1)!);
  final roman = RegExp(
    r'\b(ii|iii|iv|v|vi|vii|viii|ix|x)\b',
    caseSensitive: false,
  ).firstMatch(input);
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
    final tens = tenIndex == 0 ? 1 : (map[raw.substring(0, tenIndex)] ?? 0);
    final ones = tenIndex == raw.length - 1
        ? 0
        : (map[raw.substring(tenIndex + 1)] ?? 0);
    return tens * 10 + ones;
  }
  return null;
}

// Compute the geometry without building offscreen cards. Reserve both title
// lines so a long jump never has to estimate or correct the scrollbar extent.
class _DiscoveryGridDelegate extends SliverGridDelegate {
  const _DiscoveryGridDelegate(this.calendar, this.titleSize);
  final bool calendar;
  final double titleSize;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final width = constraints.crossAxisExtent;
    final columns = calendar
        ? (width >= 1040 ? 3 : (width >= 660 ? 2 : 1))
        : switch (width) {
            >= 1500 => 6,
            >= 1100 => 5,
            >= 820 => 4,
            >= 560 => 3,
            >= 360 => 2,
            _ => 1,
          };
    final gap = calendar ? 14.0 : 12.0;
    final posterWidth = (width - gap * (columns - 1)) / columns;
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns,
      crossAxisSpacing: gap,
      mainAxisSpacing: gap,
      mainAxisExtent: calendar ? 132 : posterWidth * 1.5 + 8 + 2 * (titleSize * 1.25).ceil(),
    ).getLayout(constraints);
  }

  @override
  bool shouldRelayout(_DiscoveryGridDelegate oldDelegate) =>
      calendar != oldDelegate.calendar || titleSize != oldDelegate.titleSize;
}
