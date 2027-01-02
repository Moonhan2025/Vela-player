import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../motion/vela_spring_motion.dart';
import '../workspace_transition.dart';
import 'discovery_controls.dart';
import 'models.dart';

int _quarterIndex(DateTime d) => d.year * 4 + (d.month - 1) ~/ 3;
int _maxSeasonYear(DateTime now) => now.year + 1;

class DiscoveryPeriod extends StatefulWidget {
  const DiscoveryPeriod({
    super.key,
    required this.calendar,
    required this.anchor,
    required this.now,
    required this.week,
    required this.select,
    this.showNote = true,
  });
  final bool calendar;
  final DateTime? anchor;
  final DateTime now;
  final DiscoveryWeek? week;
  final void Function(DateTime? date, {bool deferred}) select;
  final bool showNote;

  @override
  State<DiscoveryPeriod> createState() => _DiscoveryPeriodState();
}

class _DiscoveryPeriodState extends State<DiscoveryPeriod> {
  final _menu = MenuController();
  int _menuToken = 0;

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

  void _applySeason(DateTime date) {
    if (!mounted) return;
    _menu.close();
    final start = _start(widget);
    if (date == start) return;
    final isPresent = _quarterIndex(date) == _quarterIndex(widget.now);
    widget.select(isPresent ? null : date);
  }

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final calendar = widget.calendar;
    final start = _start(widget);
    final end = DateTime(start.year, start.month, start.day + 6);
    final now = widget.now;
    final anchor = widget.anchor;
    final maxQuarter = _quarterIndex(DateTime(_maxSeasonYear(now), 10));
    final canNext = calendar
        ? anchor != null && widget.week?.canNext != false
        : _quarterIndex(start) < maxQuarter;
    final canPrevious = calendar ? widget.week?.canPrevious != false : true;
    String day(DateTime d) => '${d.year} 年 ${d.month} 月 ${d.day} 日';
    final label = calendar
        ? '${day(start)} – ${day(end)}'
        : '${start.year} 年 · ${discoverySeasonNames[(start.month - 1) ~/ 3]}';
    final title = TweenAnimationBuilder<double>(
      key: ValueKey(label),
      tween: Tween(begin: _from, end: 0.0),
      duration: workspaceMotionDisabled(context)
          ? Duration.zero
          : const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      builder: (_, x, child) => Transform.translate(offset: Offset(x, 0), child: child),
      child: Text(label, textAlign: TextAlign.center),
    );
    void step(int delta) {
      final date = calendar
          ? DateTime(start.year, start.month, start.day + delta * 7)
          : DateTime(start.year, start.month + delta * 3);
      final present = calendar
          ? !date.isBefore(DiscoveryWeek.monday(now))
          : _quarterIndex(date) == _quarterIndex(now);
      widget.select(present ? null : date);
    }

