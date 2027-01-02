import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../media/bangumi/index.dart' show RecentWatchEntry;
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../../motion/vela_spring_motion.dart';
import '../../shell/workspace_shell/workspace_history_and_labels.dart';
import '../../vela_micro_widgets.dart';
import 'history_projection_delta.dart';
import 'history_sections.dart';
import 'history_thumbnail.dart';

/// Full browse stage. [binding] identifies the profile lifetime. Change
/// [revision] for a new projection, including catalog or source changes.
/// Set [active] false behind a drawer or playback if the stage stays mounted.
class WorkspaceHistoryPage extends StatefulWidget {
  const WorkspaceHistoryPage({
    super.key,
    required this.binding,
    required this.revision,
    required this.load,
    required this.lookup,
    this.posterRevision,
    required this.detailsFor,
    required this.onBack,
    this.active = true,
  });

  final Object binding, revision;
  final Future<List<WorkspaceHistoryRow>> Function() load;
  final HistoryCoverLookup lookup;
  final Object? posterRevision;
  final Future<void> Function()? Function(WorkspaceHistoryRow) detailsFor;
  final VoidCallback onBack;
  final bool active;

  @override
  State<WorkspaceHistoryPage> createState() => _HistoryState();
}

typedef _Item = ({HistoryPeriod? heading, WorkspaceHistoryRow row});
typedef _Return = ({
  String rowKey, String intent, String target, String page, double scrollPx, String? focus,
});

