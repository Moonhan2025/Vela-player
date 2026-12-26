// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

extension VelaVisualTokensFlutterX on VelaVisualTokens {
  Color get accentColor => Color(accentArgb);
  Color get onAccentColor => Color(onAccentArgb);
  Color get accentSoftColor => Color(accentSoftArgb);
  Color get stageMaskColor => Color(stageMaskArgb);
  Color get surfaceColor => Color(surfaceArgb);
  Color get insetSurfaceColor => Color(insetSurfaceArgb);
  Color get overlaySurfaceColor => oledPureBlack
      ? const Color(0xF0000000)
      : surfaceColor.withValues(alpha: 0.94);

  Color get canvasColor => Color(canvasArgb);
  Color get sidebarSurfaceColor => oledPureBlack
      ? canvasColor
      : isLight
      ? Color(sidebarSurfaceArgb)
      : const Color(0xFF151821);
  Color get elevatedSurfaceColor => Color(elevatedSurfaceArgb);
  Color get cardSurfaceColor => isLight ? elevatedSurfaceColor : surfaceColor;
  Color get pillSurfaceColor => sidebarSurfaceColor;
  Color get controlFillColor => textPrimaryColor.withValues(alpha: .06);
  Color get controlHoverFillColor => textPrimaryColor.withValues(alpha: .11);
  Color get controlActiveFillColor => accentColor.withValues(alpha: .16);
  Color get subtleDividerColor => hairlineBorderColor;
  Color get scrimColor => const Color(0x87000000);
  Color get curtainColor =>
      isLight ? const Color(0xFF0A0B0F) : const Color(0xFF000000);
  Color get specularHighlightColor => Color(specularHighlightArgb);
  Color get cardInnerBorderColor => Color(cardInnerBorderArgb);
  Color get shadowTintColor => Color(shadowTintArgb);
  List<Color> get ambientColors =>
      ambientBlobColors.map(Color.new).toList(growable: false);
  Border get overlayBorder => Border.all(
    color: oledPureBlack
        ? const Color(0x66FFFFFF)
        : isLight
        ? hairlineBorderColor
        : const Color(0x30FFFFFF),
  );
  Color get textPrimaryColor => Color(textPrimaryArgb);
  Color get textSecondaryColor => Color(textSecondaryArgb);
  Color get textMutedColor => Color(textMutedArgb);
  Color get textDisabledColor => textPrimaryColor.withValues(alpha: .38);
  Color get iconPrimaryColor => textPrimaryColor;
  Color get iconSecondaryColor => textSecondaryColor;
  Color get iconMutedColor => textMutedColor;
  Color get focusRingColor => statusFg(accentColor);

  ButtonStyle get workspaceActionStyle => TextButton.styleFrom(
    // Leave contrast headroom for hover over the translucent probe sheet.
    foregroundColor: isLight
        ? Color.lerp(focusRingColor, textPrimaryColor, .18)
        : accentColor,
    disabledForegroundColor: textDisabledColor,
    overlayColor: accentColor,
  );

  Widget workspaceActions(Widget child) {
    final style = workspaceActionStyle;
    return TextButtonTheme(
      data: TextButtonThemeData(style: style),
      child: OutlinedButtonTheme(
        data: OutlinedButtonThemeData(style: style),
        child: child,
      ),
    );
  }

  Color get dangerColor => const Color(0xFFC42B1C);
  Color get brandCoolColor => Color(VelaAccentPalette.skyCyan.softArgb);
  Color get brandVioletColor =>
      Color(VelaAccentPalette.indigoViolet.primaryArgb);
  Color get playbackForeground => const Color(0xFFFFFFFF);

