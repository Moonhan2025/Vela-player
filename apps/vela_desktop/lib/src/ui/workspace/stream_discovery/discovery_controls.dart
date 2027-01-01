import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart';
import '../workspace_transition.dart';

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
