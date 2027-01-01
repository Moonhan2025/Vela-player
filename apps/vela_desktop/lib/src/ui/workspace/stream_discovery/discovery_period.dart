import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../workspace_transition.dart';
import 'cards.dart';
import 'models.dart';

class DiscoveryPeriod extends StatefulWidget {
  const DiscoveryPeriod({
    super.key, required this.calendar, required this.anchor, required this.now,
    required this.week, required this.select,
  });
  final bool calendar;
  final DateTime? anchor;
  final DateTime now;
  final DiscoveryWeek? week;
  final void Function(DateTime? date, {bool deferred}) select;

  @override
  State<DiscoveryPeriod> createState() => _DiscoveryPeriodState();
}

class _DiscoveryPeriodState extends State<DiscoveryPeriod> {
  static const _names = ['冬季', '春季', '夏季', '秋季'];
  static DateTime _start(DiscoveryPeriod value) {
    final date = value.anchor ?? value.now;
    return value.calendar
        ? value.week?.start ?? DiscoveryWeek.monday(date)
        : DateTime(date.year, (date.month - 1) ~/ 3 * 3 + 1);
  }

  double _from = 0;

  @override
  void didUpdateWidget(DiscoveryPeriod oldWidget) {
    super.didUpdateWidget(oldWidget);
    final direction = _start(widget).compareTo(_start(oldWidget));
    if (direction != 0) _from = direction * 6.0;
  }

  Future<void> _chooseSeason() async {
    final start = _start(widget);
    final current = widget.now;
    final select = widget.select;
    int? year = start.year;
    final date = await showDialog<DateTime>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (context, update) {
        final entered = year;
        return AlertDialog(
          scrollable: true,
          title: const Text('选择季度'),
          content: SizedBox(width: 300, child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextFormField(
              initialValue: start.year.toString(),
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: '年份', errorText: entered == null ? '请输入不晚于今年的年份' : null,
              ),
              onChanged: (text) => update(() {
                final value = int.tryParse(text.trim());
                year = value != null && value >= 1000 && value <= current.year ? value : null;
              }),
            ),
            const SizedBox(height: 14),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (var i = 0; i < 4; i++)
                OutlinedButton(
                  onPressed: entered == null || entered == current.year && 3 * i + 1 > current.month
                      ? null : () => Navigator.pop(ctx, DateTime(entered, 3 * i + 1)),
                  child: Text(_names[i]),
                ),
            ]),
          ])),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消'))],
        );
      }),
    );
    if (!mounted || date == null || date == start) return;
    select(date.year == current.year && date.month + 2 >= current.month ? null : date, deferred: true);
  }

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final calendar = widget.calendar;
    final start = _start(widget);
    final end = DateTime(start.year, start.month, start.day + 6);
    final now = widget.now;
    final anchor = widget.anchor;
    final canNext = anchor != null && (!calendar || widget.week?.canNext != false);
    final canPrevious = calendar ? widget.week?.canPrevious != false : true;
    String day(DateTime d) => '${d.year} 年 ${d.month} 月 ${d.day} 日';
    final label = calendar ? '${day(start)} – ${day(end)}'
        : '${start.year} 年 · ${_names[(start.month - 1) ~/ 3]}';
    final title = TweenAnimationBuilder<double>(
      key: ValueKey(label),
      tween: Tween(begin: _from, end: 0.0),
      duration: workspaceMotionDisabled(context) ? Duration.zero : const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      builder: (_, x, child) => Transform.translate(offset: Offset(x, 0), child: child),
      child: Text(label, textAlign: TextAlign.center),
    );
    void step(int delta) {
      final date = calendar ? DateTime(start.year, start.month, start.day + delta * 7)
          : DateTime(start.year, start.month + delta * 3);
      final present = calendar ? !date.isBefore(DiscoveryWeek.monday(now))
          : date.year == now.year && date.month + 2 >= now.month;
      widget.select(present ? null : date);
    }

    Widget arrow(bool next, bool enabled) => IconButton(
      key: ValueKey(next ? 'period-next' : 'period-previous'),
      iconSize: 18, color: t.textPrimaryColor, disabledColor: t.textDisabledColor,
      onPressed: enabled ? () => step(next ? 1 : -1) : null,
      icon: Icon(next ? Icons.chevron_right_rounded : Icons.chevron_left_rounded,
          semanticLabel: '${next ? "下一" : "上一"}${calendar ? "周" : "季"}'),
    );
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        SizedBox(width: 80 + (calendar ? 340 : 170) * scale, child: Row(children: [
          arrow(false, canPrevious),
          Expanded(child: SizedBox(
            key: const ValueKey('period-title'),
            child: calendar ? title : TextButton(
              onPressed: _chooseSeason,
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Flexible(child: title), const Icon(Icons.arrow_drop_down, size: 17),
              ]),
            ),
          )),
          arrow(true, canNext),
        ])),
        if (anchor != null)
          TextButton(onPressed: () => widget.select(null), child: Text(calendar ? '本周' : '本季')),
      ]),
      if (calendar && anchor != null)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('仅显示已知分集，缺失日期未知',
              style: TextStyle(color: t.textMutedColor, fontSize: VelaTypographyTokens.caption)),
        ),
    ]);
  }
}

