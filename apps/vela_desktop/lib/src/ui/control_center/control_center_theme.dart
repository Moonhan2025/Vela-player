// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';

ThemeData buildControlCenterTheme(
  ThemeData theme,
  VelaVisualTokens tokens, {
  required TextTheme text,
  required Color danger,
  required Duration duration,
  required AnimationStyle expansion,
}) {
  final accent = tokens.accentColor;
  final actionAccent = tokens.actionAccentColor;
  final onActionAccent = tokens.onActionAccentColor;
  final tonal = tokens.statusColors(accent);
  final accentInk = tokens.isLight ? tokens.accentTextColor : tonal.fg;
  final selectedBg = tokens.isLight ? tokens.accentSelectedBgColor : tonal.bg;

  const controlShape = RoundedRectangleBorder(
    borderRadius: VelaVisualTokensFlutterX.controlRadius,
  );
  ButtonStyle withControlStyle(ButtonStyle? style) =>
      (style ?? const ButtonStyle()).copyWith(
        textStyle: WidgetStatePropertyAll(text.labelLarge),
        minimumSize: const WidgetStatePropertyAll(Size(64, 32)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        ),
        animationDuration: duration,
        shape: const WidgetStatePropertyAll<OutlinedBorder>(controlShape),
      );
  WidgetStateProperty<Color> stateColors(Color selected, Color normal) =>
      WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return tokens.textDisabledColor;
        }
        return states.contains(WidgetState.selected) ? selected : normal;
      });

  return theme.copyWith(
    canvasColor: tokens.isLight ? tokens.canvasColor : tokens.surfaceColor,
    cardColor: tokens.isLight ? tokens.surfaceColor : tokens.insetSurfaceColor,
    dividerColor: tokens.hairlineBorderColor,
    chipTheme: tokens.isLight
        ? tokens.controlChipTheme(text).copyWith(
            showCheckmark: false,
            backgroundColor: tokens.insetSurfaceColor,
            side: const BorderSide(style: BorderStyle.none),
          )
        : tokens.controlChipTheme(text),
    iconTheme: theme.iconTheme.copyWith(color: tokens.iconSecondaryColor),
    primaryIconTheme: theme.primaryIconTheme.copyWith(
      color: tokens.iconPrimaryColor,
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: tokens.iconSecondaryColor,
        disabledForegroundColor: tokens.textDisabledColor,
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        foregroundColor: stateColors(accentInk, tokens.textSecondaryColor),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return tokens.insetSurfaceColor;
          }
          return states.contains(WidgetState.selected)
              ? selectedBg
              : tokens.isLight
              ? tokens.insetSurfaceColor
              : tokens.controlFillColor;
        }),
        side: WidgetStatePropertyAll(
          tokens.isLight
              ? BorderSide.none
              : BorderSide(color: tokens.hairlineBorderColor),
        ),
        shape: const WidgetStatePropertyAll(controlShape),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: stateColors(
        tokens.isLight ? actionAccent : tonal.fg,
        tokens.surfaceColor.withAlpha(0),
      ),
      checkColor: WidgetStatePropertyAll(
        tokens.isLight ? onActionAccent : tonal.bg,
      ),
      side: BorderSide(color: tokens.iconSecondaryColor, width: 2),
    ),
    radioTheme: RadioThemeData(
      fillColor: stateColors(
        tokens.isLight ? actionAccent : tonal.fg,
        tokens.iconSecondaryColor,
      ),
    ),
    switchTheme: tokens.isLight
        ? theme.switchTheme.copyWith(
            thumbColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled)
                    ? tokens.textDisabledColor
                    : tokens.surfaceColor),
            trackColor: stateColors(actionAccent, tokens.controlHoverFillColor),
            trackOutlineColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.disabled)) {
                return tokens.hairlineBorderColor;
              }
              return states.contains(WidgetState.selected)
                  ? actionAccent
                  : tokens.surfaceColor.withAlpha(0);
            }),
          )
        : theme.switchTheme,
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
      errorStyle: text.bodySmall!.copyWith(color: tokens.statusFg(danger)),
    ),
    sliderTheme: theme.sliderTheme.copyWith(
      valueIndicatorTextStyle: text.bodySmall,
    ),
    colorScheme: theme.colorScheme.copyWith(
      brightness: tokens.isLight ? Brightness.light : Brightness.dark,
      primary: actionAccent,
      error: tokens.statusFg(danger),
      onPrimary: onActionAccent,
      primaryContainer: selectedBg,
      onPrimaryContainer: accentInk,
      secondary: actionAccent,
      onSecondary: onActionAccent,
      secondaryContainer: selectedBg,
      onSecondaryContainer: accentInk,
      surface: tokens.surfaceColor,
      surfaceContainerLowest: tokens.isLight
          ? tokens.canvasColor
          : tokens.insetSurfaceColor,
      surfaceContainerLow: tokens.controlFillColor,
      surfaceContainer: tokens.surfaceColor,
      surfaceContainerHigh: tokens.elevatedSurfaceColor,
      surfaceContainerHighest: tokens.controlHoverFillColor,
      onSurface: tokens.textPrimaryColor,
      onSurfaceVariant: tokens.textSecondaryColor,
      outline: tokens.hairlineBorderColor,
      outlineVariant: tokens.hairlineBorderColor,
      surfaceTint: tokens.surfaceColor.withAlpha(0),
    ),
    disabledColor: tokens.textDisabledColor,
    focusColor: actionAccent.withValues(alpha: tokens.isLight ? 0.22 : 0.26),
    hoverColor: tokens.accentHoverBgColor,
    splashFactory: tokens.reduceMotion
        ? NoSplash.splashFactory
        : theme.splashFactory,
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: withControlStyle(theme.elevatedButtonTheme.style).copyWith(
        elevation: tokens.isLight ? const WidgetStatePropertyAll(0) : null,
        backgroundColor: tokens.isLight
            ? WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled)
                    ? tokens.insetSurfaceColor
                    : actionAccent)
            : null,
        foregroundColor: tokens.isLight
            ? WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled)
                    ? tokens.textDisabledColor
                    : onActionAccent)
            : null,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: withControlStyle(theme.filledButtonTheme.style).copyWith(
        backgroundColor: tokens.isLight
            ? WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) {
                  return tokens.insetSurfaceColor;
                }
                if (states.contains(WidgetState.hovered)) {
                  return actionAccent.withValues(alpha: 0.92);
                }
                return actionAccent;
              })
            : null,
        foregroundColor: tokens.isLight
            ? WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.disabled)
                    ? tokens.textDisabledColor
                    : onActionAccent)
            : null,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: withControlStyle(theme.outlinedButtonTheme.style).copyWith(
        foregroundColor: OutlinedButton.styleFrom(foregroundColor: accentInk)
            .foregroundColor,
        side: tokens.isLight
            ? WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.focused)
                    ? BorderSide(color: actionAccent, width: 1.5)
                    : BorderSide(color: tokens.hairlineBorderColor))
            : null,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: withControlStyle(theme.textButtonTheme.style).copyWith(
        foregroundColor: TextButton.styleFrom(foregroundColor: accentInk)
            .foregroundColor,
      ),
    ),
    expansionTileTheme: theme.expansionTileTheme.copyWith(
      expansionAnimationStyle: expansion,
    ),
    dialogTheme: theme.dialogTheme.copyWith(
      backgroundColor: tokens.surfaceColor,
      surfaceTintColor: tokens.surfaceColor.withAlpha(0),
      shape: const RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
      ),
    ),
    progressIndicatorTheme: theme.progressIndicatorTheme.copyWith(
      color: actionAccent,
    ),
  );
}
