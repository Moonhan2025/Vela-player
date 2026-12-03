// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';

/// Shared look & feel for the five shell-less control-centre panes.
///
/// Everything here is deliberately layout-driven (`ConstrainedBox` /
/// `LayoutBuilder` / `Wrap` / `Expanded`) so the panes stay readable from a
/// 900×600 window down to a narrow ~600 px window without absolute pixel
/// coordinates or RenderFlex overflows.
const Color kControlCenterSurface = Color(0xFF14161D);
const Color kControlCenterInset = Color(0xFF0F1117);
const Color kControlCenterAccent = Color(0xFFFB7299);
// Retained for explicit callers in panes outside the v0.9.5 style update.
const Color kControlCenterBlue = Color(0xFF00AEEC);
const Color kControlCenterWarning = Color(0xFFFFB74D);
const Color kControlCenterDanger = Color(0xFFFF5252);

/// Preserves shared-widget styling in control center panes with frozen designs.
class ControlCenterFrozenStyles extends InheritedWidget {
  const ControlCenterFrozenStyles({super.key, required super.child});

  static bool appliesTo(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ControlCenterFrozenStyles>() != null;

  @override
  bool updateShouldNotify(ControlCenterFrozenStyles oldWidget) => false;
}

/// Shared scroll body: comfortable reading width, top-centered, never fixed
/// to an absolute window position.
class ControlCenterPanelBody extends StatelessWidget {
  const ControlCenterPanelBody({
    super.key,
    required this.children,
    this.maxWidth = 760,
    this.embedded = false,
  });

  final List<Widget> children;
  final double maxWidth;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
    if (embedded) return content;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 26),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: content,
        ),
      ),
    );
  }
}

class ControlCenterPaneHeader extends StatelessWidget {
  const ControlCenterPaneHeader({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final frozen = ControlCenterFrozenStyles.appliesTo(context);
    final accent = frozen
        ? kControlCenterAccent
        : VelaAppearanceScope.of(context).accentColor;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(icon, size: 20, color: iconColor ?? accent),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: frozen ? 16 : VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: const TextStyle(
                  color: Colors.white60,
                  fontSize: VelaTypographyTokens.label,
                  height: 1.45,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class ControlCenterCard extends StatelessWidget {
  const ControlCenterCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.color,
    this.borderColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final frozen = ControlCenterFrozenStyles.appliesTo(context);
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? (frozen ? kControlCenterInset : tokens.insetSurfaceColor),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(
          color: borderColor ??
              (frozen ? const Color(0x1FFFFFFF) : tokens.hairlineBorderColor),
        ),
      ),
      child: child,
    );
  }
}

class ControlCenterSectionTitle extends StatelessWidget {
  const ControlCenterSectionTitle({
    super.key,
    required this.title,
    this.trailing,
  });

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final frozen = ControlCenterFrozenStyles.appliesTo(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, top: 2),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                color: Colors.white70,
                fontSize: frozen ? 12.5 : VelaTypographyTokens.title,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// Places a setting's label and control side by side, stacking in narrow panes.
class VelaSettingRow extends StatelessWidget {
  const VelaSettingRow({
    super.key,
    required this.label,
    required this.control,
    this.description,
  });

  final String label;
  final String? description;
  final Widget control;

  @override
  Widget build(BuildContext context) {
    final text = _SettingLabel(
      label: label,
      description: description,
      style: const TextStyle(
        color: Colors.white,
        fontSize: VelaTypographyTokens.body,
        fontWeight: FontWeight.w600,
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 360) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [text, const SizedBox(height: 6), control],
          );
        }
        return Row(
          children: [
            Expanded(child: text),
            const SizedBox(width: 12),
            Expanded(flex: 2, child: control),
          ],
        );
      },
    );
  }
}

class _SettingLabel extends StatelessWidget {
  const _SettingLabel({
    required this.label,
    required this.description,
    required this.style,
    this.captionSize = VelaTypographyTokens.caption,
  });

  final String label;
  final String? description;
  final TextStyle style;
  final double captionSize;

