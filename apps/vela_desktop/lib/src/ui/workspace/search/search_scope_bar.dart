// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';
import '../stream_discovery/discovery_controls.dart';
import '../stream_discovery/requests.dart' show SectionState;
import 'search_catalog.dart';
import 'search_result_projection.dart';

class SearchIconAction extends StatelessWidget {
  const SearchIconAction(this.label, this.icon, {super.key, this.hint, this.color, this.showTooltip = true, required this.onPressed});

  final String label;
  final IconData icon;
  final String? hint;
  final Color? color;
  final bool showTooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final button = IconButton(icon: Icon(icon, semanticLabel: label), color: color, onPressed: onPressed);
    return showTooltip ? VelaTooltip(message: hint ?? label, child: button) : button;
  }
}

class SearchHeaderKeycaps extends StatelessWidget {
  const SearchHeaderKeycaps({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final capStyle = TextStyle(
      color: tokens.textSecondaryColor,
      fontWeight: FontWeight.w500,
      fontSize: 10.5,
    );
    final labelStyle = TextStyle(color: tokens.textMutedColor, fontSize: 12);
    Widget keycap(String key) => DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.controlFillColor,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(key, style: capStyle, maxLines: 1, softWrap: false),
      ),
    );
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          keycap('↑'),
          const SizedBox(width: 4),
          keycap('↓'),
          const SizedBox(width: 6),
          Text('选择', style: labelStyle),
          const SizedBox(width: 14),
          keycap('Enter'),
          const SizedBox(width: 6),
          Text('打开', style: labelStyle),
          const SizedBox(width: 14),
          keycap('Esc'),
          const SizedBox(width: 6),
          Text('返回', style: labelStyle),
        ],
      ),
    );
  }
}

class SearchReturnButton extends StatefulWidget {
  const SearchReturnButton({super.key, required this.color, required this.onPressed, this.showTooltip = true});

  final Color color;
  final VoidCallback? onPressed;
  final bool showTooltip;

  @override
  State<SearchReturnButton> createState() => _SearchReturnButtonState();
}

class _SearchReturnButtonState extends State<SearchReturnButton> {
  // RawTooltip consumes Escape before it reaches the search focus scope.
  // Listen only while this specific return hint can own the pointer.
  KeyEventResult _escape(KeyEvent event) {
    if (!mounted || event is! KeyDownEvent || event.synthesized ||
        event.logicalKey != LogicalKeyboardKey.escape || widget.onPressed == null ||
        ModalRoute.isCurrentOf(context) != true ||
        !FocusScope.of(context, createDependency: false).hasFocus) {
      return KeyEventResult.ignored;
    }
    widget.onPressed!();
    return KeyEventResult.handled;
  }

  void _leave() => FocusManager.instance.removeEarlyKeyEventHandler(_escape);

  @override
  void dispose() {
    _leave();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => FocusManager.instance.addEarlyKeyEventHandler(_escape),
    onExit: (_) => _leave(),
    child: SearchIconAction(
      '返回', Icons.arrow_back_rounded,
      hint: widget.showTooltip ? '返回 · Esc' : null,
      showTooltip: widget.showTooltip,
      color: widget.color, onPressed: widget.onPressed,
    ),
  );
}

class SearchScopeBar extends StatelessWidget {
  const SearchScopeBar({
    super.key,
    required this.group,
    required this.scope,
    required this.counts,
    required this.onGroup,
    required this.onScope,
    required this.section,
    required this.onFilters,
    required this.onMore,
    required this.onRetry,
    required this.onCancel,
    required this.enabled,
  });

  final SearchGroup group;
  final SeriesScope scope;
  final Map<SearchGroup, int> counts;
  final ValueChanged<SearchGroup> onGroup;
  final ValueChanged<SeriesScope> onScope;
  final SectionState section;
  final VoidCallback? onFilters;
  final VoidCallback onMore, onRetry, onCancel;
  final bool enabled;

  Widget _choice(BuildContext context, String label, bool selected, VoidCallback action, [int? count]) {
    final t = VelaAppearanceScope.of(context);
    final select = enabled ? action : null;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: VelaFocusableButton(
        selected: selected, onActivate: select,
        child: Material(
          color: selected ? t.accentSelectedBgColor : t.controlFillColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          child: InkWell(
            canRequestFocus: false, excludeFromSemantics: true, onTap: select,
            hoverColor: t.accentHoverBgColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              child: Row(children: [
                Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                    color: selected ? t.accentTextColor : t.textPrimaryColor)),
                if (count != null) ...[
                  const SizedBox(width: 5),
                  Text('$count', style: TextStyle(fontSize: 11, color: t.textSecondaryColor)),
                ],
              ]),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final item in SearchGroup.values)
            if (item != SearchGroup.online)
              _choice(context, item.label, group == item, () => onGroup(item), counts[item] ?? 0),
        ]),
      ),
      if (group == SearchGroup.series) ...[
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final item in SeriesScope.values)
              _choice(context, item.label, scope == item, () => onScope(item)),
            if (scope == SeriesScope.catalog) ...[
              if (onFilters != null)
                Builder(
                  builder: (context) {
                    final t = VelaAppearanceScope.of(context);
                    final active = section.filters != null;
                    return TextButton.icon(
                      key: const ValueKey<String>('search-catalog-filter-button'),
                      onPressed: enabled ? onFilters : null,
                      style: TextButton.styleFrom(
                        foregroundColor: active || !t.isLight
                            ? t.accentTextColor
                            : t.textPrimaryColor,
                        disabledForegroundColor: t.textDisabledColor,
                        backgroundColor: active
                            ? t.accentSelectedBgColor
                            : (t.isLight ? t.cardSurfaceColor : t.controlFillColor),
                        side: BorderSide(
                          color: active
                              ? t.accentSubtleBorderColor
                              : (t.isLight
                                    ? t.hairlineBorderColor
                                    : t.accentSubtleBorderColor),
                        ),
                        shape: const RoundedRectangleBorder(
                          borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        minimumSize: const Size(0, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: Text(active ? '已筛选 · 修改' : '筛选与排序'),
                    );
                  },
                ),
              const SizedBox(width: 8),
              if (section.busy)
                DiscoveryAction(icon: Icons.stop_circle_outlined, label: '取消', onPressed: onCancel)
              else if (section.notice != null)
                DiscoveryAction(icon: Icons.replay_rounded, label: '重试', onPressed: enabled ? onRetry : null)
              else if (section.hasMore)
                SizedBox(height: 40, child: TextButton(
                  onPressed: enabled ? onMore : null, child: const Text('加载更多'),
                )),
            ],
          ]),
        ),
      ],
    ]);
  }
}
