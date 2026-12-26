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
  final onAccent = tokens.onAccentColor;
  final tonal = tokens.statusColors(accent);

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
    canvasColor: tokens.surfaceColor,
    cardColor: tokens.insetSurfaceColor,
    dividerColor: tokens.hairlineBorderColor,
    chipTheme: tokens.controlChipTheme(text),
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
        foregroundColor: stateColors(tonal.fg, tokens.textSecondaryColor),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return tokens.insetSurfaceColor;
          }
          return states.contains(WidgetState.selected)
              ? tonal.bg
              : tokens.controlFillColor;
        }),
        side: WidgetStatePropertyAll(
          BorderSide(color: tokens.hairlineBorderColor),
        ),
        shape: const WidgetStatePropertyAll(controlShape),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: stateColors(tonal.fg, tokens.surfaceColor.withAlpha(0)),
      checkColor: WidgetStatePropertyAll(tonal.bg),
      side: BorderSide(color: tokens.iconSecondaryColor, width: 2),
    ),
    radioTheme: RadioThemeData(
      fillColor: stateColors(tonal.fg, tokens.iconSecondaryColor),
    ),
    switchTheme: tokens.isLight
        ? theme.switchTheme.copyWith(
            thumbColor: stateColors(onAccent, tokens.textSecondaryColor),
            trackColor: stateColors(accent, tokens.controlHoverFillColor),
            trackOutlineColor: stateColors(accent, tokens.hairlineBorderColor),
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
      primary: accent,
      error: tokens.statusFg(danger),
      onPrimary: onAccent,
      primaryContainer: tonal.bg,
      onPrimaryContainer: tonal.fg,
      secondary: accent,
      onSecondary: onAccent,
      secondaryContainer: tonal.bg,
      onSecondaryContainer: tonal.fg,
      surface: tokens.surfaceColor,
      surfaceContainerLowest: tokens.insetSurfaceColor,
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
      style: withControlStyle(theme.outlinedButtonTheme.style).copyWith(
        foregroundColor: OutlinedButton.styleFrom(foregroundColor: tonal.fg)
            .foregroundColor,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: withControlStyle(theme.textButtonTheme.style).copyWith(
        foregroundColor: TextButton.styleFrom(foregroundColor: tonal.fg)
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
      color: accent,
    ),
  );
}
