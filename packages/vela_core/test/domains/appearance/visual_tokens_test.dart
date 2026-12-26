import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final accent in VelaAccentPalette.values) {
    for (final theme in VelaSurfaceTheme.values) {
      test('${accent.name} / ${theme.name} WCAG AA and fog gamut', () {
        final prefs = AppearancePreferences(
          accent: accent,
          surfaceTheme: theme,
        );
        final tokens = VelaVisualTokens.fromPreferences(prefs);
        final blobs = tokens.ambientBlobColors;
        expect(tokens.isLight, theme == VelaSurfaceTheme.chromaticLight);
        expect(tokens.oledPureBlack, theme == VelaSurfaceTheme.oledBlack);
        expect(tokens.accentArgb, accent.primaryArgb);
        expect(
          wcagContrastRatio(tokens.onAccentArgb, tokens.accentArgb),
          greaterThanOrEqualTo(4.5),
        );
        for (final background in [
          tokens.canvasArgb,
          tokens.stageMaskArgb,
          tokens.surfaceArgb,
          tokens.sidebarSurfaceArgb,
          tokens.elevatedSurfaceArgb,
          tokens.insetSurfaceArgb,
          ...blobs,
        ]) {
          expect(background >> 24, 255);
          for (final text in [
            tokens.textPrimaryArgb,
            tokens.textSecondaryArgb,
            tokens.textMutedArgb,
          ]) {
            expect(text >> 24, 255);
            expect(
              wcagContrastRatio(text, background),
              greaterThanOrEqualTo(4.5),
              reason:
                  '${text.toRadixString(16)} on ${background.toRadixString(16)}',
            );
          }
        }
        if (prefs.oledPureBlack) {
          expect(blobs, isEmpty);
          expect(tokens.canvasArgb, 0xFF000000);
          expect(tokens.stageMaskArgb, 0xFF000000);
          expect(prefs.effectiveHomeAmbientTint, isFalse);
        } else {
          expect(blobs.toSet(), hasLength(3));
          expect(() => blobs.clear(), throwsUnsupportedError);
          if (tokens.isLight) {
            expect(tokens.canvasArgb, 0xFFECEEF2);
            expect(tokens.stageMaskArgb, tokens.canvasArgb);
            expect(tokens.surfaceArgb, 0xFFE6E9EF);
            expect(tokens.elevatedSurfaceArgb, 0xFFF3F4F7);
            expect(tokens.insetSurfaceArgb, 0xFFDDE1E9);
            expect(tokens.sidebarSurfaceArgb, 0xFFDFE3EB);
            expect(tokens.hairlineBorderArgb, 0x24202438);
            expect(tokens.specularHighlightArgb, 0xB8FFFFFF);
            expect(tokens.cardInnerBorderArgb, 0x8CFFFFFF);
            expect(tokens.textPrimaryArgb, 0xFF191B26);
            expect(tokens.textSecondaryArgb, 0xFF3E4354);
            expect(tokens.textMutedArgb, 0xFF565C6E);
            for (final blob in blobs) {
              final color = OklchColor.fromArgb(blob);
              expect(color.l, inInclusiveRange(0.85, 0.91));
              expect(color.c, inInclusiveRange(0.025, 0.045));
            }
          }
        }
      });
    }
  }

  test('sakura fog stops keep their calibrated colors and paint order', () {
    final dark = VelaVisualTokens.fromPreferences(
      AppearancePreferences.defaults,
    );
    final light = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(
        surfaceTheme: VelaSurfaceTheme.chromaticLight,
      ),
    );
    expect(dark.ambientBlobColors, [0xFF4A1A32, 0xFF1E1A47, 0xFF052F30]);
    expect(light.ambientBlobColors, [0xFFEED0D6, 0xFFDCD0E7, 0xFFC8DAEC]);
  });

  test('cinema keeps light fog in gamut throughout every accent switch', () {
    final palettes = [
      for (final accent in VelaAccentPalette.values)
        VelaVisualTokens.fromPreferences(
          AppearancePreferences(
            accent: accent,
            surfaceTheme: VelaSurfaceTheme.chromaticLight,
            qualityTier: VisualQualityTier.cinema,
          ),
        ).ambientBlobColors,
    ];
    for (final a in palettes) {
      for (final b in palettes) {
        for (var step = 0; step <= 100; step++) {
          final frame = lerpAmbientBlobs(a, b, step / 100);
          expect(frame, hasLength(3));
          for (final argb in frame) {
            final color = OklchColor.fromArgb(argb);
            expect(color.alpha, 255);
            expect(color.l, inInclusiveRange(0.85, 0.91));
            expect(color.c, inInclusiveRange(0.025, 0.045));
          }
        }
      }
    }
  });

  test('legacy const constructor, copyWith and tolerant JSON migration', () {
    const black = AppearancePreferences(oledPureBlack: true);
    const light = AppearancePreferences(
      surfaceTheme: VelaSurfaceTheme.chromaticLight,
    );
    expect(black.surfaceTheme, VelaSurfaceTheme.oledBlack);
    expect(
      black.copyWith(oledPureBlack: false),
      AppearancePreferences.defaults,
    );
    expect(light.copyWith(oledPureBlack: true), black);
    expect(light.copyWith(oledPureBlack: false), light);
    expect(
      light.copyWith(surfaceTheme: light.surfaceTheme, oledPureBlack: true),
      light,
    );
    expect(AppearancePreferences.fromJson({'oledPureBlack': true}), black);
    expect(
      AppearancePreferences.fromJson({
        'surfaceTheme': 'future',
        'oledPureBlack': true,
      }),
      black,
    );
    expect(
      AppearancePreferences.fromJson({
        'surfaceTheme': 'chromaticLight',
        'oledPureBlack': true,
      }),
      light,
    );
    expect(
      AppearancePreferences.fromJson({
        'surfaceTheme': 1,
        'oledPureBlack': 'true',
        'qualityTier': 'unknown',
        'followSystemBrightness': 1,
      }),
      AppearancePreferences.defaults,
    );
  });

  test('quality and brightness persist without changing the stored theme', () {
    for (final tier in VisualQualityTier.values) {
      for (final theme in VelaSurfaceTheme.values) {
        final prefs = AppearancePreferences.defaults.copyWith(
          surfaceTheme: theme,
          qualityTier: tier,
          followSystemBrightness: true,
        );
        final json = prefs.toJson();
        expect(json['oledPureBlack'], prefs.oledPureBlack);
        expect(json['surfaceTheme'], theme.name);
        expect(json['qualityTier'], tier.name);
        final restored = AppearancePreferences.fromJson(json);
        expect(restored, prefs);
        expect(restored.hashCode, prefs.hashCode);
        final fixed = prefs.copyWith(followSystemBrightness: false);
        expect(fixed, isNot(prefs));
        for (final dark in <bool?>[true, false, null]) {
          final tokens = VelaVisualTokens.fromPreferences(
            restored,
            systemIsDark: dark,
          );
          expect(tokens.qualityTier, tier);
          expect(
            tokens.isLight,
            dark == null
                ? theme == VelaSurfaceTheme.chromaticLight
                : !dark && !prefs.oledPureBlack,
          );
          final unchanged = VelaVisualTokens.fromPreferences(
            fixed,
            systemIsDark: dark,
          );
          expect(unchanged, VelaVisualTokens.fromPreferences(prefs));
          expect(
            unchanged.hashCode,
            VelaVisualTokens.fromPreferences(prefs).hashCode,
          );
        }
      }
    }
  });
}
