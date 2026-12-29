import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../command_palette_overlay.dart';
import '../../shell/shell_command_palette_helper.dart';
import '../../vela_micro_widgets.dart';
import '../history/history_sections.dart';
import 'search_result_projection.dart';

/// A single, in-memory navigation return. Never persist query or source IDs.
/// The shell may restore this only within the originating profile/binding.
typedef WorkspaceSearchLocation = ({
  String query,
  SearchGroup group,
  SearchActionId? selection,
  double scrollPx,
  String focus,
  SearchReturnPoint? point,
  OnlineSearchResponse? online,
});

class WorkspaceSearchPage extends StatefulWidget {
  const WorkspaceSearchPage({
    super.key,
    required this.actions,
    required this.entries,
    required this.version,
    required this.isCurrent,
    required this.onClose,
    this.history,
    this.restore,
  });

  final ShellSearchActions actions;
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
  final _input = FocusNode();
  final _list = FocusNode();
  final _scroll = ScrollController(keepScrollOffset: false);
  late final TextEditingController _editor;
  late String _query;
  late SearchGroup _group;
  late List<SearchResult> _all;
  late List<SearchResult> _rows;
  final _counts = <SearchGroup, int>{};
  SearchActionId? _selection;
  int _generation = 0;
  int _actionEpoch = 0;
  Completer<void>? _abort;
  OnlineSearchResponse? _online;
  String? _message;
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
    final location = widget.restore;
    _query = location?.query ?? '';
    _group = location?.group ?? SearchGroup.all;
    _online = location?.online;
    _generation = _online?.generation ?? 0;
    _selection = location?.selection;
    _editor = TextEditingController(text: _query)..addListener(_edit);
    _project();
    if (location != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_current || _query != location.query) return;
        _jump(location.scrollPx);
        if (location.focus == 'row' && _rows.isNotEmpty) _list.requestFocus();
      });
    }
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
      query: _query, group: _group, selection: _selection,
      scrollPx: point?.scrollPx ?? _offset,
      focus: point?.focus ?? (_list.hasFocus ? 'row' : 'input'),
      point: point, online: _online,
    );
    _invalidate(widget.actions);
    return location;
  }

  @override
  void dispose() {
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
      _invalidate(oldWidget.actions);
      if (changedHost) {
        _editor.removeListener(_edit);
        _editor.clear();
        _editor.addListener(_edit);
        _query = '';
        _selection = null;
        _group = SearchGroup.all;
        _composing = false;
      }
      _project();
    }
  }

  void _cancelAction(ShellSearchActions actions) {
    _actionEpoch++;
    _busy = false;
    actions.cancel();
  }

  void _invalidate(ShellSearchActions actions) {
    _cancelAction(actions);
    _generation++;
    _abort?.complete();
    _abort = null;
    _online = null;
    _message = null;
  }

  void _project() {
    _all = projectSearchResults(
      query: _query, entries: widget.entries, history: widget.history,
      generation: _generation, online: _online,
    );
    _counts.clear();
    for (final row in _all) {
      _counts[row.group] = (_counts[row.group] ?? 0) + 1;
    }
    _filter();
  }

  void _filter() {
    _rows = _group == SearchGroup.all ? _all :
        _all.where((r) => r.group == _group).toList(growable: false);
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
        if (_query.isEmpty) _group = SearchGroup.all;
      }
      _project();
    });
  }

  void _changeGroup(SearchGroup group) {
    if (!_current || _composing || _busy || group == _group) return;
    _jump(0);
    setState(() {
      _cancelAction(widget.actions);
      _selection = null;
      _group = group;
      _filter();
    });
    focusSearch();
  }

  Future<void> _searchOnline() async {
    final query = _query.trim();
    if (!_current || _composing || query.isEmpty || _busy) return;
    _invalidate(widget.actions);
    final abort = _abort = Completer<void>();
    final generation = _generation;
    _jump(0);
    setState(() {
      _group = SearchGroup.online;
      _selection = null;
      _project();
    });
    focusSearch();
    OnlineSearchResponse? response;
    String? message;
    try {
      final items = await Future.any<List<BangumiSubjectCandidate>>([
        widget.actions.controller.searchBangumiAnime(query, abortTrigger: abort.future),
        abort.future.then((_) => const <BangumiSubjectCandidate>[]),
      ]).timeout(const Duration(seconds: 15));
      response = (query: query, generation: generation, items: List.unmodifiable(items));
    } on TimeoutException {
      message = '在线搜索超时，请重试';
    } catch (_) {
      message = '在线搜索失败，请重试';
    }
    if (!mounted || _abort != abort) return;
    if (message != null) abort.complete();
    setState(() {
      _abort = null;
      if (!_current) return;
      _online = response;
      _project();
      _message = message ?? (_all.any((r) => r.subject != null) ? null : '没有匹配的在线番剧');
    });
  }

  Future<void> _activate(SearchResult row) async {
    if (!_current || _busy || _composing || row.disabledReason != null ||
        !_rows.contains(row)) {
      return;
    }
    final epoch = ++_actionEpoch;
    bool valid() => _current && epoch == _actionEpoch;
    setState(() {
      _selection = row.id;
      _busy = true;
    });
    try {
      await widget.actions.activate(
        row, visible: _rows, isCurrent: valid, composing: _composing,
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
    widget.onClose();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (_composing) return KeyEventResult.skipRemainingHandlers;
    if (!_current || event.synthesized) return KeyEventResult.handled;
    final key = event.logicalKey;
    final down = event is KeyDownEvent;
    if (key == LogicalKeyboardKey.escape) {
      if (down) _close();
    } else if (key == LogicalKeyboardKey.keyK && HardwareKeyboard.instance.isControlPressed) {
      if (down) focusSearch();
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
          final submit = canAct && _query.trim().isNotEmpty && _abort == null
              ? _searchOnline : null;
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
                          fontSize: 24, fontWeight: FontWeight.w700)),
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
                        IconButton(tooltip: '清空搜索', icon: const Icon(Icons.clear_rounded),
                          color: t.iconSecondaryColor, onPressed: _composing ? null : () {
                            _editor.clear();
                            focusSearch();
                          }),
                      const SizedBox(width: 6),
                      if (compact)
                        IconButton(tooltip: '在线搜索', icon: const Icon(Icons.travel_explore),
                            color: t.accentTextColor, onPressed: submit)
                      else
                        FilledButton.icon(
                          style: FilledButton.styleFrom(backgroundColor: t.actionAccentColor,
                              foregroundColor: t.onActionAccentColor),
                          onPressed: submit,
                          icon: const Icon(Icons.travel_explore, size: 17),
                          label: const Text('在线搜索'),
                        ),
                      IconButton(tooltip: '返回', icon: const Icon(Icons.close_rounded),
                          color: t.iconSecondaryColor, onPressed: _composing ? null : _close),
                    ]),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(vertical: compact ? 8 : 14),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(children: [
                      for (final group in SearchGroup.values) _chip(t, group, canAct),
                    ]),
                  ),
                ),
                Expanded(child: Container(
                  decoration: t.glassRimDecoration(VelaVisualTokensFlutterX.cardRadius),
                  padding: const EdgeInsets.all(8),
                  child: Column(children: [
                    if (_abort != null || _busy)
                      LinearProgressIndicator(color: t.accentTextColor, minHeight: 2,
                          semanticsLabel: _busy ? '正在打开' : '正在搜索在线番剧'),
                    if (_message != null && _rows.isNotEmpty && _group == SearchGroup.online)
                      Text(_message!, style: TextStyle(color: t.textSecondaryColor)),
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

  Widget _chip(VelaVisualTokens t, SearchGroup group, bool enabled) {
    final selected = _group == group;
    final count = group == SearchGroup.all
        ? _all.length : (_counts[group] ?? 0);
    final select = enabled ? () => _changeGroup(group) : null;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: VelaFocusableButton(
        selected: selected,
        onActivate: select,
        child: Material(
          color: selected ? t.accentSelectedBgColor : t.controlFillColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          child: InkWell(
            canRequestFocus: false,
            excludeFromSemantics: true,
            onTap: select,
            hoverColor: t.accentHoverBgColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              child: Row(children: [
                Text(group.label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                    color: selected ? t.accentTextColor : t.textPrimaryColor)),
                const SizedBox(width: 5),
                Text('$count', style: TextStyle(fontSize: 11, color: t.textSecondaryColor)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _results(VelaVisualTokens t, bool enabled) {
    if (_rows.isEmpty) {
      final online = _group == SearchGroup.online;
      final info = online && _abort != null ? '正在搜索在线番剧'
          : online && _message != null ? _message!
          : online ? '输入番剧名后，点击在线搜索'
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
            return PaletteSearchRow(
              key: ValueKey(row.id),
              row: row,
              selected: row.id == _selection,
              focused: _list.hasFocus,
              onOpen: !enabled || row.disabledReason != null
                  ? null : () => unawaited(_activate(row)),
            );
          },
        ),
      ),
    );
  }
}
