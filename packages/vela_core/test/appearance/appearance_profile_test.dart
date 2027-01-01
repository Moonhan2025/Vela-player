import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const _timestamp = '2026-01-01T00:00:00.000Z';

VelaProfileValidationResult _decode(Object? appearance) =>
    VelaProfileBackup.decodeAndValidate(
      jsonEncode({
        'format': 'vela-profile',
        'schemaVersion': 2,
        'exportedAtUtcIso': _timestamp,
        'appVersion': '1.1.5',
        'appearance': appearance,
      }),
    );

void main() {
  test('v2 preserves every appearance field through sanitized export', () {
    for (final theme in VelaSurfaceTheme.values) {
      for (final tier in VisualQualityTier.values) {
        final prefs = AppearancePreferences(
          surfaceTheme: theme,
          qualityTier: tier,
          followSystemBrightness: true,
          accent: VelaAccentPalette.indigoViolet,
          reduceMotion: true,
          backgroundTexture: HomeBackgroundTexture.pure,
          homeAmbientTintEnabled: false,
          homeLayoutMode: HomeLayoutMode.efficiencyGrid,
          defaultStartTab: WorkspaceStartTab.library,
          minimalHideTopBar: true,
          navLayout: WorkspaceNavLayout.topBar,
        );
        final backup = VelaProfileBackup.sanitized(
          exportedAtUtcIso: _timestamp,
          appVersion: '1.2.0',
          appearance: prefs,
          allowSpeedWithEnhancement: true,
        );
        final result = VelaProfileBackup.decodeAndValidate(
          backup.encodePrettyJson(),
        );
        expect(result.isValid, isTrue, reason: result.errorMessage);
        final restored = result.profile!;
        expect(restored.schemaVersion, 2);
        expect(restored.appearance, prefs);
        expect(restored.toJson(), backup.toJson());
        expect(restored.toJson()['appearance'], {
          'surfaceTheme': theme.name,
          'qualityTier': tier.name,
          'followSystemBrightness': true,
          'oledPureBlack': theme == VelaSurfaceTheme.oledBlack,
          'accent': 'indigo_violet',
          'reduceMotion': true,
          'backgroundTexture': 'pure',
          'homeAmbientTintEnabled': false,
          'homeLayoutMode': 'efficiencyGrid',
          'defaultStartTab': 'library',
          'minimalHideTopBar': true,
          'navLayout': 'topBar',
        });
      }
    }
  });

  test('v1.1.x appearance migrates both legacy OLED states in v2', () {
    for (final oled in [false, true]) {
      final result = _decode({
        'oledPureBlack': oled,
        'accent': 'sky_cyan',
        'reduceMotion': true,
      });
      expect(result.isValid, isTrue, reason: result.errorMessage);
      final prefs = result.profile!.appearance!;
      expect(
        prefs.surfaceTheme,
        oled ? VelaSurfaceTheme.oledBlack : VelaSurfaceTheme.chromaticDark,
      );
      expect(prefs.followSystemBrightness, isFalse);
      expect(prefs.qualityTier, VisualQualityTier.balanced);
      expect(prefs.accent, VelaAccentPalette.skyCyan);
      expect(prefs.reduceMotion, isTrue);
    }
  });

  test('invalid enum names preserve valid sibling settings in v2', () {
    final result = _decode({
      'oledPureBlack': true,
      'surfaceTheme': 'futureTheme',
      'qualityTier': 'unknown',
      'followSystemBrightness': true,
    });
    expect(result.isValid, isTrue, reason: result.errorMessage);
    final prefs = result.profile!.appearance!;
    expect(prefs.surfaceTheme, VelaSurfaceTheme.oledBlack);
    expect(prefs.qualityTier, VisualQualityTier.balanced);
    expect(prefs.followSystemBrightness, isTrue);
  });

  test('malformed local fields fall back independently of profile checks', () {
    for (final bad in <Object?>[
      null,
      42,
      -1.5,
      'true',
      'x' * 8192,
      <Object?>[],
      {'nested': true},
    ]) {
      final raw = {
        'surfaceTheme': bad,
        'qualityTier': bad,
        'followSystemBrightness': bad,
        'oledPureBlack': true,
        'reduceMotion': true,
      };
      final prefs = AppearancePreferences.fromJson(raw);
      expect(prefs.surfaceTheme, VelaSurfaceTheme.oledBlack);
      expect(prefs.qualityTier, VisualQualityTier.balanced);
      expect(prefs.followSystemBrightness, isFalse);
      expect(prefs.reduceMotion, isTrue);
      final result = _decode(raw);
      expect(result.isValid, isFalse);
      expect(result.errorCode, 'invalid_structure');
      expect(result.profile, isNull);
    }
  });

  test('unsafe content and truncated backups never yield partial profiles', () {
    final unsafe = _decode({'surfaceTheme': 'future', 'token': 'fixture'});
    expect(unsafe.errorCode, 'forbidden_content');
    expect(unsafe.profile, isNull);
    final truncated = VelaProfileBackup.decodeAndValidate('{"appearance":');
    expect(truncated.errorCode, 'invalid_json');
    expect(truncated.profile, isNull);
  });
}
