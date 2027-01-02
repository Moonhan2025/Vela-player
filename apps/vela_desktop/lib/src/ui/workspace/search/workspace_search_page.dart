import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../appearance_tokens_ext.dart';
import '../../command_palette_overlay.dart';
import '../../search_shortcut_binding.dart';
import '../../shell/shell_command_palette_helper.dart';
import '../history/history_sections.dart';
import '../offline_metadata_notice.dart';
import '../stream_discovery/models.dart';
import '../stream_discovery/requests.dart' show SectionState;
import '../workspace_models.dart';
import 'search_catalog.dart';
import 'search_result_projection.dart';
import 'search_scope_bar.dart';

/// A single, in-memory navigation return. Never persist query or source IDs.
/// The shell may restore this only within the originating profile/binding.
typedef WorkspaceSearchLocation = ({
  String query,
  SearchGroup group,
  SearchActionId? selection,
  double scrollPx,
  String focus,
  SearchReturnPoint? point,
  SectionState catalog,
  int originRevision,
  SeriesScope scope,
  bool submitSources,
});

WorkspaceSearchLocation discoveryIndexLocation(String query, DiscoveryIndexFilters? filters,
    {bool submitSources = false}) => (
  submitSources: submitSources, scope: submitSources ? SeriesScope.sources : SeriesScope.catalog,
  originRevision: VelaNetworkSettingsStore.instance.bangumiScopeRevision,
  query: query, group: SearchGroup.series, selection: null, scrollPx: 0,
  focus: 'input', point: null, catalog: SectionState()..filters = filters,
);

class WorkspaceSearchPage extends StatefulWidget {
  const WorkspaceSearchPage({
    super.key,
    required this.actions,
    required this.entries,
    required this.version,
    required this.isCurrent,
    required this.onClose,
    this.history,
    this.library = const [],
    this.restore,
  });

  final ShellSearchActions actions;
  final Iterable<WorkspaceSeriesCardModel> library;
  final List<CommandPaletteEntry> entries;
  final List<HistorySection>? history;

  /// Value identity of the current binding, catalog, activity and projection.
  /// Check against the live host as well, including the interval before build.
  final Object version;
  final bool Function() isCurrent;
  final VoidCallback onClose;
  final WorkspaceSearchLocation? restore;

  @override
  WorkspaceSearchPageState createState() => WorkspaceSearchPageState();
}

class WorkspaceSearchPageState extends State<WorkspaceSearchPage> {
  final _network = VelaNetworkSettingsStore.instance;
  final _input = FocusNode();
  final _list = FocusNode();
  final _terms = HistorySearchTerms();
  final _scroll = ScrollController(keepScrollOffset: false);
  late final TextEditingController _editor;
  late String _query;
  late SearchGroup _group;
  late SectionState _catalog;
  late SeriesScope _scope;
  late List<SearchResult> _rows;
  final _counts = <SearchGroup, int>{};
  SearchActionId? _selection;
  int _actionEpoch = 0;
  String? _sourceMessage;
  bool _busy = false;
  bool _dismissed = false;
  bool _left = false;
  bool _composing = false;
  double _extent = 60;
  bool get _current => mounted && !_left && !_dismissed && widget.isCurrent();
  int get _index => _rows.indexWhere((row) => row.id == _selection);
  double get _offset => _scroll.hasClients ? _scroll.offset : 0;

