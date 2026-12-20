import 'package:flutter/widgets.dart';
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
  Border get overlayBorder => Border.all(color: const Color(0x30FFFFFF));
  Color get hairlineBorderColor => Color(hairlineBorderArgb);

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

class VelaAppearanceScope extends InheritedWidget {
  const VelaAppearanceScope({super.key, required this.tokens, required super.child});

  static final _defaults = VelaVisualTokens.fromPreferences(
    AppearancePreferences.defaults,
  );

  final VelaVisualTokens tokens;

  static VelaVisualTokens of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>()?.tokens ??
      _defaults;

  @override
  bool updateShouldNotify(VelaAppearanceScope oldWidget) =>
      tokens != oldWidget.tokens;
}