    Widget arrow(bool next, bool enabled) => IconButton(
      key: ValueKey(next ? 'period-next' : 'period-previous'),
      iconSize: 18,
      color: t.textPrimaryColor,
      disabledColor: t.textDisabledColor,
      onPressed: enabled ? () => step(next ? 1 : -1) : null,
      icon: Icon(
        next ? Icons.chevron_right_rounded : Icons.chevron_left_rounded,
        semanticLabel: '${next ? "下一" : "上一"}${calendar ? "周" : "季"}',
      ),
    );
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final targetWidth = 80 + (calendar ? 340 : 170) * scale;
    final titleWidget = calendar
        ? title
        : MenuAnchor(
            controller: _menu,
            clipBehavior: Clip.none,
            consumeOutsideTap: true,
            alignmentOffset: const Offset(0, 6),
            style: MenuStyle(
              elevation: const WidgetStatePropertyAll(0),
              backgroundColor:
                  WidgetStatePropertyAll(t.canvasColor.withValues(alpha: 0)),
              padding: const WidgetStatePropertyAll(EdgeInsets.zero),
            ),
            menuChildren: [
              VelaAppearanceScope(
                tokens: t,
                child: VelaAnchoredSpringPopover(
                  alignment: Alignment.topCenter,
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  child: Material(
                    type: MaterialType.transparency,
                    child: _SeasonPickerPopover(
                      key: ValueKey(_menuToken),
                      initialStart: start,
                      maxYear: _maxSeasonYear(now),
                      onSelect: _applySeason,
                      onDismiss: _menu.close,
                    ),
                  ),
                ),
              ),
            ],
            builder: (_, controller, _) => TextButton(
              onPressed: () {
                if (controller.isOpen) {
                  controller.close();
                } else {
                  setState(() => _menuToken++);
                  controller.open();
                }
              },
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Flexible(child: title),
                const Icon(Icons.arrow_drop_down, size: 17),
              ]),
            ),
          );

    final row = LayoutBuilder(
      builder: (_, box) {
        final width = box.hasBoundedWidth
            ? math.min(box.maxWidth, targetWidth)
            : targetWidth;
        return Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: width,
              child: Row(children: [
                arrow(false, canPrevious),
                Expanded(
                  child: SizedBox(
                    key: const ValueKey('period-title'),
                    child: titleWidget,
                  ),
                ),
                arrow(true, canNext),
              ]),
            ),
            if (anchor != null)
              TextButton(
                onPressed: () => widget.select(null),
                child: Text(calendar ? '本周' : '本季'),
              ),
          ],
        );
      },
    );

    if (!widget.showNote || !calendar || anchor == null) return row;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      row,
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          '仅显示已知分集，缺失日期未知',
          style: TextStyle(
            color: t.textMutedColor,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
      ),
    ]);
  }
}

class _SeasonPickerPopover extends StatefulWidget {
  const _SeasonPickerPopover({
    super.key,
    required this.initialStart,
    required this.maxYear,
    required this.onSelect,
    required this.onDismiss,
  });

  final DateTime initialStart;
  final int maxYear;
  final ValueChanged<DateTime> onSelect;
  final VoidCallback onDismiss;

  @override
  State<_SeasonPickerPopover> createState() => _SeasonPickerPopoverState();
}

class _SeasonPickerPopoverState extends State<_SeasonPickerPopover> {
  late int? _year = widget.initialStart.year;
  bool _editingYear = false;
  late final TextEditingController _yearCtrl =
      TextEditingController(text: widget.initialStart.year.toString());
  final FocusNode _yearFocus = FocusNode();

  @override
  void dispose() {
    _yearCtrl.dispose();
    _yearFocus.dispose();
    super.dispose();
  }