  @override
  void initState() {
    super.initState();
    _network.bangumiChanges.addListener(_originChanged);
    final location = widget.restore;
    final sameOrigin = location?.originRevision == _network.bangumiScopeRevision;
    _query = location?.query ?? '';
    _group = location?.group ?? SearchGroup.all;
    _catalog = location != null && sameOrigin
        ? location.catalog : (SectionState()..filters = location?.catalog.filters);
    _scope = location?.scope ?? SeriesScope.local;
    _selection = sameOrigin ? location?.selection : null;
    _editor = TextEditingController(text: _query)..addListener(_edit);
    _project();
    if (location != null && sameOrigin) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_current || _query != location.query ||
            location.originRevision != _network.bangumiScopeRevision) {
          return;
        }
        _jump(location.scrollPx);
        if (location.submitSources && _actionEpoch == 0) unawaited(_sources());
        if (location.focus == 'row' && _rows.isNotEmpty) _list.requestFocus();
      });
    }
  }

  void _originChanged() {
    if (!mounted || _left || _dismissed) return;
    _invalidate(widget.actions);
    _selection = null;
    _jump(0);
    setState(_project);
  }

  void focusSearch() {
    if (_current && !_composing) _input.requestFocus();
  }

  /// Call synchronously before routing away, also for actions which initiate
  /// navigation before their Future settles. A retiring page cannot cancel
  /// work started by its replacement in the same controller host.
  WorkspaceSearchLocation? leave() {
    if (_left) return null;
    _left = true;
    final point = widget.actions.takeReturnPoint();
    final location = (
      originRevision: _network.bangumiScopeRevision,
      query: _query, group: _group, selection: _selection,
      scrollPx: point?.scrollPx ?? _offset,
      focus: point?.focus ?? (_list.hasFocus ? 'row' : 'input'),
      point: point, catalog: _catalog, scope: _scope, submitSources: false,
    );
    _invalidate(widget.actions, clear: false);
    return location;
  }

  @override
  void dispose() {
    _network.bangumiChanges.removeListener(_originChanged);
    leave();
    _input.dispose();
    _list.dispose();
    _scroll.dispose();
    _editor.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(WorkspaceSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_left) return;
    final changedHost = oldWidget.actions != widget.actions;
    if (changedHost || oldWidget.version != widget.version) {
      _terms.clear();
      _invalidate(oldWidget.actions);
      if (changedHost) {
        _editor.removeListener(_edit);
        _editor.clear();
        _editor.addListener(_edit);
        _query = '';
        _selection = null;
        _group = SearchGroup.all;
        _catalog = SectionState();
        _scope = SeriesScope.local;
        _composing = false;
      }
      _project();
    } else if (widget.history != oldWidget.history || widget.entries != oldWidget.entries) {
      _project();
    }
  }

  void _cancelAction(ShellSearchActions actions) {
    _actionEpoch++;
    _busy = false;
    actions.cancel();
  }

  bool get _catalogMode => _group == SearchGroup.series && _scope == SeriesScope.catalog;

  void _invalidate(ShellSearchActions actions, {bool clear = true}) {
    if (_left || _dismissed) _terms.clear();
    _catalog.revoke(clear: clear);
    _cancelAction(actions);
    _sourceMessage = null;
  }

  OfflineSession? _session;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _session = OfflineMetadataScope.of(context)?.session;
    if (!_left && _query.isNotEmpty) _project();
  }

  List<SearchResult> _localAliases() {
    final session = _session;
    final query = _query.trim();
    if (session == null || query.isEmpty || _composing ||
        VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl) {
      return const [];
    }
    // The existing offline host exposes the verified index as non-playable
    // catalogue references. Never turn arbitrary media IDs into subjects.
    final matches = <BangumiSubjectCandidate>[];
    for (final item in session.search(query)) {
      if (item.providerId != 'bangumi-data' || item.locator.isNotEmpty ||
          item.kind != MediaSourceKind.communityExtension) {
        continue;
      }
      final id = int.tryParse(item.id);
      if (id != null && id > 0 && item.displayTitle.trim().isNotEmpty) {
        matches.add(BangumiSubjectCandidate(id: id, name: item.displayTitle, nameCn: ''));
      }
    }
    return projectSearchResults(query: query, group: SearchGroup.online,
        online: (query: query, generation: 0, items: matches));
  }

  void _project() {
    final aliases = _localAliases();
    final raw = projectSearchResults(
      query: _query, entries: widget.entries, history: widget.history,
      generation: _catalog.requestId, historyTerms: _terms,
      filteredIndex: _catalog.filters != null || _catalogMode,
      online: _catalog.items.isEmpty ? null : (
        query: _catalog.query, generation: _catalog.requestId, items: _catalog.items,
      ),
    );
    final includeAliases = _catalog.filters == null && _catalog.nextPage == 0 &&
        _catalog.items.isEmpty;
    final series = seriesSearchRows(
      includeAliases ? [...raw, ...aliases] : raw, widget.library, localOnly: false,
    );
    final all = comprehensiveSearchRows(raw, series, _query);
    _counts.clear();
    for (final row in raw) {
      _counts[row.group] = (_counts[row.group] ?? 0) + 1;
    }
    _rows = switch (_group) {
      SearchGroup.all => all,
      SearchGroup.series => _catalogMode ? series : [
        ...seriesSearchRows(raw, widget.library, localOnly: true),
        if (_scope == SeriesScope.local) ...aliases,
      ],
      _ => raw.where((r) => r.group == _group).toList(growable: false),
    };
    _counts[SearchGroup.all] = all.length;
    _counts[SearchGroup.series] = _group == SearchGroup.series ? _rows.length : series.length;
    if (_index < 0) _selection = _rows.firstOrNull?.id;
  }

  void _jump(double px) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (!position.hasContentDimensions) return;
    _scroll.jumpTo(px.clamp(0.0, position.maxScrollExtent).toDouble());
  }

  void _edit() {
    if (_left || _dismissed) return;
    final value = _editor.value;
    final composing = value.composing.isValid && !value.composing.isCollapsed;
    if (composing == _composing && value.text == _query) return;
    _jump(0);
    setState(() {
      _composing = composing;
      _invalidate(widget.actions);
      _selection = null;
      if (!composing) {
        _query = value.text;
        if (_query.isEmpty && _group != SearchGroup.series) _group = SearchGroup.all;
      }
      _project();
    });
  }

  void _changeGroup(SearchGroup group, [SeriesScope scope = SeriesScope.local]) {
    if (!_current || _composing || _busy || (group == _group && scope == _scope)) return;
    _jump(0);
    setState(() {
      _invalidate(widget.actions, clear: false);
      _selection = null;
      _group = group;
      _scope = scope;
      _project();
    });
    focusSearch();
  }

  Future<void> _filters() async {
    if (!_current || _composing || _busy) return;
    final epoch = _actionEpoch;
    final filters = await showDialog<DiscoveryIndexFilters>(
      context: context, builder: (_) => DiscoveryFilterDialog(initial: _catalog.filters),
    );
    if (!_current || epoch != _actionEpoch || filters == null) return;
    _invalidate(widget.actions);
    _catalog.filters = filters.tagGroups.isEmpty && filters.from == null &&
        filters.until == null && filters.minScore == null && (filters.platform ?? '').isEmpty &&
        filters.sort == 'default' ? null : filters;
    await _searchOnline();
  }

  Future<void> _searchOnline({bool more = false, bool refresh = false}) async {
    final query = _query.trim();
    if (!_current || _composing || _busy || _catalog.busy ||
        query.isEmpty && (!_catalogMode || widget.actions.loadSearch == null)) {
      return;
    }
    _cancelAction(widget.actions);
    _sourceMessage = null;
    if (!more) {
      _jump(0);
      _selection = null;
    }
    _group = SearchGroup.series;
    _scope = SeriesScope.catalog;
    focusSearch();
    await _catalog.submitIndex(
      keyword: query, more: more, refresh: refresh,
      loader: widget.actions.loadCatalog,
      current: () => _current && _catalogMode,
      publish: () => setState(_project),
    );
  }

  Future<void> _sources([String? title]) async {
    final query = title ?? _query.trim();
    final search = widget.actions.searchSources;
    if (!_current || _composing || _busy || query.isEmpty || search == null) return;
    // A row's change-source chooser must leave filters, selection and scroll intact.
    if (title == null) _changeGroup(SearchGroup.series, SeriesScope.sources);
    final epoch = ++_actionEpoch;
    bool owns() => _current && epoch == _actionEpoch;
    setState(() { _busy = true; _sourceMessage = null; });
    try {
      await search(query, owns);
    } catch (_) {
      if (owns()) _sourceMessage = '播放来源不可用，请检查已启用的来源后重试';
    } finally {
      if (owns()) setState(() => _busy = false);
    }
  }

  Future<void> _activate(SearchResult row) async {
    final parent = _rows.where((r) => r == row || r.alternatives.contains(row)).firstOrNull;
    if (!_current || _busy || _composing || row.disabledReason != null || parent == null) {
      return;
    }
    final epoch = ++_actionEpoch;
    bool valid() => _current && epoch == _actionEpoch;
    setState(() {
      _selection = parent.id;
      _busy = true;
    });
    try {
      await widget.actions.activate(
        row, visible: [parent, ...parent.alternatives], isCurrent: valid, composing: _composing,
        scrollPx: _offset, focus: _input.hasFocus ? 'input' : 'row',
      );
    } finally {
      if (mounted && !_left && epoch == _actionEpoch) {
        setState(() => _busy = false);
      }
    }
  }

  void _move(int step) {
    if (_busy || _rows.isEmpty) return;
    final i = (_index + step) % _rows.length;
    setState(() => _selection = _rows[i].id);
    if (!_scroll.hasClients) return;
    final top = _extent * i;
    final height = _scroll.position.viewportDimension;
    if (top < _offset) {
      _jump(top);
    } else if (top + _extent > _offset + height) {
      _jump(top + _extent - height);
    }
  }

  void _close() {
    if (!_current || _composing) return;
    _dismissed = true;
    _invalidate(widget.actions, clear: false);
    widget.onClose();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (_composing) return KeyEventResult.skipRemainingHandlers;
    if (!_current || event.synthesized) return KeyEventResult.handled;
    final shortcut = SearchShortcutScope.read(context).handle(event, editor: _editor.value,
        inputFocused: _input.hasFocus, active: true, focusSearch: focusSearch);
    if (shortcut != null) return shortcut;
    final key = event.logicalKey;
    final down = event is KeyDownEvent;
    if (key == LogicalKeyboardKey.escape) {
      if (down) _close();
    } else if (!_input.hasFocus && !_list.hasFocus) {
      return KeyEventResult.ignored;
    } else if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      _move(key == LogicalKeyboardKey.arrowDown ? 1 : -1);
    } else if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter ||
        (key == LogicalKeyboardKey.space && _list.hasFocus)) {
      final index = _index;
      if (down && index >= 0) unawaited(_activate(_rows[index]));
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    _extent = math.max(60.0, (scaler.scale(14) + scaler.scale(12)) * 1.35 + 18);
    return FocusScope(
      onKeyEvent: _key,
      child: CommandPaletteOverlay.embedded(
        controller: _editor,
        focus: _input,
        hintText: '搜索番剧、观看记录、片源或设置',
        onClose: _close,
        layout: (input) => LayoutBuilder(builder: (context, box) {
          final compact = box.maxWidth < 540 || box.maxHeight < 380;
          final canAct = !_busy && !_composing;
          final sourceMode = _group == SearchGroup.series && _scope == SeriesScope.sources;
          final direct = widget.actions.searchSources != null && _query.trim().isNotEmpty &&
              canAct ? () => _sources() : null;
          final label = sourceMode ? '搜索播放来源' : '在线搜索';
          final submit = sourceMode ? direct : canAct && !_catalog.busy &&
              (_query.trim().isNotEmpty || _catalogMode && widget.actions.loadSearch != null)
              ? () => _searchOnline() : null;
          final caption = _catalog.localCaption;
          final info = caption == null ? _catalog.notice :
              [caption, ?_catalog.notice].join(' · ');
          final notice = _sourceMessage ?? (_catalogMode ? info :
              sourceMode && widget.actions.searchSources == null
                  ? '请前往发现页的番剧索引搜索播放来源' : null);
          return Padding(
            padding: EdgeInsets.all(compact ? 10 : 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!compact)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: Row(children: [
                      Text('搜索', style: TextStyle(color: t.textPrimaryColor,
                          fontSize: 18, fontWeight: FontWeight.w700)),
                      const Spacer(),
                      Flexible(flex: 3, child: Text('↑ ↓ 选择    Enter 打开    Esc 返回',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: t.textMutedColor, fontSize: 12))),
                    ]),
                  ),
                DecoratedBox(
                  decoration: t.glassRimDecoration(VelaVisualTokensFlutterX.cardRadius),
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Row(children: [
                      Expanded(child: input),
                      if (_query.isNotEmpty)
                        SearchIconAction('清空搜索', Icons.clear_rounded,
                          color: t.iconSecondaryColor, onPressed: _composing ? null : () {
                            _editor.clear();
                            focusSearch();
                          }),
                      const SizedBox(width: 6),
                      if (compact)
                        SearchIconAction(label, Icons.travel_explore,
                            color: t.accentTextColor, onPressed: submit)
                      else
                        FilledButton.icon(
                          style: FilledButton.styleFrom(backgroundColor: t.actionAccentColor,
                              foregroundColor: t.onActionAccentColor),
                          onPressed: submit,
                          icon: const Icon(Icons.travel_explore, size: 17),
                          label: Text(label),
                        ),
                      SearchReturnButton(
                          color: t.iconSecondaryColor, onPressed: _composing ? null : _close),
                    ]),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(vertical: compact ? 8 : 14),
                  child: SearchScopeBar(
                    group: _group, scope: _scope, counts: _counts, enabled: canAct,
                    section: _catalog, onGroup: (group) => _changeGroup(group),
                    onScope: (scope) => _changeGroup(SearchGroup.series, scope),
                    onFilters: widget.actions.loadSearch == null ? null : _filters,
                    onSources: direct,
                    onMore: () => _searchOnline(more: true),
                    onRetry: () => _searchOnline(more: _catalog.retryMore, refresh: true),
                    onCancel: () => setState(() {
                      _catalog.retryMore = _catalog.loadingMore;
                      _catalog.revoke();
                      _catalog.notice = '已取消在线搜索';
                      _project();
                    }),
                  ),
                ),
                Expanded(child: Container(
                  decoration: t.glassRimDecoration(VelaVisualTokensFlutterX.cardRadius),
                  padding: const EdgeInsets.all(8),
                  child: Column(children: [
                    if (_catalog.busy || _busy)
                      LinearProgressIndicator(color: t.accentTextColor, minHeight: 2,
                          semanticsLabel: _busy ? '正在打开' : '正在搜索在线番剧'),
                    if (notice != null && (_rows.isNotEmpty || sourceMode && _sourceMessage == null))
                      Text(notice, maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: t.textSecondaryColor)),
                    Expanded(child: _results(t, canAct)),
                  ]),
                )),
              ],
            ),
          );
        }),
      ),
    );
  }

  Widget _results(VelaVisualTokens t, bool enabled) {
    if (_rows.isEmpty) {
      final info = _catalogMode && _catalog.busy ? '正在搜索在线番剧'
          : _catalogMode && _catalog.notice != null ? _catalog.notice!
          : _sourceMessage != null ? _sourceMessage!
          : _catalogMode && _catalog.nextPage > 0 ? '没有匹配的在线番剧'
          : _catalogMode ? '输入番剧名后，点击在线搜索'
          : _query.isEmpty ? '这里还没有可用的结果' : '没有匹配的结果，试试其他关键词';
      return Center(child: Semantics(liveRegion: true, child: Text(info,
          textAlign: TextAlign.center, style: TextStyle(color: t.textSecondaryColor))));
    }
    return Focus(
      focusNode: _list,
      onFocusChange: (_) {
        if (mounted && !_left) setState(() {});
      },
      child: Scrollbar(
        controller: _scroll,
        child: ListView.builder(
          controller: _scroll,
          padding: EdgeInsets.zero,
          itemExtent: _extent,
          itemCount: _rows.length,
          itemBuilder: (context, index) {
            final row = _rows[index];
            final primary = PaletteSearchRow(
              key: ValueKey(row.id),
              row: row,
              selected: row.id == _selection,
              focused: _list.hasFocus,
              onOpen: !enabled || row.disabledReason != null
                  ? null : () => unawaited(_activate(row)),
            );
            if (row.alternatives.isEmpty) return primary;
            return Row(children: [
              Expanded(child: primary),
              for (final action in row.alternatives)
                SearchIconAction(
                  action.subject == null ? '查看详情' : '在线资料',
                  action.subject == null ? Icons.info_outline : Icons.travel_explore,
                  onPressed: enabled ? () => _activate(action) : null,
                ),
              if (widget.actions.searchSources != null)
                SearchIconAction('换源', Icons.swap_horiz,
                    onPressed: enabled ? () => _sources(row.title) : null),
            ]);
          },
        ),
      ),
    );
  }
}
