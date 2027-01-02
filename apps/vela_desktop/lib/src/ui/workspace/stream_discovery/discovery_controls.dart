import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';
import '../../vela_micro_widgets.dart';
import '../workspace_transition.dart';
import 'cards.dart';
import 'models.dart';

const discoverySeasonNames = ['冬季', '春季', '夏季', '秋季'];

class DiscoveryAction extends StatelessWidget {
  const DiscoveryAction({
    super.key, required this.icon, required this.label, required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final base = OutlinedButton.styleFrom(
      shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return OutlinedButton(
      onPressed: onPressed,
      style: base.copyWith(
        visualDensity: VisualDensity.standard,
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        minimumSize: const WidgetStatePropertyAll(Size(72, 34)),
        textStyle: const WidgetStatePropertyAll(TextStyle(
          fontSize: VelaTypographyTokens.label, fontWeight: FontWeight.w600, height: 1.35,
        )),
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled) ? t.textDisabledColor : t.textPrimaryColor),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return t.controlActiveFillColor;
          if (states.contains(WidgetState.hovered)) return t.controlHoverFillColor;
          return t.controlFillColor;
        }),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        side: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.focused)
            ? BorderSide(color: t.focusRingColor, width: 2)
            : BorderSide(color: t.hairlineBorderColor)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 16),
        const SizedBox(width: 6),
        Text(label),
      ]),
    );
  }
}

class DiscoveryRankControl extends StatelessWidget {
  const DiscoveryRankControl({super.key, required this.order, required this.onOrder});
  final String order;
  final ValueChanged<String> onOrder;

  static const _orders = {'default': '热度', 'rank': '页内排名', 'score': '页内评分'};

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final size = MediaQuery.textScalerOf(context).scale(VelaTypographyTokens.label);
    final height = math.max(34.0, 16 + size * 1.4);
    final width = math.max(88.0, 28 + size * 4);
    return Align(
      widthFactor: 1,
      alignment: AlignmentDirectional.centerStart,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Container(
          key: const ValueKey('discovery-rank-track'),
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: t.controlFillColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
          child: SizedBox(
            height: height,
            width: width * _orders.length,
            child: Stack(fit: StackFit.expand, children: [
              WorkspacePill(
                index: _orders.keys.toList().indexOf(order),
                count: _orders.length, vertical: false,
                decoration: BoxDecoration(
                  color: t.accentSelectedBgColor,
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                for (final entry in _orders.entries)
                  Expanded(child: _option(t, entry.key, entry.value)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _option(VelaVisualTokens tokens, String value, String name) {
    final selected = value == order;
    void activate() {
      if (!selected) onOrder(value);
    }
    return VelaFocusableButton(
      selected: selected, label: name, onActivate: activate,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          canRequestFocus: false, excludeFromSemantics: true, onTap: activate,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          hoverColor: tokens.controlHoverFillColor,
          child: Center(
            child: ExcludeSemantics(child: Text(name, style: TextStyle(
              fontSize: VelaTypographyTokens.label,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? tokens.accentTextColor : tokens.textPrimaryColor,
            ))),
          ),
        ),
      ),
    );
  }
}

class DiscoveryCalendarHeader extends StatelessWidget {
  const DiscoveryCalendarHeader({
    super.key,
    required this.selectedDate,
    required this.badgeText,
    required this.historical,
    required this.period,
    required this.sortByScore,
    required this.onSortChanged,
    required this.tokens,
  });

  final DateTime selectedDate;
  final String badgeText;
  final bool historical;
  final Widget period;
  final bool sortByScore;
  final ValueChanged<bool> onSortChanged;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final status = tokens.statusColors(tokens.accentColor);
    final season = discoverySeasonNames[(selectedDate.month - 1) ~/ 3];
    final title = Text(
      '${selectedDate.year} $season新番',
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.display,
        fontWeight: FontWeight.w700,
      ),
    );
    final badge = DecoratedBox(
      decoration: BoxDecoration(
        color: status.bg,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          badgeText,
          style: TextStyle(
            color: status.fg,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
    final sort = DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CalendarSortPill(
              key: const ValueKey<String>('stream-calendar-sort-popular'),
              label: '热度优先',
              selected: !sortByScore,
              tokens: tokens,
              onTap: () => onSortChanged(false),
            ),
            CalendarSortPill(
              key: const ValueKey<String>('stream-calendar-sort-score'),
              label: '评分优先',
              selected: sortByScore,
              tokens: tokens,
              onTap: () => onSortChanged(true),
            ),
          ],
        ),
      ),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      LayoutBuilder(builder: (_, box) {
        final left = Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [title, badge, period],
        );
        if (box.maxWidth >= 900) {
          return Row(children: [
            Expanded(child: left),
            const SizedBox(width: 10),
            sort,
          ]);
        }
        return Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [title, badge, period, sort],
        );
      }),
      if (historical)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            '仅显示已知分集，缺失日期未知',
            style: TextStyle(
              color: tokens.textMutedColor,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
        ),
    ]);
  }
}

/// Missing weekdays have no source index and never become selectable updates.
class DiscoveryDayStrip extends StatefulWidget {
  const DiscoveryDayStrip({
    super.key,
    required this.days,
    required this.start,
    required this.selected,
    required this.today,
    required this.historical,
    required this.onSelect,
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
        return Expanded(
          key: ValueKey('weekday-${i + 1}'),
          child: CalendarDayPill(
            key: index < 0 ? null : ValueKey('stream-calendar-day-$index'),
            label: day?.label ?? '周${'一二三四五六日'[i]}',
            date: numbered ? '${date.month}/${date.day}' : day?.subtitle ?? '日期未知',
            isToday: index >= 0 && widget.today == index,
            selected: index == widget.selected,
            tokens: tokens,
            onTap: index < 0 ? null : () => widget.onSelect(index),
          ),
        );
      }

      return VelaSmoothWheelScroll(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width * 7,
            height: 56 * scale,
            child: Stack(fit: StackFit.expand, children: [
              if (selected >= 0)
                WorkspacePill(
                  index: selected,
                  count: 7,
                  vertical: false,
                  decoration: BoxDecoration(
                    color: tokens.accentSelectedBgColor,
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (var i = 0; i < 7; i++) cell(i)],
              ),
            ]),
          ),
        ),
      );
    });
  }
}
