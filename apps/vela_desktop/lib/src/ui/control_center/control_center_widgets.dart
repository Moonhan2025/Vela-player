import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../motion/vela_spring_motion.dart';

// Public const seeds for const callers. Resolve status colors before painting.
const Color kControlCenterWarning = Color(0xFFFFB74D);
const Color kControlCenterDanger = Color(0xFFFF5252);
const controlCenterSettingLabel = TextStyle(
  fontSize: 14,
  fontWeight: FontWeight.w500,
  height: 20 / 14,
);
const controlCenterSecondaryText = TextStyle(
  color: Color(0xff797979), // Legacy standalone style. Panes use bodySmall.
  fontSize: VelaTypographyTokens.label,
  height: 18 / 12,
  fontWeight: FontWeight.w400,
);

/// Scoped to the control center so app fonts and their fallback chains survive
/// Material defaults that replace the surrounding DefaultTextStyle.
TextTheme controlCenterTextTheme(BuildContext context) {
  return _controlText(context, VelaAppearanceScope.of(context));
}

TextTheme _controlText(BuildContext context, VelaVisualTokens tokens) {
  final theme = Theme.of(context).textTheme.apply(
    bodyColor: tokens.textPrimaryColor, displayColor: tokens.textPrimaryColor,
  );
  final base = theme.bodyMedium!;
  final input = base.copyWith(
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );
  final heading = input.copyWith(fontWeight: FontWeight.w600);
  final control = input.copyWith(fontWeight: FontWeight.w500);
  final row = input.merge(controlCenterSettingLabel);
  final description = input.merge(controlCenterSecondaryText)
      .copyWith(color: tokens.textSecondaryColor);
  return theme.copyWith(
    titleLarge: heading.copyWith(fontSize: 20, height: 28 / 20),
    titleMedium: heading.copyWith(fontSize: 16, height: 24 / 16),
    titleSmall: row,
    bodyLarge: input,
    bodyMedium: input,
    bodySmall: description,
    labelLarge: control,
    labelMedium: control,
    labelSmall: description,
  );
}

/// The route's bucket must never retain proxy URLs after the panel closes.
PageStorageBucket? controlCenterDrafts(BuildContext context) {
  final storage = context.findAncestorWidgetOfExactType<PageStorage>();
  return storage?.key == const ValueKey('control-center-drafts')
      ? storage!.bucket
      : null;
}

