import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';

const Color kControlCenterWarning = Color(0xFFFFB74D);
const Color kControlCenterDanger = Color(0xFFFF5252);
const controlCenterSettingLabel = TextStyle(
  color: Colors.white,
  fontSize: VelaTypographyTokens.body,
  fontWeight: FontWeight.w600,
  height: 1.3,
);
const controlCenterSecondaryText = TextStyle(
  color: Colors.white60,
  fontSize: VelaTypographyTokens.caption,
  height: 1.4,
);

Duration controlCenterDuration(
  VelaVisualTokens tokens,
  Duration normal, {
  bool opacityOnly = false,
}) {
  if (!tokens.reduceMotion) return normal;
  if (!opacityOnly) return Duration.zero;
  const limit = Duration(milliseconds: 80);
  return normal > limit ? limit : normal;
}

const controlCenterMotionCurve = Curves.easeOutCubic;

AnimationStyle controlCenterAnimation(
  VelaVisualTokens tokens,
  Duration normal,
) {
  final duration = controlCenterDuration(tokens, normal);
  return duration == Duration.zero
      ? AnimationStyle.noAnimation
      : AnimationStyle(
          duration: duration,
          reverseDuration: duration,
          curve: controlCenterMotionCurve,
          reverseCurve: Curves.easeInCubic,
        );
}

ChipAnimationStyle controlCenterChipAnimation(VelaVisualTokens tokens) {
  final style = controlCenterAnimation(
    tokens,
    const Duration(milliseconds: 150),
  );
  return ChipAnimationStyle(
    selectAnimation: style,
    enableAnimation: style,
    avatarDrawerAnimation: style,
    deleteDrawerAnimation: style,
  );
}

ThemeData controlCenterTheme(BuildContext context, VelaVisualTokens tokens) {
  final theme = Theme.of(context);
  final accent = tokens.accentColor;
  final duration = controlCenterDuration(tokens, kThemeChangeDuration);
  ButtonStyle withMotion(ButtonStyle? style) =>
      (style ?? const ButtonStyle()).copyWith(animationDuration: duration);
  return theme.copyWith(
    colorScheme: theme.colorScheme.copyWith(
      primary: accent,
      onPrimary: Colors.black,
      primaryContainer: Color.alphaBlend(
        accent.withValues(alpha: 0.20),
        tokens.surfaceColor,
      ),
      onPrimaryContainer: accent,
      secondary: accent,
      onSecondary: Colors.black,
      secondaryContainer: Color.alphaBlend(
        accent.withValues(alpha: 0.20),
        tokens.surfaceColor,
      ),
      onSecondaryContainer: accent,
      surface: tokens.surfaceColor,
      surfaceContainerLowest: tokens.insetSurfaceColor,
      surfaceContainer: tokens.surfaceColor,
      surfaceContainerHigh: tokens.surfaceColor,
      surfaceContainerHighest: tokens.surfaceColor,
      onSurface: Colors.white,
      onSurfaceVariant: Colors.white70,
      outline: tokens.hairlineBorderColor,
      surfaceTint: Colors.transparent,
    ),
    focusColor: accent.withValues(alpha: 0.26),
    hoverColor: accent.withValues(alpha: 0.10),
    splashFactory: tokens.reduceMotion
        ? NoSplash.splashFactory
        : theme.splashFactory,
    filledButtonTheme: FilledButtonThemeData(
      style: withMotion(theme.filledButtonTheme.style),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: withMotion(theme.outlinedButtonTheme.style),
    ),
    textButtonTheme: TextButtonThemeData(
      style: withMotion(theme.textButtonTheme.style),
    ),
    expansionTileTheme: theme.expansionTileTheme.copyWith(
      expansionAnimationStyle: controlCenterAnimation(
        tokens,
        const Duration(milliseconds: 200),
      ),
    ),
    dialogTheme: theme.dialogTheme.copyWith(
      backgroundColor: tokens.surfaceColor,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
      ),
    ),
    progressIndicatorTheme: theme.progressIndicatorTheme.copyWith(
      color: accent,
    ),
  );
}