class _HistoryState extends State<WorkspaceHistoryPage> with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late final _reveal = AnimationController(vsync: this);
  late final _turns = _reveal.drive(Tween<double>(begin: 0, end: .5));

  void _toggle(String key) {
    final opening = key != _expanded || _reveal.isAnimating && !_reveal.isForwardOrCompleted;
    final instant = _reveal.duration == Duration.zero;
    setState(() {
      if (opening) {
        if (instant) { _reveal.value = 1; }
        else { _reveal.forward(from: key == _expanded ? null : 0); }
        _expanded = key;
      } else if (instant || _reveal.isDismissed) {
        _reveal.value = 0;
        _expanded = null;
      } else {
        // Keep the measured extent until the last frame. A new target or
        // reversal cancels this TickerFuture before it can clear the row.
        _reveal.reverse().then((_) {
          if (mounted && _expanded == key && _reveal.isDismissed) setState(() => _expanded = null);
        });
      }
    });
  }

  final _scroll = ScrollController(keepScrollOffset: false);
  final _back = FocusNode();
  var _anchor = GlobalKey();
  final _projection = HistoryProjectionDelta();
  List<_Item> _items = const [];
  int _generation = 0, _shown = 0, _focusTicket = 0;
  Timer? _midnight, _query, _dispatch;
  PageStorageBucket? _bucket;
  String? _error, _expanded;
  bool _stale = false, _returning = true, _leaving = false;
  ({String key, String intent})? _target, _focused;
  double _height = 0, _heading = 0, _extra = 0;

  Object get _slot => (WorkspaceHistoryPage, widget.binding);
  bool get _ready => widget.active && !_stale && _query == null && _dispatch == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) _load();
  }

  @override
  void didUpdateWidget(WorkspaceHistoryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed = oldWidget.binding != widget.binding;
    if (changed) {
      _items = const [];
      _target = _focused = null;
      _expanded = null;
      _reveal.value = 0;
      _error = null;
    }
    if (changed || oldWidget.active != widget.active || oldWidget.revision != widget.revision) {
      if (changed || !oldWidget.active) _returning = true;
      if (changed || !widget.active) {
        _projection.clear();
        _dispatch?.cancel();
        _dispatch = null;
      }
      widget.active ? _load() : _cancel();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && widget.active) setState(_load);
  }

  void _cancel() {
    _generation++;
    _focusTicket++;
    _midnight?.cancel();
    _query?.cancel();
    _query = null;
  }
  (_Return, double) _mark(int i, String? intent, double top) {
    final row = _items[i].row;
    return (row.actionKey(intent: intent ?? 'viewport',
        target: intent == 'details' ? row.workId ?? row.rowKey : row.rowKey,
        page: 'history', scrollPx: _scroll.offset, focus: intent), top);
  }

  (_Return, double)? _visible() {
    if (_items.isEmpty || !_scroll.hasClients || _height == 0) return null;
    final offset = _scroll.offset, end = offset + _scroll.position.viewportDimension;
    (_Return, double)? first;
    for (var i = 0, y = 4.0; i < _items.length && y < end; i++) {
      final top = y + (_items[i].heading == null ? 0 : _heading);
      y += _extent(i);
      if (y <= offset) continue;
      if (_focused case final f? when f.key == _items[i].row.rowKey && top < end) return _mark(i, f.intent, top);
      if (offset > 0) first ??= _mark(i, null, top);
    }
    return first;
  }

  @override
  void deactivate() {
    if (widget.active && !_leaving && _dispatch == null &&
        _bucket?.readState(context, identifier: _slot) == null) {
      _bucket?.writeState(context, _visible(), identifier: _slot);
    }
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancel();
    _projection.clear();
    _dispatch?.cancel();
    _reveal.dispose();
    _back.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _group(List<HistorySection> groups, DateTime now) {
    _items = [
      for (final group in groups)
        for (final (i, row) in group.rows.indexed)
          (heading: i == 0 ? group.period : null, row: row),
    ];
    _midnight?.cancel();
    _midnight = Timer(DateTime(now.year, now.month, now.day + 1).difference(now),
        () => setState(() {
          final clock = DateTime.now();
          _group(historySections(_items.map((item) => item.row), now: clock), clock);
        }));
  }

  void _load() {
    _cancel();
    _error = null;
    final id = _generation;
    final read = _projection.begin(binding: widget.binding, revision: widget.revision);
    void failed() {
      if (!mounted || id != _generation || _query == null) return;
      setState(() {
        _query!.cancel();
        _query = null;
        _projection.cancel(read);
        _stale = true;
        _error = _items.isEmpty ? '未能读取观看历史' : '刷新失败，正在显示上次记录';
      });
    }

    (_Return, double)? visible;
    _query = Timer(const Duration(seconds: 15), failed);
    unawaited(Future<List<WorkspaceHistoryRow>>.sync(widget.load).then<void>((rows) {
      if (!mounted || id != _generation || _query == null) return;
      final now = DateTime.now();
      final batch = _projection.accept(read, binding: widget.binding,
          revision: widget.revision, rows: rows, now: now);
      if (batch == null) return failed();
      setState(() {
        _query!.cancel();
        _query = null;
        _stale = false;
        if (!_returning) visible = _visible();
        _shown = id;
        _group(batch.sections, now);
      });
      if (_returning || visible != null) _restore(visible);
      _returning = false;
    }, onError: (Object _) => failed()));
  }

  double _extent(int i) => _height + (_items[i].heading == null ? 0 : _heading) +
      (_items[i].row.rowKey == _expanded ? _extra : 0);

  double _top(int i) {
    var top = 4.0;
    for (var j = 0; j < i; j++) { top += _extent(j); }
    return top + (_items[i].heading == null ? 0 : _heading);
  }

  void _restore([(_Return, double)? visible]) {
    final saved = visible ?? _bucket?.readState(context, identifier: _slot);
    if (saved is! (_Return, double)) return;
    _focused = null;
    if (visible == null) _bucket!.writeState(context, null, identifier: _slot);
    final i = _items.indexWhere((e) => e.row.rowKey == saved.$1.rowKey);
    if (i == -1) return _back.requestFocus();
    _focus(i, saved.$1.focus, relative: saved.$2 - saved.$1.scrollPx);
  }

  void _focus(int i, String? intent, {double? relative}) {
    if (i < 0 || i >= _items.length) return;
    final ticket = ++_focusTicket;
    _anchor = GlobalKey();
    setState(() => _target = intent == null ? null : (key: _items[i].row.rowKey, intent: intent));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ticket != _focusTicket || !_scroll.hasClients) return;
      final position = _scroll.position;
      final top = _top(i);
      final end = top + _height - position.viewportDimension;
      final offset = relative == null
          ? position.pixels.clamp(math.min(end, top), top)
          : top - relative;
      _scroll.jumpTo(offset.clamp(0.0, position.maxScrollExtent).toDouble());
      if (intent == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || ticket != _focusTicket || !widget.active) return;
        final anchor = _anchor.currentContext;
        if (anchor != null) Focus.of(anchor).requestFocus();
      });
      WidgetsBinding.instance.scheduleFrame();
    });
  }

  void _invoke(int i, String intent, Future<void> Function() action) {
    if (!_ready || !_scroll.hasClients) return;
    _bucket?.writeState(context, _mark(i, intent, _top(i)), identifier: _slot);
    final id = _generation;
    late final Timer deadline;
    void finish(String? message) {
      if (!mounted || _dispatch != deadline) return;
      deadline.cancel();
      setState(() {
        _dispatch = null;
        if (id == _generation) _error = message;
      });
      if (id == _generation && message != null) _restore();
    }

    deadline = Timer(const Duration(seconds: 20), () => finish('打开超时，请稍后再试'));
    setState(() => _dispatch = deadline);
    unawaited(Future<void>.sync(action).then<void>((_) => finish(null),
        onError: (Object _) => finish('未能打开，请检查片源后重试')));
  }

  void _leave() {
    _leaving = true;
    _bucket?.writeState(context, null, identifier: _slot);
    widget.onBack();
  }

  @override
  Widget build(BuildContext context) {
    _bucket = PageStorage.maybeOf(context);
    final t = VelaAppearanceScope.of(context);
    _reveal.duration = widget.active && TickerMode.valuesOf(context).enabled
        ? VelaMotionPolicy.of(context).hoverDuration : Duration.zero;
    if (_reveal.duration == Duration.zero && _reveal.isAnimating) {
      if (!_reveal.isForwardOrCompleted) _expanded = null;
      _reveal.value = _expanded == null ? 0 : 1;
    }
    final message = _error ?? (_query != null ? '正在读取…' : _dispatch != null ? '正在打开…' : null);
    return ExcludeFocus(
      excluding: !widget.active,
      child: IgnorePointer(
        ignoring: !widget.active,
        child: Material(
          type: MaterialType.transparency,
          child: CallbackShortcuts(
            bindings: {const SingleActivator(LogicalKeyboardKey.escape): _leave},
            child: LayoutBuilder(builder: (context, box) {
              final inset = box.maxWidth < 560 ? 14.0 : 28.0;
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(inset, 20, inset, 10),
                  child: Row(children: [
                    IconButton(
                      focusNode: _back, autofocus: widget.active,
                      onPressed: _leave, color: t.iconSecondaryColor,
                      icon: const Icon(Icons.arrow_back_rounded, size: 20, semanticLabel: '返回'),
                    ),
                    const SizedBox(width: 8),
                    Expanded(child: Text('观看历史', maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: t.textPrimaryColor, fontSize: 18,
                            fontWeight: FontWeight.w700))),
                    if (message == null && _items.isNotEmpty)
                      Text('${_items.length} 条记录', style: TextStyle(fontSize: 12, color: t.textMutedColor)),
                    VelaTooltip(
                      message: _stale ? '重试' : '刷新',
                      child: IconButton(
                        onPressed: _query == null && _dispatch == null ? () => setState(_load) : null,
                        color: t.iconSecondaryColor, disabledColor: t.textDisabledColor,
                        icon: Icon(Icons.refresh_rounded, size: 19, semanticLabel: _stale ? '重试' : '刷新'),
                      ),
                    ),
                  ]),
                ),
                if (message != null && _items.isNotEmpty)
                  Padding(padding: EdgeInsets.symmetric(horizontal: inset + 8),
                      child: Semantics(liveRegion: true, child: Text(message,
                          style: TextStyle(fontSize: 12, color: t.textSecondaryColor)))),
                Expanded(child: _items.isEmpty
                    ? Center(child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.history_rounded, size: 36, color: t.iconMutedColor),
                          const SizedBox(height: 12),
                          Semantics(liveRegion: true, child: Text(message ?? '暂无观看历史',
                              style: TextStyle(color: t.textSecondaryColor, fontSize: 14))),
                          if (message == null) Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text('播放过的剧集会出现在这里',
                                style: TextStyle(color: t.textMutedColor, fontSize: 12)),
                          ),
                        ])))
                    : _list(box.maxWidth, inset)),
              ]);
            }),
          ),
        ),
      ),
    );
  }

  String _when(WorkspaceHistoryRow row) {
    final time = DateTime.fromMicrosecondsSinceEpoch(row.at.microsecondsSinceEpoch);
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${time.year}-${pad(time.month)}-${pad(time.day)}  ${pad(time.hour)}:${pad(time.minute)}';
  }

  String _episode(WorkspaceHistoryRow row) {
    final parts = [
      if (row.season case final s? when s > 0) '第 $s 季',
      if (row.episodeNumber case final e? when e > 0) '第 $e 集',
    ];
    // Legacy online detail can include a separately rounded percentage.
    if (parts.isEmpty) return row.online ? '在线记录' : row.detail;
    return parts.join(' · ');
  }

  String _full(WorkspaceHistoryRow row) =>
      [row.title, _episode(row), _when(row), historyProgress(row).label, ?row.disabledReason].join('   ');

  Widget _list(double width, double inset) {
    final t = VelaAppearanceScope.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final scale = math.max(1.0, scaler.scale(14) / 14);
    final narrow = width - inset * 2 < 390 + 240 * scale;
    final thumbnail = width - inset * 2 >= 174 + 114 * scale;
    _heading = 20 + 20 * scale;
    _height = 34 + 72 * scale + (narrow ? 14 + 32 * scale : 0);
    final fullStyle = TextStyle(color: t.textSecondaryColor, fontSize: 13, height: 1.55);
    final expanded = _expanded == null ? null :
        _items.where((item) => item.row.rowKey == _expanded).firstOrNull?.row;
    _extra = 0;
    if (expanded != null) {
      final measure = TextPainter(
        text: TextSpan(text: _full(expanded), style: DefaultTextStyle.of(context).style.merge(fullStyle)),
        textDirection: Directionality.of(context), textScaler: scaler,
      )..layout(maxWidth: math.max(1.0, width - inset * 2 - 40));
      _extra = measure.height.ceilToDouble() + 14;
      measure.dispose();
    }
    return VelaSmoothWheelScroll(
      controller: _scroll,
      child: ListView.builder(
        controller: _scroll,
        padding: EdgeInsets.fromLTRB(inset, 4, inset, 32),
        itemCount: _items.length,
        itemExtentBuilder: (i, _) => i < _items.length ? _extent(i) : null,
        itemBuilder: (context, i) {
          final item = _items[i];
          return Column(key: ValueKey(item.row.rowKey), children: [
            if (item.heading case final period?)
              SizedBox(height: _heading, child: Align(alignment: Alignment.centerLeft,
                  child: Semantics(header: true, child: Text(period.label,
                      style: TextStyle(color: t.textSecondaryColor,
                          fontSize: 14, fontWeight: FontWeight.w600))))),
            Expanded(child: Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: DecoratedBox(
                decoration: t.glassRimDecoration(VelaVisualTokensFlutterX.cardRadius)
                    .copyWith(color: t.cardSurfaceColor),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Column(children: [
                    Expanded(child: _row(i, narrow, thumbnail)),
                    if (_expanded == item.row.rowKey)
                      SizedBox(height: _extra, child: Align(alignment: Alignment.centerLeft,
                          child: FadeTransition(opacity: _reveal,
                              child: Text(_full(item.row), style: fullStyle)))),
                  ]),
                ),
              ),
            )),
          ]);
        },
      ),
    );
  }

  Widget _row(int i, bool narrow, bool thumbnail) {
    final row = _items[i].row;
    final t = VelaAppearanceScope.of(context);
    final details = (row.workId?.isNotEmpty ?? false) ? widget.detailsFor(row) : null;
    final play = row.disabledReason == null ? row.open : null;
    // A direct file may reopen at zero without a completed episode bookmark.
    final restart = !row.online && row.revision == null && row.locator != null &&
        row.sources.isEmpty && row.positionMs != null && row.durationMs != null &&
        RecentWatchEntry.restartsAtEnd(
          Duration(milliseconds: row.positionMs!),
          Duration(milliseconds: row.durationMs!),
        );
    final playLabel = play == null ? '无法播放'
        : row.completed == true ? '重新观看'
        : restart ? '从头播放' : '继续观看';
    final progress = historyProgress(row);
    final selected = _target?.key == row.rowKey ? _target?.intent : null;
    final focus = switch (selected) {
      'details' when details != null => 'details',
      'resume' when play != null => 'resume',
      null => null,
      _ => 'info',
    };
    final expanded = _expanded == row.rowKey;
    final open = expanded && _reveal.isForwardOrCompleted;
    final generation = _generation;
    Widget control(String intent, String label, VoidCallback? action, Widget child) {
      final enabled = action != null;
      return Focus(
        canRequestFocus: false,
        onKeyEvent: (_, event) {
          if (event is KeyUpEvent) return KeyEventResult.ignored;
          final delta = switch (event.logicalKey) {
            LogicalKeyboardKey.arrowUp => -1,
            LogicalKeyboardKey.arrowDown => 1,
            _ => 0,
          };
          if (delta == 0 || i + delta < 0 || i + delta >= _items.length) {
            return KeyEventResult.ignored;
          }
          _focus(i + delta, intent);
          return KeyEventResult.handled;
        },
        child: VelaFocusableButton(
          label: label, onActivate: action,
          onFocusChange: (has) {
            if (has && generation == _generation) _focused = (key: row.rowKey, intent: intent);
          },
          child: KeyedSubtree(
            key: focus == intent ? _anchor : null,
            child: VelaTactilePress(
              enabled: enabled, pressedScale: intent == 'info' ? .99 : .965,
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  canRequestFocus: false, excludeFromSemantics: true,
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  hoverColor: intent == 'resume' && t.isLight
                      ? t.textPrimaryColor.withValues(alpha: .12)
                      : t.controlHoverFillColor,
                  onTap: action, child: child,
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget button(String intent, String label, IconData icon, Future<void> Function()? action) {
      final primary = intent == 'resume';
      final enabled = _ready && action != null;
      final ink = !enabled ? t.textDisabledColor :
          primary ? t.onActionAccentColor : t.textSecondaryColor;
      return DecoratedBox(
        decoration: BoxDecoration(
          color: !enabled ? t.insetSurfaceColor : primary ? t.actionAccentColor : t.controlFillColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        child: control(intent, label, enabled ? () {
          if (generation == _generation && _items[i].row.rowKey == row.rowKey) {
            _invoke(i, intent, action);
          }
        } : null, Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 15, color: ink),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(color: ink, fontSize: 12, height: 1.4,
                fontWeight: FontWeight.w600)),
          ]),
        )),
      );
    }

    final actions = FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
      button('details', '查看详情', Icons.info_outline_rounded, details),
      const SizedBox(width: 8),
      button('resume', playLabel, Icons.play_arrow_rounded, play),
    ]));
    final summary = control('info', open ? '收起信息' : '展开信息', () => _toggle(row.rowKey), Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(children: [
        if (thumbnail) ...[
          HistoryThumbnail(
            row: row,
            generation: (_shown, widget.posterRevision),
            lookup: widget.lookup,
          ),
          const SizedBox(width: 14),
        ],
        Expanded(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: t.textPrimaryColor, fontSize: 14, height: 1.4,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Row(children: [
              Flexible(child: Text(_episode(row), maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.textSecondaryColor, fontSize: 12, height: 1.35))),
              const SizedBox(width: 10),
              Flexible(child: Text(progress.label, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: progress.fraction == null && row.completed != true
                      ? t.textMutedColor : t.accentTextColor, fontSize: 12, height: 1.35))),
            ]),
            const SizedBox(height: 3),
            Text([?row.disabledReason, _when(row)].join('   ·   '),
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: t.textMutedColor, fontSize: 11, height: 1.4)),
            if (progress.fraction case final value?) ...[
              const SizedBox(height: 5),
              LinearProgressIndicator(
                value: value,
                semanticsValue: progress.label,
                minHeight: 3,
                color: t.accentColor,
                backgroundColor: t.scrimColor,
              ),
            ],
          ],
        )),
        RotationTransition(
          turns: expanded ? _turns : const AlwaysStoppedAnimation(0),
          child: Icon(Icons.expand_more, size: 16, color: t.iconMutedColor),
        ),
      ]),
    ));
    return narrow
        ? Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [Expanded(child: summary), const SizedBox(height: 6), actions])
        : Row(children: [Expanded(child: summary), const SizedBox(width: 16), actions]);
  }
}