/// Missing weekdays have no source index and never become selectable updates.
class DiscoveryDayStrip extends StatefulWidget {
  const DiscoveryDayStrip({
    super.key, required this.days, required this.start, required this.selected,
    required this.today, required this.historical, required this.onSelect,
  });
  final List<StreamDiscoveryCalendarDay> days;
  final DateTime start;
  final int selected;
  final int? today;
  final bool historical;
  final ValueChanged<int> onSelect;

  @override
  State<DiscoveryDayStrip> createState() => _DiscoveryDayStripState();
}

class _DiscoveryDayStripState extends State<DiscoveryDayStrip> {
  final _scroll = ScrollController();
  (double, double, int)? _layout;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final days = widget.days;
    final numbered = days.every((day) => (day.weekdayId ?? 0) >= 1 && (day.weekdayId ?? 0) <= 7);
    final slots = [
      for (var i = 0; i < 7; i++)
        numbered ? days.indexWhere((d) => d.weekdayId == i + 1) : (i < days.length ? i : -1),
    ];
    final selected = slots.indexOf(widget.selected);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return LayoutBuilder(builder: (context, box) {
      final width = math.max(box.maxWidth / 7, 98.0 * scale);
      final layout = (box.maxWidth, width, selected);
      if (_layout != layout && selected >= 0) {
        _layout = layout;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _layout != layout || !_scroll.hasClients) return;
          final offset = (selected + .5) * width - box.maxWidth / 2;
          _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent).toDouble());
        });
      }
      Widget cell(int i) {
        final index = slots[i];
        final day = index < 0 ? null : days[index];
        final start = widget.start;
        final date = DateTime(start.year, start.month, start.day + i);
        final count = day?.items.length;
        return Expanded(
          key: ValueKey('weekday-${i + 1}'),
          child: CalendarDayPill(
            key: index < 0 ? null : ValueKey('stream-calendar-day-$index'),
            label: day?.label ?? '周${'一二三四五六日'[i]}',
            date: numbered ? '${date.month}/${date.day}' : day?.subtitle ?? '日期未知',
            count: widget.historical && count == 0 ? null : count,
            isToday: index >= 0 && widget.today == index, selected: index == widget.selected,
            tokens: tokens, onTap: index < 0 ? null : () => widget.onSelect(index),
          ),
        );
      }

      return VelaSmoothWheelScroll(
        controller: _scroll, scrollDirection: Axis.horizontal,
        child: SingleChildScrollView(
          controller: _scroll, scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width * 7, height: 82 * scale,
            child: Stack(fit: StackFit.expand, children: [
              if (selected >= 0)
                WorkspacePill(index: selected, count: 7, vertical: false,
                  decoration: BoxDecoration(
                    color: tokens.accentSelectedBgColor,
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
              Row(crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [for (var i = 0; i < 7; i++) cell(i)]),
            ]),
          ),
        ),
      );
    });
  }
}