Future<T?> showControlCenterDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final tokens = VelaAppearanceScope.of(context);
  final theme = controlCenterTheme(context, tokens);
  final duration = controlCenterDuration(
    tokens,
    const Duration(milliseconds: 150),
  );
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black54,
    transitionDuration: duration,
    pageBuilder: (context, _, _) => SafeArea(
      child: VelaAppearanceScope(
        tokens: tokens,
        child: Theme(
          data: theme,
          child: Builder(builder: builder),
        ),
      ),
    ),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      if (tokens.reduceMotion || duration == Duration.zero) {
        return child;
      }
      final curve = animation.status == AnimationStatus.reverse
          ? Curves.easeInCubic
          : Curves.easeOutCubic;
      final curved = animation.drive(CurveTween(curve: curve));
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: curved.drive(Tween<double>(begin: 0.97, end: 1.0)),
          child: child,
        ),
      );
    },
  );
}

const _controlCenterDropdownTextStyle = TextStyle(
  fontSize: VelaTypographyTokens.label,
  fontWeight: FontWeight.w700,
  height: 1.25,
  letterSpacing: 0.0,
);

/// A selection control with a single-line trigger and a Material menu.
class ControlCenterDropdown<T> extends StatelessWidget {
  const ControlCenterDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.hint = '',
    this.label,
    this.selectedLabel,
  });

  final T? value;
  final List<ControlCenterOption<T>> items;
  final ValueChanged<T>? onChanged;
  final String hint;
  final String? label;
  final String? selectedLabel;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final selected = items.where((item) => item.value == value).firstOrNull;
    final display = selectedLabel ?? selected?.label ?? hint;
    final enabled = onChanged != null && items.any((item) => item.enabled);
    final style =
        OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          minimumSize: const Size.fromHeight(40),
          maximumSize: const Size.fromHeight(40),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: const RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
          foregroundColor: Colors.white,
          disabledForegroundColor: Colors.white54,
          textStyle: _controlCenterDropdownTextStyle,
        ).copyWith(
          animationDuration: controlCenterDuration(
            tokens,
            const Duration(milliseconds: 120),
          ),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled)
                ? tokens.insetSurfaceColor
                : tokens.surfaceColor,
          ),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) =>
                states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.pressed)
                ? accent.withValues(alpha: 0.12)
                : Colors.transparent,
          ),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: accent, width: 2);
            }
            if (states.contains(WidgetState.disabled)) {
              return BorderSide(color: tokens.hairlineBorderColor);
            }
            return BorderSide(
              color: Color.alphaBlend(Colors.white38, tokens.surfaceColor),
            );
          }),
        );
    return Semantics(
      label: label,
      child: OutlinedButton(
        style: style,
        onPressed: enabled ? () => _select(context) : null,
        child: Row(
          children: [
            Expanded(
              child: Text(
                display,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _controlCenterDropdownTextStyle.copyWith(
                  color: (!enabled || selected?.enabled == false)
                      ? Colors.white54
                      : Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.arrow_drop_down_rounded, size: 18),
          ],
        ),
      ),
    );
  }

  Future<void> _select(BuildContext context) async {
    final tokens = VelaAppearanceScope.of(context);
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final anchor = context.findRenderObject()! as RenderBox;
    final anchorRect = anchor.attached && anchor.hasSize
        ? anchor.localToGlobal(Offset.zero) & anchor.size
        : Offset.zero & const Size(200, 40);
    final overlaySize = overlay.size;
    final maxMenuWidth = math.min(560.0, overlaySize.width - 32);
    final selected = await showMenu<ControlCenterOption<T>>(
      context: context,
      // Anchor the menu directly under the trigger and let it grow to the
      // longest device/track label instead of truncating at the trigger width.
      position: RelativeRect.fromRect(anchorRect, Offset.zero & overlaySize),
      constraints: BoxConstraints(
        minWidth: math.min(anchorRect.width, maxMenuWidth),
        maxWidth: maxMenuWidth,
        maxHeight: math.min(420.0, overlaySize.height - 48),
      ),
      color: tokens.surfaceColor,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
      popUpAnimationStyle: controlCenterAnimation(
        tokens,
        const Duration(milliseconds: 180),
      ),
      items: [
        for (final item in items)
          PopupMenuItem(
            value: item,
            enabled: item.enabled,
            child: Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _controlCenterDropdownTextStyle.copyWith(
                color: !item.enabled
                    ? Colors.white54
                    : item.value == value
                    ? tokens.accentColor
                    : Colors.white,
              ),
            ),
          ),
      ],
    );
    if (context.mounted && selected != null) onChanged?.call(selected.value);
  }
}

