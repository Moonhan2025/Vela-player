// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Shared look & feel for the five shell-less control-centre panes.
///
/// Everything here is deliberately layout-driven (`ConstrainedBox` /
/// `LayoutBuilder` / `Wrap` / `Expanded`) so the panes stay readable from a
/// 900×600 window down to a narrow ~600 px window without absolute pixel
/// coordinates or RenderFlex overflows.
const Color kControlCenterSurface = Color(0xFF14161D);
const Color kControlCenterInset = Color(0xFF0F1117);
const Color kControlCenterAccent = Color(0xFFFB7299);
const Color kControlCenterBlue = Color(0xFF00AEEC);
const Color kControlCenterWarning = Color(0xFFFFB74D);
const Color kControlCenterDanger = Color(0xFFFF5252);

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
    this.iconColor = kControlCenterAccent,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(icon, size: 20, color: iconColor),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: const TextStyle(
                  color: Colors.white60,
                  fontSize: 12,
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
    this.color = kControlCenterInset,
    this.borderColor = const Color(0x1FFFFFFF),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color color;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor),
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, top: 2),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 12.5,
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
    return ControlCenterCard(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (description != null) ...<Widget>[
                  const SizedBox(height: 3),
                  Text(
                    description!,
                    style: const TextStyle(
                      color: Colors.white38,
                      fontSize: 10.5,
                      height: 1.4,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          Switch(
            key: switchKey,
            value: value,
            activeThumbColor: kControlCenterAccent,
            activeTrackColor: const Color(0x66FB7299),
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
    this.activeColor = kControlCenterBlue,
    this.enabled = true,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String displayValue;
  final ValueChanged<double>? onChanged;
  final Key? sliderKey;
  final Color activeColor;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final clamped = value.clamp(min, max).toDouble();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 86,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: activeColor,
                thumbColor: activeColor,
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
              style: const TextStyle(color: Colors.white54, fontSize: 11.5),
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: labelWidth,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? 'n/a' : value,
              style: TextStyle(
                color: highlight ? kControlCenterAccent : Colors.white,
                fontSize: 11,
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