  List<BoxShadow> get cardDropShadows => oledPureBlack
      ? const []
      : [
          BoxShadow(
            color: shadowTintColor,
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ];
  List<BoxShadow> get elevatedDropShadows => oledPureBlack
      ? const []
      : [
          BoxShadow(
            color: shadowTintColor,
            blurRadius: 22,
            offset: const Offset(0, 6),
          ),
        ];

  BoxDecoration glassRimDecoration(BorderRadius radius) => BoxDecoration(
    color: sidebarSurfaceColor,
    borderRadius: radius,
    border: oledPureBlack
        ? overlayBorder
        : Border.all(color: cardInnerBorderColor),
    boxShadow: cardDropShadows,
  );

  BoxDecoration? get navigationHighlight => oledPureBlack
      ? null
      : BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          border: Border(top: BorderSide(color: specularHighlightColor)),
        );

  Color statusBg(Color seed) =>
      Color.alphaBlend(seed.withValues(alpha: .12), cardSurfaceColor);
  Color statusFg(Color seed) {
    final background = statusBg(seed).toARGB32();
    // The same ink is used on solid badges and on translucent video popovers.
    final dimmest = isLight
        ? Color.alphaBlend(overlaySurfaceColor, const Color(0xFF000000)).toARGB32()
        : null;
    final base = seed.withValues(alpha: 1);
    for (var step = 0; step <= 10; step++) {
      final color = Color.lerp(base, textPrimaryColor, step / 10)!;
      final ink = color.toARGB32();
      if (wcagContrastRatio(ink, background) >= 4.5 &&
          (dimmest == null || wcagContrastRatio(ink, dimmest) >= 4.5)) {
        return color;
      }
    }
    return textPrimaryColor;
  }

  Color statusBorder(Color seed) =>
      Color.lerp(statusFg(seed), statusBg(seed), .13)!;
  ({Color fg, Color bg, Color border}) statusColors(Color seed) =>
      (fg: statusFg(seed), bg: statusBg(seed), border: statusBorder(seed));
  ChipThemeData controlChipTheme(TextTheme text) {
    final badge = statusColors(accentColor);
    return ChipThemeData(
      backgroundColor: controlFillColor,
      selectedColor: badge.bg,
      secondarySelectedColor: badge.bg,
      disabledColor: insetSurfaceColor,
      checkmarkColor: badge.fg,
      labelStyle: text.bodyMedium!.copyWith(color: textPrimaryColor),
      secondaryLabelStyle: text.bodyMedium!.copyWith(
        color: badge.fg,
        fontWeight: FontWeight.w600,
      ),
      side: BorderSide(color: hairlineBorderColor),
      shape: const RoundedRectangleBorder(borderRadius: controlRadius),
    );
  }

  /// Opaque ChoiceChip styling safe under the dark root MaterialApp theme.
  ChoiceChip choiceChip({
    Key? key,
    required String label,
    required bool selected,
    required ValueChanged<bool>? onSelected,
    ChipAnimationStyle? animationStyle,
    bool showCheckmark = true,
    double? fontSize,
    VisualDensity? visualDensity,
    MaterialTapTargetSize? tapTargetSize,
  }) {
    final badge = statusColors(accentColor);
    return ChoiceChip(
      key: key,
      label: Text(label),
      selected: selected,
      showCheckmark: showCheckmark,
      visualDensity: visualDensity,
      materialTapTargetSize: tapTargetSize,
      chipAnimationStyle: animationStyle,
      backgroundColor: cardSurfaceColor,
      selectedColor: badge.bg,
      disabledColor: insetSurfaceColor,
      checkmarkColor: badge.fg,
      side: BorderSide(color: selected ? badge.border : hairlineBorderColor),
      labelStyle: TextStyle(
        fontSize: fontSize,
        color: selected ? badge.fg : textPrimaryColor,
      ),
      onSelected: onSelected,
    );
  }

  Color get hairlineBorderColor => Color(hairlineBorderArgb);