extension DownloadHitLabel on DownloadHitSource {
  String get label => switch (this) {
    DownloadHitSource.mirror => '镜像',
    DownloadHitSource.officialDirect => '官方直连',
    DownloadHitSource.cache => '本地缓存',
  };
}

class ControlCenterOption<T> {
  const ControlCenterOption(this.value, this.label, {this.enabled = true});

  final T value;
  final String label;
  final bool enabled;
}

/// Overflow actions share the same menu surface and motion as selectors.
class ControlCenterActionMenu<T> extends StatelessWidget {
  const ControlCenterActionMenu({
    super.key,
    required this.tooltip,
    required this.onSelected,
    required this.itemBuilder,
    this.enabled = true,
    this.child,
  });

  final String tooltip;
  final ValueChanged<T> onSelected;
  final PopupMenuItemBuilder<T> itemBuilder;
  final bool enabled;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return PopupMenuButton<T>(
      tooltip: tooltip,
      onSelected: onSelected,
      itemBuilder: itemBuilder,
      enabled: enabled,
      color: tokens.surfaceColor,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
      popUpAnimationStyle: controlCenterAnimation(
        tokens,
        const Duration(milliseconds: 180),
      ),
      child: child,
    );
  }
}

class ControlCenterToggle extends StatelessWidget {
  const ControlCenterToggle({
    super.key,
    required this.value,
    required this.onChanged,
    this.switchKey,
    this.title,
    this.subtitle,
    this.contentPadding = EdgeInsets.zero,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Key? switchKey;
  final Widget? title;
  final Widget? subtitle;
  final EdgeInsetsGeometry contentPadding;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final duration = controlCenterDuration(tokens, kThemeChangeDuration);
    if (duration != Duration.zero) {
      if (title != null) {
        return Material(
          type: MaterialType.transparency,
          child: ListTileTheme.merge(
            titleTextStyle: controlCenterSettingLabel,
            subtitleTextStyle: controlCenterSecondaryText,
            child: SwitchListTile(
              key: switchKey,
              contentPadding: contentPadding,
              title: title,
              subtitle: subtitle,
              value: value,
              activeThumbColor: tokens.accentColor,
              activeTrackColor: tokens.accentColor.withValues(alpha: 0.40),
              onChanged: onChanged,
            ),
          ),
        );
      }
      return Switch(
        key: switchKey,
        value: value,
        activeThumbColor: tokens.accentColor,
        activeTrackColor: tokens.accentColor.withValues(alpha: 0.40),
        onChanged: onChanged,
      );
    }

    final track = _ControlCenterStaticSwitchTrack(
      value: value,
      enabled: onChanged != null,
      tokens: tokens,
    );

    if (title != null) {
      return Material(
        type: MaterialType.transparency,
        child: Semantics(
          toggled: value,
          child: ListTile(
            key: switchKey,
            contentPadding: contentPadding,
            title: title,
            subtitle: subtitle,
            titleTextStyle: controlCenterSettingLabel,
            subtitleTextStyle: controlCenterSecondaryText,
            // Mirrors the 60x40 box `SwitchListTile` gives its shrink-wrapped
            // switch so card height and title baseline stay identical to the
            // animated branch.
            trailing: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: track,
            ),
            enabled: onChanged != null,
            onTap: onChanged == null ? null : () => onChanged!(!value),
          ),
        ),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: Semantics(
        toggled: value,
        enabled: onChanged != null,
        child: InkWell(
          key: switchKey,
          onTap: onChanged == null ? null : () => onChanged!(!value),
          canRequestFocus: onChanged != null,
          customBorder: const StadiumBorder(),
          splashFactory: NoSplash.splashFactory,
          hoverColor: Colors.white.withValues(alpha: 0.04),
          highlightColor: Colors.transparent,
          focusColor: tokens.accentColor.withValues(alpha: 0.18),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: track,
          ),
        ),
      ),
    );
  }
}