  @override
  Widget build(BuildContext context) {
    final caption = description;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: style),
        if (caption != null) ...[
          const SizedBox(height: 3),
          Text(
            caption,
            style: TextStyle(
              color: Colors.white38,
              fontSize: captionSize,
              height: 1.4,
            ),
          ),
        ],
      ],
    );
  }
}

/// Label + description + [Switch] row that never overflows: the text column
/// is `Expanded`, the switch keeps its intrinsic width.
class ControlCenterSwitchRow extends StatelessWidget {
  const ControlCenterSwitchRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.description,
    this.switchKey,
    this.enabled = true,
  });

  final String label;
  final String? description;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final Key? switchKey;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final frozen = ControlCenterFrozenStyles.appliesTo(context);
    final accent = frozen
        ? kControlCenterAccent
        : VelaAppearanceScope.of(context).accentColor;
    return ControlCenterCard(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _SettingLabel(
              label: label,
              description: description,
              captionSize: frozen ? 10.5 : VelaTypographyTokens.caption,
              style: TextStyle(
                color: Colors.white,
                fontSize: frozen ? 12.5 : VelaTypographyTokens.body,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Switch(
            key: switchKey,
            value: value,
            activeThumbColor: accent,
            activeTrackColor: accent.withAlpha(0x66),
            onChanged: enabled ? onChanged : null,
          ),
        ],
      ),
    );
  }
}

/// Label + slider + live value row using flexible widths only.
class ControlCenterSliderRow extends StatelessWidget {
  const ControlCenterSliderRow({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.displayValue,
    required this.onChanged,
    this.sliderKey,
    this.activeColor,
    this.labelWidth = 86,
    this.description,
    this.enabled = true,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String displayValue;
  final ValueChanged<double>? onChanged;
  final Key? sliderKey;
  final Color? activeColor;
  final double labelWidth;
  final String? description;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final clamped = value.clamp(min, max).toDouble();
    final accent = activeColor ?? VelaAppearanceScope.of(context).accentColor;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: labelWidth,
            child: _SettingLabel(
              label: label,
              description: description,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: accent,
                thumbColor: accent,
                inactiveTrackColor: Colors.white12,
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                trackHeight: 3,
              ),
              child: Slider(
                key: sliderKey,
                value: clamped,
                min: min,
                max: max,
                onChanged: enabled ? onChanged : null,
              ),
            ),
          ),
          SizedBox(
            width: 52,
            child: Text(
              displayValue,
              textAlign: TextAlign.right,
              style: const TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Small key/value row for diagnostics and manifest details.
class ControlCenterKeyValue extends StatelessWidget {
  const ControlCenterKeyValue({
    super.key,
    required this.label,
    required this.value,
    this.highlight = false,
    this.monospace = false,
    this.labelWidth = 96,
  });

  final String label;
  final String value;
  final bool highlight;
  final bool monospace;
  final double labelWidth;

  @override
  Widget build(BuildContext context) {
    final accent = ControlCenterFrozenStyles.appliesTo(context)
        ? kControlCenterAccent
        : VelaAppearanceScope.of(context).accentColor;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: labelWidth,
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white38,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? 'n/a' : value,
              style: TextStyle(
                color: highlight ? accent : Colors.white,
                fontSize: VelaTypographyTokens.caption,
                height: 1.4,
                fontFamily: monospace ? 'Consolas' : null,
                fontFamilyFallback: monospace
                    ? const <String>['Microsoft YaHei UI', 'sans-serif']
                    : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Human byte size used by the manifest section.
String formatControlCenterBytes(int? bytes) {
  if (bytes == null || bytes <= 0) return '未核实';
  const units = <String>['B', 'KiB', 'MiB', 'GiB'];
  var size = bytes.toDouble();
  var unit = 0;
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024;
    unit++;
  }
  final text = size >= 100 || unit == 0
      ? size.toStringAsFixed(0)
      : size.toStringAsFixed(1);
  return '$text ${units[unit]}';
}

/// Human byte size used by live download/disk progress (`0 B` when zero).
String formatTransferBytes(int? bytes) {
  if (bytes == null || bytes < 0) return '未知';
  if (bytes == 0) return '0 B';
  return formatControlCenterBytes(bytes);
}