  static const startupMask = Color(0xff0d0d0d);
  static const glint = Color(0xfff6faff);
  static const badgeRadius = BorderRadius.all(
    Radius.circular(VelaVisualTokens.radiusBadge),
  );
  static const controlRadius = BorderRadius.all(
    Radius.circular(VelaVisualTokens.radiusControl),
  );
  static const cardRadius = BorderRadius.all(
    Radius.circular(VelaVisualTokens.radiusCard),
  );
  static const posterRadius = BorderRadius.all(
    Radius.circular(VelaVisualTokens.radiusPoster),
  );
  static const dialogRadius = BorderRadius.all(
    Radius.circular(VelaVisualTokens.radiusDialog),
  );
  static const stageRadius = BorderRadius.only(
    topLeft: Radius.circular(VelaVisualTokens.radiusStage),
  );
  static const double heroDisplayFontSize = VelaTypographyTokens.heroDisplay;

  Duration effectiveDuration(Duration normal) =>
      reduceMotion ? Duration.zero : normal;
}

Widget workspaceSimpleDialog(BuildContext context, SimpleDialog dialog) {
  final tokens = VelaAppearanceScope.of(context);
  final base = Theme.of(context);
  final surface = tokens.oledPureBlack ? tokens.canvasColor : tokens.surfaceColor;
  final text = tokens.textPrimaryColor;
  return Theme(
    data: base.copyWith(
      colorScheme: base.colorScheme.copyWith(
        brightness: tokens.isLight ? Brightness.light : Brightness.dark,
        surface: surface,
        surfaceContainerLow: tokens.controlFillColor,
        onSurface: text,
        onSurfaceVariant: tokens.textSecondaryColor,
        primary: tokens.accentColor,
      ),
      chipTheme: tokens.controlChipTheme(base.textTheme),
      iconTheme: base.iconTheme.copyWith(color: tokens.iconSecondaryColor),
      textTheme: base.textTheme.apply(bodyColor: text, displayColor: text),
      dialogTheme: base.dialogTheme.copyWith(
        backgroundColor: surface,
        surfaceTintColor: surface.withAlpha(0),
      ),
    ),
    child: dialog,
  );
}

class VelaAppearanceScope extends InheritedTheme {
  const VelaAppearanceScope({
    super.key,
    required this.tokens,
    required super.child,
  });

  static final _defaults = VelaVisualTokens.fromPreferences(
    AppearancePreferences.defaults,
  );

  final VelaVisualTokens tokens;

  static VelaVisualTokens of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<VelaAppearanceScope>()
          ?.tokens ??
      _defaults;

  @override
  Widget wrap(BuildContext context, Widget child) =>
      VelaAppearanceScope(tokens: tokens, child: child);

  @override
  bool updateShouldNotify(VelaAppearanceScope oldWidget) =>
      tokens != oldWidget.tokens;
}

bool? liveSystemIsDark(BuildContext context) {
  final brightness = MediaQuery.maybePlatformBrightnessOf(context);
  return brightness == null ? null : brightness == Brightness.dark;
}

VelaVisualTokens resolveLiveVelaVisualTokens(
  BuildContext context,
  AppearancePreferences preferences, {
  AppRuntimePreferences? runtimePreferences,
  bool? effectiveReduceMotion,
}) {
  return VelaVisualTokens.fromPreferences(
    preferences,
    runtimePreferences: runtimePreferences,
    effectiveReduceMotion: effectiveReduceMotion,
    systemIsDark: liveSystemIsDark(context),
  );
}

class VelaDarkroomOverride extends StatelessWidget {
  const VelaDarkroomOverride({
    super.key,
    required this.active,
    required this.child,
  });
  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!active) return child;
    final current = VelaAppearanceScope.of(context);
    if (!current.isLight) return child;
    final dark = VelaAppearanceScope._defaults;
    return VelaAppearanceScope(
      tokens: VelaVisualTokens(
        accentArgb: current.accentArgb,
        accentSoftArgb: current.accentSoftArgb,
        stageMaskArgb: dark.stageMaskArgb,
        surfaceArgb: dark.surfaceArgb,
        insetSurfaceArgb: dark.insetSurfaceArgb,
        hairlineBorderArgb: dark.hairlineBorderArgb,
        oledPureBlack: false,
        reduceMotion: current.reduceMotion,
        qualityTier: current.qualityTier,
      ),
      child: child,
    );
  }
}