TextEditingController controlCenterDraftController(
  BuildContext context,
  Object identifier,
  String Function() readSavedValue,
) {
  final initial = readSavedValue();
  final bucket = controlCenterDrafts(context);
  final saved = bucket?.readState(context, identifier: identifier);
  final controller = TextEditingController(
    text: saved is (String, String) && saved.$1 == initial ? saved.$2 : initial,
  );
  if (bucket != null) {
    var previous = controller.text;
    controller.addListener(() {
      if (controller.text == previous) return;
      previous = controller.text;
      bucket.writeState(
        context,
        (readSavedValue(), previous),
        identifier: identifier,
      );
    });
  }
  return controller;
}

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
  final text = _controlText(context, tokens);
  final accent = tokens.accentColor;
  final onAccent = tokens.onAccentColor;
  final tonal = tokens.statusColors(accent);
  final duration = controlCenterDuration(tokens, kThemeChangeDuration);
  const controlShape = RoundedRectangleBorder(
    borderRadius: VelaVisualTokensFlutterX.controlRadius,
  );
  ButtonStyle withControlStyle(ButtonStyle? style) => (style ?? const ButtonStyle())
      .copyWith(
        textStyle: WidgetStatePropertyAll(text.labelLarge),
        minimumSize: const WidgetStatePropertyAll(Size(64, 32)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        ),
        animationDuration: duration,
        shape: const WidgetStatePropertyAll<OutlinedBorder>(controlShape),
      );
  return theme.copyWith(
    textTheme: text,
    listTileTheme: theme.listTileTheme.copyWith(
      titleTextStyle: text.titleSmall,
      subtitleTextStyle: text.bodySmall,
    ),
    inputDecorationTheme: theme.inputDecorationTheme.copyWith(
      labelStyle: text.bodyMedium,
      floatingLabelStyle: text.bodyMedium,
      hintStyle: text.bodyMedium!.copyWith(color: tokens.textMutedColor),
      helperStyle: text.bodySmall,
      errorStyle: text.bodySmall!.copyWith(color: tokens.statusFg(kControlCenterDanger)),
    ),
    sliderTheme: theme.sliderTheme.copyWith(
      valueIndicatorTextStyle: text.bodySmall,
    ),
    colorScheme: theme.colorScheme.copyWith(
      brightness: tokens.isLight ? Brightness.light : Brightness.dark,
      primary: accent,
      error: tokens.statusFg(kControlCenterDanger),
      onPrimary: onAccent,
      primaryContainer: tonal.bg,
      onPrimaryContainer: tonal.fg,
      secondary: accent,
      onSecondary: onAccent,
      secondaryContainer: tonal.bg,
      onSecondaryContainer: tonal.fg,
      surface: tokens.surfaceColor,
      surfaceContainerLowest: tokens.insetSurfaceColor,
      surfaceContainer: tokens.surfaceColor,
      surfaceContainerHigh: tokens.surfaceColor,
      surfaceContainerHighest: tokens.surfaceColor,
      onSurface: tokens.textPrimaryColor,
      onSurfaceVariant: tokens.textSecondaryColor,
      outline: tokens.hairlineBorderColor,
      surfaceTint: tokens.surfaceColor.withAlpha(0),
    ),
    disabledColor: tokens.textMutedColor,
    focusColor: accent.withValues(alpha: 0.26),
    hoverColor: accent.withValues(alpha: 0.10),
    splashFactory: tokens.reduceMotion
        ? NoSplash.splashFactory
        : theme.splashFactory,
    filledButtonTheme: FilledButtonThemeData(
      style: withControlStyle(theme.filledButtonTheme.style),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: withControlStyle(theme.outlinedButtonTheme.style),
    ),
    textButtonTheme: TextButtonThemeData(
      style: withControlStyle(theme.textButtonTheme.style).copyWith(
        foregroundColor: TextButton.styleFrom(foregroundColor: tonal.fg).foregroundColor,
      ),
    ),
    expansionTileTheme: theme.expansionTileTheme.copyWith(
      expansionAnimationStyle: controlCenterAnimation(
        tokens,
        const Duration(milliseconds: 200),
      ),
    ),
    dialogTheme: theme.dialogTheme.copyWith(
      backgroundColor: tokens.surfaceColor,
      surfaceTintColor: tokens.surfaceColor.withAlpha(0),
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
    barrierColor: tokens.scrimColor,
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
          minimumSize: const Size.fromHeight(32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: const RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
          foregroundColor: tokens.textPrimaryColor,
          disabledForegroundColor: tokens.textMutedColor,
          textStyle: controlCenterTextTheme(context).labelLarge!,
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
                : tokens.surfaceColor.withAlpha(0),
          ),
          side: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.focused)) {
              return BorderSide(color: accent, width: 2);
            }
            if (states.contains(WidgetState.disabled)) {
              return BorderSide(color: tokens.hairlineBorderColor);
            }
            return BorderSide(color: tokens.textDisabledColor);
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
                style: controlCenterTextTheme(context).labelLarge!.copyWith(
                  color: (!enabled || selected?.enabled == false)
                      ? tokens.textMutedColor
                      : tokens.textPrimaryColor,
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
    final labelStyle = controlCenterTextTheme(context).labelLarge!;
    final selectedColor = tokens.focusRingColor;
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
      color: tokens.surfaceColor.withAlpha(0),
      elevation: 0,
      menuPadding: EdgeInsets.zero,
      surfaceTintColor: tokens.surfaceColor.withAlpha(0),
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
      popUpAnimationStyle: controlCenterAnimation(
        tokens,
        const Duration(milliseconds: 180),
      ),
      items: [
        _SelectionPopover<T>(
          VelaAppearanceScope(
            tokens: tokens,
            child: VelaAnchoredSpringPopover(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              child: Material(
                type: MaterialType.transparency,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final item in items)
                      PopupMenuItem(
                        value: item,
                        enabled: item.enabled,
                        child: Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: labelStyle.copyWith(
                            color: !item.enabled
                                ? tokens.textMutedColor
                                : item.value == value
                                ? selectedColor
                                : tokens.textPrimaryColor,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
    if (context.mounted && selected != null) onChanged?.call(selected.value);
  }
}

class _SelectionPopover<T> extends PopupMenuEntry<ControlCenterOption<T>> {
  const _SelectionPopover(this.child);
  final Widget child;
  @override
  double get height => kMinInteractiveDimension;
  @override
  bool represents(ControlCenterOption<T>? value) => false;
  @override
  State<_SelectionPopover<T>> createState() => _SelectionPopoverState<T>();
}

class _SelectionPopoverState<T> extends State<_SelectionPopover<T>> {
  @override
  Widget build(BuildContext context) => widget.child;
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
      surfaceTintColor: tokens.surfaceColor.withAlpha(0),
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
    final reduced = VelaMotionPolicy.of(context).reduced;
    final caption = subtitle == null
        ? null
        : Padding(padding: const EdgeInsets.only(top: 4), child: subtitle);
    final track = _ControlCenterSwitchTrack(
      value: value,
      enabled: onChanged != null,
      tokens: tokens,
    );
    if (!reduced) {
      // Keep Material drag, focus and semantics under the spring thumb.
      final clear = WidgetStatePropertyAll(tokens.surfaceColor.withAlpha(0));
      return SwitchTheme(
        data: SwitchTheme.of(context).copyWith(
          trackColor: clear,
          trackOutlineColor: clear,
          overlayColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.focused) ? tokens.controlActiveFillColor : clear.value),
          splashRadius: 0,
        ),
        child: Stack(
          alignment: AlignmentDirectional.centerEnd,
          children: [
            if (title != null)
              Material(
                type: MaterialType.transparency,
                child: ListTileTheme.merge(
                  titleAlignment: ListTileTitleAlignment.center,
                  titleTextStyle: controlCenterTextTheme(context).titleSmall,
                  subtitleTextStyle: controlCenterTextTheme(context).bodySmall,
                  child: SwitchListTile(
                    key: switchKey,
                    activeThumbColor: tokens.accentColor,
                    thumbColor: clear,
                    contentPadding: contentPadding,
                    title: title,
                    subtitle: caption,
                    value: value,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: onChanged,
                  ),
                ),
              )
            else
              Switch(
                key: switchKey,
                activeThumbColor: tokens.accentColor,
                thumbColor: clear,
                value: value,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onChanged: onChanged,
              ),
            Positioned.fill(
              child: IgnorePointer(
                child: Padding(
                  padding: title == null ? EdgeInsets.zero : contentPadding,
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: track,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (title != null) {
      return Material(
        type: MaterialType.transparency,
        child: Semantics(
          toggled: value,
          child: ListTile(
            key: switchKey,
            contentPadding: contentPadding,
            title: title,
            subtitle: caption,
            titleTextStyle: controlCenterTextTheme(context).titleSmall,
            subtitleTextStyle: controlCenterTextTheme(context).bodySmall,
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
          hoverColor: tokens.controlHoverFillColor,
          highlightColor: tokens.surfaceColor.withAlpha(0),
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

/// M3 matte capsule switch: identical 52x32 geometry to the Material
/// switch, zero glow shadows, and no implicit animations under Reduce Motion.
class _ControlCenterSwitchTrack extends StatelessWidget {
  const _ControlCenterSwitchTrack({
    required this.value,
    required this.enabled,
    required this.tokens,
  });

  final bool value;
  final bool enabled;
  final VelaVisualTokens tokens;

  @override
  Widget build(BuildContext context) {
    final active = tokens.statusColors(tokens.accentColor);
    final thumb = enabled
        ? (value ? active.fg : tokens.textSecondaryColor)
        : tokens.textDisabledColor;
    final border = enabled
        ? (value ? active.border : tokens.iconMutedColor)
        : tokens.hairlineBorderColor;
    return SizedBox(
      width: 52,
      height: 32,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: value && enabled ? active.bg : tokens.insetSurfaceColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: border),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: value ? 4 : 8),
          child: VelaSpringSwitchThumb(
            value: value,
            child: Container(
              width: value ? 24 : 16,
              height: value ? 24 : 16,
              decoration: BoxDecoration(color: thumb, shape: BoxShape.circle),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shared scroll body: 680px reading width, top-centered, never shrinks the
/// 680px content area by double-subtracting horizontal padding.
class ControlCenterPanelBody extends StatelessWidget {
  const ControlCenterPanelBody({
    super.key,
    required this.children,
    this.maxWidth = 680,
    this.embedded = false,
    this.padding = const EdgeInsets.fromLTRB(22, 18, 22, 26),
  });

  final List<Widget> children;
  final double maxWidth;
  final bool embedded;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
    if (embedded) return content;
    return SingleChildScrollView(
      padding: padding,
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
    final accent = VelaAppearanceScope.of(context).focusRingColor;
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
                style: controlCenterTextTheme(context).titleLarge,
              ),
              const SizedBox(height: 4),
              Text(subtitle, style: controlCenterTextTheme(context).bodySmall),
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
    this.padding = const EdgeInsets.all(16),
    this.color,
    this.borderColor,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;
  final Color? borderColor;
  final Clip clipBehavior;

  static Widget grouped({
    Key? key,
    required List<Widget> children,
    Color? color,
    Color? borderColor,
    EdgeInsetsGeometry padding = EdgeInsets.zero,
    EdgeInsetsGeometry? rowPadding,
  }) => ControlCenterGroupedCard(
    key: key,
    color: color,
    borderColor: borderColor,
    padding: padding,
    rowPadding: rowPadding,
    children: children,
  );

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Container(
      padding: padding,
      clipBehavior: clipBehavior,
      decoration: BoxDecoration(
        color: color ?? (tokens.isLight ? tokens.cardSurfaceColor : tokens.insetSurfaceColor),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: borderColor ?? tokens.hairlineBorderColor),
      ),
      child: child,
    );
  }
}

/// Grouped card with inset hairline dividers between rows.
class ControlCenterGroupedCard extends StatelessWidget {
  const ControlCenterGroupedCard({
    super.key,
    required this.children,
    this.color,
    this.borderColor,
    this.padding = EdgeInsets.zero,
    this.rowPadding,
  });

  final List<Widget> children;
  final Color? color;
  final Color? borderColor;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? rowPadding;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final spaced = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        spaced.add(
          Divider(indent: 16, height: 1, thickness: 1, color: tokens.hairlineBorderColor),
        );
      }
      final item = children[i];
      spaced.add(
        rowPadding != null ? Padding(padding: rowPadding!, child: item) : item,
      );
    }
    return ControlCenterCard(
      padding: padding,
      clipBehavior: Clip.antiAlias,
      color: color,
      borderColor: borderColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: spaced,
      ),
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
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: controlCenterTextTheme(context).titleMedium,
            ),
          ),
          if (trailing != null) Flexible(child: trailing!),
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
      style: controlCenterTextTheme(context).titleSmall!,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 360 * MediaQuery.textScalerOf(context).scale(14) / 14) {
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
          const SizedBox(height: 4),
          Text(caption, style: controlCenterTextTheme(context).bodySmall),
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
    this.contentPadding,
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
  final EdgeInsetsGeometry? contentPadding;

  @override
  Widget build(BuildContext context) {
    final effectivePadding = contentPadding ??
        (card
            ? const EdgeInsets.symmetric(horizontal: 16, vertical: 2)
            : EdgeInsets.zero);
    final toggle = ControlCenterToggle(
      switchKey: switchKey,
      value: value,
      onChanged: enabled ? onChanged : null,
      title: Text(label),
      subtitle: description == null ? null : Text(description!),
      contentPadding: effectivePadding,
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
    this.valueWidth = 86,
    this.description,
    this.enabled = true,
    this.divisions,
    this.sliderLabel,
    this.onChangeEnd,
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
  final double valueWidth;
  final String? description;
  final bool enabled;
  final int? divisions;
  final String? sliderLabel;
  final ValueChanged<double>? onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final clamped = value.clamp(min, max).toDouble();
    final accent = activeColor ?? VelaAppearanceScope.of(context).accentColor;
    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: accent,
        thumbColor: accent,
        inactiveTrackColor: VelaAppearanceScope.of(context).controlHoverFillColor,
        overlayColor: accent.withValues(alpha: 0.14),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
        trackHeight: 3,
      ),
      child: Slider(
        key: sliderKey,
        value: clamped,
        min: min,
        max: max,
        divisions: divisions,
        label: sliderLabel,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        onChanged: enabled ? onChanged : null,
        onChangeEnd: enabled ? onChangeEnd : null,
      ),
    );
    final scaledWidth = valueWidth * MediaQuery.textScalerOf(context).scale(12) / 12;
    final valueText = SizedBox(
      width: scaledWidth,
      child: Text(
        displayValue,
        textAlign: TextAlign.right,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: controlCenterTextTheme(context).bodySmall!.copyWith(
          color: VelaAppearanceScope.of(context).textMutedColor,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
    final labelWidget = _SettingLabel(
      label: label,
      description: description,
      style: controlCenterTextTheme(context).titleSmall!,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < labelWidth + scaledWidth + 48) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(child: labelWidget),
                    const SizedBox(width: 8),
                    Flexible(child: valueText),
                  ],
                ),
                slider,
              ],
            );
          }
          return Row(
            children: <Widget>[
              SizedBox(width: labelWidth, child: labelWidget),
              Expanded(child: slider),
              valueText,
            ],
          );
        },
      ),
    );
  }
}

enum ControlCenterActionVariant {
  primary,
  secondary,
  tonal,
  danger,
  warning,
  text,
}

/// Unified 8px-radius action button respecting dynamic `onAccentColor` contrast.
class ControlCenterActionButton extends StatelessWidget {
  const ControlCenterActionButton({
    super.key,
    this.buttonKey,
    required this.label,
    required this.onPressed,
    this.icon,
    this.variant = ControlCenterActionVariant.secondary,
    this.foregroundColor,
    this.backgroundColor,
    this.borderColor,
    this.padding,
    this.minimumSize,
  });

  final Key? buttonKey;
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final ControlCenterActionVariant variant;
  final Color? foregroundColor;
  final Color? backgroundColor;
  final Color? borderColor;
  final EdgeInsetsGeometry? padding;
  final Size? minimumSize;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final duration = controlCenterDuration(tokens, kThemeChangeDuration);
    const shape = RoundedRectangleBorder(
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
    );
    final labelWidget = Text(label);
    final iconWidget = icon == null ? null : Icon(icon, size: 16);

    switch (variant) {
      case ControlCenterActionVariant.primary:
        final style = FilledButton.styleFrom(
          disabledForegroundColor: tokens.textMutedColor,
          backgroundColor: backgroundColor ?? tokens.accentColor,
          foregroundColor: foregroundColor ?? tokens.onAccentColor,
          padding: padding,
          minimumSize: minimumSize,
          shape: shape,
        ).copyWith(animationDuration: duration);
        return FilledButton.icon(
          key: buttonKey,
          style: style,
          onPressed: onPressed,
          icon: iconWidget,
          label: labelWidget,
        );
      case ControlCenterActionVariant.tonal:
        final style = FilledButton.styleFrom(
          disabledForegroundColor: tokens.textMutedColor,
          backgroundColor:
              backgroundColor ?? tokens.statusBg(tokens.accentColor),
          foregroundColor: foregroundColor ?? tokens.focusRingColor,
          padding: padding,
          minimumSize: minimumSize,
          shape: shape,
        ).copyWith(animationDuration: duration);
        return FilledButton.tonalIcon(
          key: buttonKey,
          style: style,
          onPressed: onPressed,
          icon: iconWidget,
          label: labelWidget,
        );
      case ControlCenterActionVariant.secondary:
      case ControlCenterActionVariant.danger:
      case ControlCenterActionVariant.warning:
        final defaultFg = switch (variant) {
          ControlCenterActionVariant.danger => tokens.statusFg(kControlCenterDanger),
          ControlCenterActionVariant.warning => tokens.statusFg(kControlCenterWarning),
          _ => tokens.textSecondaryColor,
        };
        final defaultBorder = switch (variant) {
          ControlCenterActionVariant.danger =>
            tokens.statusBorder(kControlCenterDanger),
          ControlCenterActionVariant.warning =>
            tokens.statusBorder(kControlCenterWarning),
          _ => tokens.hairlineBorderColor,
        };
        final style = OutlinedButton.styleFrom(
          disabledForegroundColor: tokens.textMutedColor,
          foregroundColor: foregroundColor ?? defaultFg,
          backgroundColor: backgroundColor,
          side: BorderSide(color: borderColor ?? defaultBorder),
          padding: padding,
          minimumSize: minimumSize,
          shape: shape,
        ).copyWith(animationDuration: duration);
        return OutlinedButton.icon(
          key: buttonKey,
          style: style,
          onPressed: onPressed,
          icon: iconWidget,
          label: labelWidget,
        );
      case ControlCenterActionVariant.text:
        final style = TextButton.styleFrom(
          disabledForegroundColor: tokens.textMutedColor,
          foregroundColor: foregroundColor ?? tokens.focusRingColor,
          backgroundColor: backgroundColor,
          padding: padding,
          minimumSize: minimumSize,
          shape: shape,
        ).copyWith(animationDuration: duration);
        return TextButton.icon(
          key: buttonKey,
          style: style,
          onPressed: onPressed,
          icon: iconWidget,
          label: labelWidget,
        );
    }
  }
}

/// Unified 8px-radius single/multi-line text field for control center panes.
class ControlCenterTextField extends StatelessWidget {
  const ControlCenterTextField({
    super.key,
    this.fieldKey,
    this.controller,
    this.focusNode,
    this.enabled = true,
    this.readOnly = false,
    this.autocorrect = true,
    this.hintText,
    this.labelText,
    this.helperText,
    this.errorText,
    this.errorMaxLines,
    this.maxLines = 1,
    this.minLines,
    this.monospace = false,
    this.textInputAction,
    this.suffixIcon,
    this.suffixIconConstraints,
    this.onChanged,
    this.onSubmitted,
    this.outline = false,
  });

  final Key? fieldKey;
  final TextEditingController? controller;
  final FocusNode? focusNode;
  final bool enabled;
  final bool readOnly;
  final bool autocorrect;
  final String? hintText;
  final String? labelText;
  final String? helperText;
  final String? errorText;
  final int? errorMaxLines;
  final int? maxLines;
  final int? minLines;
  final bool monospace;
  final TextInputAction? textInputAction;
  final Widget? suffixIcon;
  final BoxConstraints? suffixIconConstraints;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool outline;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final type = controlCenterTextTheme(context);
    final textStyle = type.bodyMedium!.copyWith(
      color: enabled ? tokens.textPrimaryColor : tokens.textMutedColor,
      fontFeatures: monospace ? const [FontFeature.tabularFigures()] : null,
    );
    final border = OutlineInputBorder(
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      borderSide: BorderSide(color: tokens.hairlineBorderColor),
    );
    final field = TextField(
      key: fieldKey,
      controller: controller,
      focusNode: focusNode,
      enabled: enabled,
      readOnly: readOnly,
      autocorrect: autocorrect,
      maxLines: maxLines,
      minLines: minLines,
      textInputAction: textInputAction,
      textAlignVertical: outline ? null : TextAlignVertical.center,
      cursorColor: tokens.accentColor,
      style: textStyle,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      decoration: InputDecoration(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        filled: outline ? true : null,
        fillColor: outline ? tokens.insetSurfaceColor : null,
        labelText: labelText,
        labelStyle: type.bodyMedium,
        floatingLabelStyle: type.bodyMedium,
        helperText: helperText,
        helperStyle: type.bodySmall,
        helperMaxLines: 3,
        errorText: errorText,
        errorMaxLines: errorMaxLines,
        errorStyle: type.bodySmall!.copyWith(color: tokens.statusFg(kControlCenterDanger)),
        hintText: hintText,
        hintStyle: type.bodyMedium!.copyWith(color: tokens.textMutedColor),
        border: outline ? border : InputBorder.none,
        enabledBorder: outline ? border : null,
        focusedBorder: outline
            ? border.copyWith(borderSide: BorderSide(color: tokens.accentColor, width: 1.5))
            : null,
        suffixIcon: suffixIcon,
        suffixIconConstraints: suffixIconConstraints,
      ),
    );
    if (outline) return field;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: field,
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
    final tokens = VelaAppearanceScope.of(context);
    final caption = Text(label, style: controlCenterTextTheme(context).bodySmall);
    final detail = Text(
      value.isEmpty ? 'n/a' : value,
      style: controlCenterTextTheme(context).bodySmall!.copyWith(
        color: highlight ? tokens.focusRingColor : tokens.textPrimaryColor,
        fontFeatures: monospace ? const [FontFeature.tabularFigures()] : null,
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
                  const SizedBox(width: 12),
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
