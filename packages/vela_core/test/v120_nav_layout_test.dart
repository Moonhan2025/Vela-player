import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('v1.2.0 WorkspaceNavLayout & AppearancePreferences', () {
    test('defaults to sidebar navigation layout', () {
      expect(AppearancePreferences.defaults.navLayout, WorkspaceNavLayout.sidebar);
      expect(const AppearancePreferences().navLayout, WorkspaceNavLayout.sidebar);
    });

    test('legacy JSON without navLayout falls back to sidebar', () {
      final parsed = AppearancePreferences.fromJson(const <String, Object?>{
        'accent': 'sky_cyan',
        'oledPureBlack': true,
        'reduceMotion': false,
        'backgroundTexture': 'pure',
        'homeAmbientTintEnabled': false,
        'homeLayoutMode': 'efficiencyGrid',
        'defaultStartTab': 'library',
        'minimalHideTopBar': true,
      });

      expect(parsed.navLayout, WorkspaceNavLayout.sidebar);
      expect(parsed.accent, VelaAccentPalette.skyCyan);
      expect(parsed.oledPureBlack, isTrue);
      expect(parsed.homeLayoutMode, HomeLayoutMode.efficiencyGrid);
      expect(parsed.defaultStartTab, WorkspaceStartTab.library);
      expect(parsed.minimalHideTopBar, isTrue);
    });

    test('unknown navLayout value falls back to sidebar', () {
      final parsed = AppearancePreferences.fromJson(const <String, Object?>{
        'navLayout': 'floatingDock',
      });
      expect(parsed.navLayout, WorkspaceNavLayout.sidebar);
    });

    test('round-trips sidebar and topBar navLayout in JSON and equality', () {
      final topBarPrefs = AppearancePreferences.defaults.copyWith(
        navLayout: WorkspaceNavLayout.topBar,
      );
      expect(topBarPrefs, isNot(equals(AppearancePreferences.defaults)));
      expect(topBarPrefs.toJson()['navLayout'], 'topBar');

      final restoredTopBar = AppearancePreferences.fromJson(topBarPrefs.toJson());
      expect(restoredTopBar, equals(topBarPrefs));
      expect(restoredTopBar.navLayout, WorkspaceNavLayout.topBar);

      final restoredSidebar = AppearancePreferences.fromJson(
        AppearancePreferences.defaults.toJson(),
      );
      expect(restoredSidebar, equals(AppearancePreferences.defaults));
      expect(restoredSidebar.navLayout, WorkspaceNavLayout.sidebar);
    });

    test('exposes v1.2.0 softened visual radius tokens and online playback action', () {
      expect(VelaVisualTokens.radiusCard, 14.0);
      expect(VelaVisualTokens.radiusPoster, 16.0);
      expect(VelaVisualTokens.radiusBadge, 8.0);
      expect(VelaVisualTokens.radiusControl, 10.0);
      expect(VelaVisualTokens.radiusDialog, 18.0);
      expect(VelaVisualTokens.radiusStage, 18.0);
      const onlineAction = SeriesPlaybackAction.online(
        state: SeriesPlaybackState.watching,
        label: '继续观看 第 2 集',
      );
      expect(onlineAction.state, SeriesPlaybackState.watching);
      expect(onlineAction.kind, SeriesPlaybackActionKind.play);
    });
  });
}