/// Static M3 capsule switch: identical 52x32 geometry to the Material switch
/// but with no implicit animations, so Reduce Motion never starts a ticker.
class _ControlCenterStaticSwitchTrack extends StatelessWidget {
  const _ControlCenterStaticSwitchTrack({
    required this.value,
    required this.enabled,
    required this.tokens,
  });

  final bool value;
  final bool enabled;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final thumbColor = value
        ? (enabled ? tokens.accentColor : Colors.white38)
        : (enabled ? Colors.white54 : Colors.white24);
    return SizedBox(
      width: 52,
      height: 32,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: value
                    ? tokens.accentColor.withValues(alpha: 0.40)
                    : tokens.insetSurfaceColor,
                borderRadius: BorderRadius.circular(16),
                border: value
                    ? null
                    : Border.all(color: Colors.white38, width: 1.5),
              ),
            ),
          ),
          Positioned(
            top: value ? 4 : 8,
            left: value ? 24 : 8,
            child: Container(
              width: value ? 24 : 16,
              height: value ? 24 : 16,
              decoration: BoxDecoration(
                color: thumbColor,
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      ),
    );
  }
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
    final accent = VelaAppearanceScope.of(context).accentColor;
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
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(subtitle, style: controlCenterSecondaryText),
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
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      padding: padding,
      clipBehavior: clipBehavior,
      decoration: BoxDecoration(
        color: color ?? tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: borderColor ?? tokens.hairlineBorderColor),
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
              style: TextStyle(
                color: Colors.white70,
                fontSize: VelaTypographyTokens.title,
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
      style: controlCenterSettingLabel,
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
  });

  final String label;
  final String? description;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final caption = description;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: style),
        if (caption != null) ...[
          const SizedBox(height: 3),
          Text(caption, style: controlCenterSecondaryText),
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
    this.color,
    this.borderColor,
    this.card = true,
  });

  final String label;
  final String? description;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final Key? switchKey;
  final bool enabled;
  final Color? color;
  final Color? borderColor;
  final bool card;

  @override
  Widget build(BuildContext context) {
    final toggle = ControlCenterToggle(
      switchKey: switchKey,
      value: value,
      onChanged: enabled ? onChanged : null,
      title: Text(label),
      subtitle: description == null ? null : Text(description!),
      contentPadding: card
          ? const EdgeInsets.symmetric(horizontal: 14, vertical: 2)
          : EdgeInsets.zero,
    );
    if (!card) return toggle;
    return ControlCenterCard(
      padding: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: color,
      borderColor: borderColor,
      child: toggle,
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
    final accent = VelaAppearanceScope.of(context).accentColor;
    final caption = Text(label, style: controlCenterSecondaryText);
    final detail = Text(
      value.isEmpty ? 'n/a' : value,
      style: TextStyle(
        color: highlight ? accent : Colors.white,
        fontSize: VelaTypographyTokens.caption,
        height: 1.4,
        fontFamily: monospace ? 'Consolas' : null,
        fontFamilyFallback: monospace
            ? const ['Microsoft YaHei UI', 'sans-serif']
            : null,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: LayoutBuilder(
        builder: (context, constraints) =>
            constraints.maxWidth < labelWidth + 100
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [caption, detail],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: labelWidth, child: caption),
                  Expanded(child: detail),
                ],
              ),
      ),
    );
  }
}

bool showControlCenterProgress(BuildContext context, double? value) =>
    value != null || !VelaAppearanceScope.of(context).reduceMotion;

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
String formatControlCenterTransferBytes(int? bytes) {
  if (bytes == null || bytes < 0) return '未知';
  if (bytes == 0) return '0 B';
  return formatControlCenterBytes(bytes);
}