  void _startEditing() {
    final current = _year ?? widget.initialStart.year;
    _yearCtrl.text = current.toString();
    _yearCtrl.selection =
        TextSelection(baseOffset: 0, extentOffset: _yearCtrl.text.length);
    setState(() => _editingYear = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _yearFocus.requestFocus();
    });
  }

  void _stepYear(int delta) {
    final base = _year ?? widget.initialStart.year;
    final next = (base + delta).clamp(1000, widget.maxYear);
    setState(() {
      _year = next;
      _editingYear = false;
      _yearCtrl.text = next.toString();
    });
  }

  void _onYearTextChanged(String text) {
    final parsed = int.tryParse(text.trim());
    setState(() {
      _year = parsed != null && parsed >= 1000 && parsed <= widget.maxYear
          ? parsed
          : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final selectedYear = _year;
    final canPrev = (selectedYear ?? widget.initialStart.year) > 1000;
    final canNext = (selectedYear ?? widget.initialStart.year) < widget.maxYear;
    final activeQuarter = (widget.initialStart.month - 1) ~/ 3;
    return Focus(
      autofocus: true,
      skipTraversal: true,
      child: Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
        },
        child: Actions(
          actions: {
            DismissIntent: CallbackAction<DismissIntent>(
              onInvoke: (_) {
                widget.onDismiss();
                return null;
              },
            ),
          },
          child: SizedBox(
          width: 268,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                IconButton(
                  key: const ValueKey('season-picker-year-prev'),
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                  color: t.textPrimaryColor,
                  disabledColor: t.textDisabledColor,
                  onPressed: canPrev ? () => _stepYear(-1) : null,
                  icon: const Icon(Icons.chevron_left_rounded, semanticLabel: '上一年'),
                ),
                Expanded(
                  child: Center(
                    child: _editingYear
                        ? SizedBox(
                            width: 96,
                            height: 32,
                            child: TextField(
                              key: const ValueKey('season-picker-year-input'),
                              controller: _yearCtrl,
                              focusNode: _yearFocus,
                              textAlign: TextAlign.center,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                                LengthLimitingTextInputFormatter(4),
                              ],
                              style: TextStyle(
                                color: t.textPrimaryColor,
                                fontSize: VelaTypographyTokens.body,
                                fontWeight: FontWeight.w600,
                              ),
                              decoration: InputDecoration(
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 6,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                                  borderSide: BorderSide(
                                    color: selectedYear == null
                                        ? t.dangerColor
                                        : t.accentColor,
                                  ),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                                  borderSide: BorderSide(
                                    color: selectedYear == null
                                        ? t.dangerColor
                                        : t.hairlineBorderColor,
                                  ),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                                  borderSide: BorderSide(
                                    color: selectedYear == null
                                        ? t.dangerColor
                                        : t.accentColor,
                                  ),
                                ),
                              ),
                              onChanged: _onYearTextChanged,
                              onSubmitted: (_) {
                                if (_year != null) {
                                  setState(() => _editingYear = false);
                                }
                              },
                            ),
                          )
                        : InkWell(
                            key: const ValueKey('season-picker-year-label'),
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            onTap: _startEditing,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              child: Text(
                                '${selectedYear ?? widget.initialStart.year} 年',
                                style: TextStyle(
                                  color: t.textPrimaryColor,
                                  fontSize: VelaTypographyTokens.body,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('season-picker-year-next'),
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                  color: t.textPrimaryColor,
                  disabledColor: t.textDisabledColor,
                  onPressed: canNext ? () => _stepYear(1) : null,
                  icon: const Icon(Icons.chevron_right_rounded, semanticLabel: '下一年'),
                ),
              ]),
              if (selectedYear == null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '年份范围 1000–${widget.maxYear}',
                    style: TextStyle(
                      color: t.dangerColor,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ),
              const SizedBox(height: 10),
              Row(children: [
                for (var i = 0; i < 4; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  Expanded(
                    child: _SeasonChip(
                      key: ValueKey('season-picker-item-${discoverySeasonNames[i]}'),
                      label: discoverySeasonNames[i],
                      selected: selectedYear == widget.initialStart.year &&
                          i == activeQuarter,
                      enabled: selectedYear != null,
                      onTap: selectedYear == null
                          ? null
                          : () => widget.onSelect(
                                DateTime(selectedYear, 3 * i + 1),
                              ),
                    ),
                  ),
                ],
              ]),
            ]),
          ),
        ),
      ),
      ),
    );
  }
}

class _SeasonChip extends StatelessWidget {
  const _SeasonChip({
    super.key,
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = VelaAppearanceScope.of(context);
    final bg = selected ? t.accentColor : t.controlFillColor;
    final fg = !enabled
        ? t.textDisabledColor
        : selected
        ? t.onAccentColor
        : t.textPrimaryColor;
    return Material(
      color: bg,
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      child: InkWell(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        onTap: onTap,
        child: Container(
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: selected ? t.accentColor : t.hairlineBorderColor,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            style: TextStyle(
              color: fg,
              fontSize: VelaTypographyTokens.label,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
