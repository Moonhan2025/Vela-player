import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('3A each explicit target field wins, newest source fills holes, undo is lossless', () {
    const target = SeriesPreference(
      slotRef: '003', danmakuOffsetMs: 0, danmakuEnabled: false, subtitleDelayMs: 0,
    );
    const older = SeriesPreference(
      audioLanguage: 'en', subtitleScale: 1.2, subtitleLanguage: 'zh',
      danmakuFilter: DanmakuFilterConfig(opacity: .5),
    );
    const newer = SeriesPreference(
      slotRef: '1', audioLanguage: 'ja', subtitleDelayMs: 80,
      danmakuOffsetMs: -900, danmakuEnabled: true,
    );
    final original = [target.toJson(), older.toJson(), newer.toJson()];
    final merged = resolveMergedSeriesPreference(target: target, sources: [newer, older]);
    expect(merged.toJson(), {...older.toJson(), ...newer.toJson(), ...target.toJson()});
    expect(resolveMergedSeriesPreference(target: target, sources: []).toJson(), original.first);
    expect(resolveMergedSeriesPreference(target: null, sources: [newer]).toJson(), original.last);
    expect([target.toJson(), older.toJson(), newer.toJson()], original);
  });

  test('offset is an absolute write and zero does not inherit', () {
    for (var i = 0; i < 2; i++) {
      expect(resolveEffectiveDanmakuOffsetMs(
        globalOffsetMs: 500, seriesOffsetMs: 0, sourceAdjustmentMs: -100,
      ), -100);
    }
    expect(resolveEffectiveDanmakuOffsetMs(globalOffsetMs: 500), 500);
    expect(resolveEffectiveDanmakuOffsetMs(
      globalOffsetMs: 500, seriesOffsetMs: -300, sourceAdjustmentMs: 20,
    ), -280);
  });

  test('legacy and malformed workspace settings have stable defaults', () {
    const prefs = AppearancePreferences.defaults;
    expect(AppearancePreferences.fromJson({}), prefs);
    expect(AppearancePreferences.fromJson({
      'homeLayoutMode': 'bad', 'defaultStartTab': 2, 'minimalHideTopBar': 'true',
    }), prefs);
    expect(prefs.homeLayoutMode, HomeLayoutMode.cinemaFocus);
    expect(prefs.defaultStartTab, WorkspaceStartTab.home);
    expect(prefs.minimalHideTopBar, isFalse);
    // Legacy v1.0 JSON without discovery tab or with efficiencyGrid still loads cleanly.
    final legacy = AppearancePreferences.fromJson({
      'schemaVersion': 1,
      'homeLayoutMode': 'efficiencyGrid',
      'defaultStartTab': 'sources',
    });
    expect(legacy.homeLayoutMode, HomeLayoutMode.efficiencyGrid);
    expect(legacy.defaultStartTab, WorkspaceStartTab.sources);
    for (final changed in [
      prefs.copyWith(homeLayoutMode: HomeLayoutMode.efficiencyGrid),
      prefs.copyWith(defaultStartTab: WorkspaceStartTab.discovery),
      prefs.copyWith(defaultStartTab: WorkspaceStartTab.library),
      prefs.copyWith(minimalHideTopBar: true),
    ]) {
      final roundTrip = AppearancePreferences.fromJson(changed.toJson());
      expect(roundTrip, isNot(prefs));
      expect(roundTrip, changed);
      expect(roundTrip.hashCode, changed.hashCode);
    }
  });

  test('WCAG all six accent pairs meet AA without changing the palette', () {
    const expected = [7.96875, 8.26565, 7.05225, 11.28129, 9.77807, 7.49270];
    expect(VelaAccentPalette.values, hasLength(expected.length));
    for (final accent in VelaAccentPalette.values) {
      final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences(accent: accent));
      final foreground = tokens.onAccentArgb;
      final contrast = wcagContrastRatio(tokens.accentArgb, foreground);
      expect(contrast, greaterThanOrEqualTo(4.5), reason: accent.name);
      expect(contrast, closeTo(expected[accent.index], .00001));
    }
    expect(VelaAccentPalette.sakuraPink.primaryArgb, 0xFFFB7299);
    expect(computeAccessibleOnAccentArgb(0xFFFB7299), 0xFF000000);
    expect(computeAccessibleOnAccentArgb(0xFF000000), 0xFFFFFFFF);
    expect(wcagContrastRatio(0xFFFFFFFF, 0xFF000000), 21);
    expect(wcagContrastRatio(0xFF808080, 0xFF808080), 1);
    expect(wcagRelativeLuminance(0xFFFF0000), closeTo(.2126, .00001));
    expect(VelaVisualTokens.fontSizeHeroDisplay, 24);
    expect(VelaTypographyTokens.heroDisplay, 24);
    expect([VelaVisualTokens.radiusBadge, VelaVisualTokens.radiusControl,
      VelaVisualTokens.radiusCard, VelaVisualTokens.radiusDialog], [8.0, 10.0, 14.0, 18.0]);
  });
}
