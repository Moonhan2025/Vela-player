import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('VersionedJsonEnvelope', () {
    EnvelopeDecodeResult decode(String raw) =>
        decodeVersionedJsonEnvelope(raw, currentSchemaVersion: 1);

    test('encodes and decodes the frozen envelope shape', () {
      const envelope = VersionedJsonEnvelope(
        schemaVersion: 1,
        payload: <String, Object?>{'accent': '樱粉', 'enabled': false},
      );
      final raw = encodeVersionedJsonEnvelope(
        schemaVersion: envelope.schemaVersion,
        payload: envelope.payload,
      );
      expect(jsonDecode(raw), envelope.toJson());
      final result = decode(raw);
      expect(result.status, EnvelopeDecodeStatus.ok);
      expect(result.schemaVersion, 1);
      expect(result.payload, envelope.payload);
      expect(result.isUsable, isTrue);
    });

    test('retains usable payloads for legacy and future versions', () {
      final legacy = decode('{"payload":false,"accent":"sky_cyan"}');
      expect(legacy.status, EnvelopeDecodeStatus.legacyUnwrapped);
      expect(legacy.schemaVersion, 0);
      expect(legacy.payload, {'payload': false, 'accent': 'sky_cyan'});
      expect(legacy.isUsable, isTrue);

      final future = decode('{"schemaVersion":2,"payload":{"extra":[1]}}');
      expect(future.status, EnvelopeDecodeStatus.futureVersion);
      expect(future.schemaVersion, 2);
      expect(future.payload, {'extra': [1]});
      expect(future.isUsable, isTrue);
    });

    test('rejects wrong shapes, malformed envelopes and invalid versions', () {
      for (final raw in [
        '[',
        '[]',
        'null',
        '42',
        '{"schemaVersion":null,"payload":{}}',
        '{"schemaVersion":"1","payload":{}}',
        '{"schemaVersion":1.0,"payload":{}}',
        '{"schemaVersion":0,"payload":{}}',
        '{"schemaVersion":-1,"payload":{}}',
        '{"schemaVersion":1}',
        '{"schemaVersion":1,"payload":[]}',
      ]) {
        final result = decode(raw);
        expect(result.status, EnvelopeDecodeStatus.corrupt, reason: raw);
        expect(result.payload, isNull, reason: raw);
        expect(result.reason, isNotEmpty, reason: raw);
        expect(result.isUsable, isFalse, reason: raw);
      }
    });
  });

  group('AppearancePreferences', () {
    test('round-trips background texture and defaults older or damaged JSON', () {
      const pure = AppearancePreferences(backgroundTexture: HomeBackgroundTexture.pure);
      expect(pure.toJson()['backgroundTexture'], 'pure');
      final restored = AppearancePreferences.fromJson(pure.toJson());
      expect(restored, pure);
      expect(restored.hashCode, pure.hashCode);
      expect(pure.copyWith(reduceMotion: true).backgroundTexture, HomeBackgroundTexture.pure);
      expect(pure, isNot(AppearancePreferences.defaults));
      for (final raw in [<String, Object?>{}, {'backgroundTexture': 42},
        {'backgroundTexture': 'future_texture'}]) {
        expect(AppearancePreferences.fromJson(raw).backgroundTexture,
            HomeBackgroundTexture.precisionGrid);
      }
    });

    test('round-trips all palettes and derives their exact ARGB values', () {
      const palettes = <(String, int, int)>[
        ('sakura_pink', 0xFFFB7299, 0xFFFF9DB8),
        ('sky_cyan', 0xFF00AEEC, 0xFF56CCF2),
        ('indigo_violet', 0xFF7C8CFF, 0xFFA5B4FC),
        ('emerald_mint', 0xFF2DD4BF, 0xFF5EEAD4),
        ('amber_gold', 0xFFF59E0B, 0xFFFBBF24),
        ('coral_orange', 0xFFFF6B57, 0xFFFF9687),
      ];
      expect(AppearancePreferences.currentSchemaVersion, 1);
      expect(VelaAccentPalette.values, hasLength(palettes.length));
      for (final accent in VelaAccentPalette.values) {
        final (key, primary, soft) = palettes[accent.index];
        expect(accent.storageKey, key);
        expect(accent.displayLabel, isNotEmpty);
        final preferences = AppearancePreferences.defaults.copyWith(
          accent: accent,
          oledPureBlack: true,
          reduceMotion: true,
        );
        final restored = AppearancePreferences.fromJson(
          jsonDecode(jsonEncode(preferences.toJson())),
        );
        expect(restored, preferences);
        expect(restored.hashCode, preferences.hashCode);
        final tokens = VelaVisualTokens.fromPreferences(restored);
        expect(tokens.accentArgb, primary);
        expect(tokens.accentSoftArgb, soft);
        expect(tokens.stageMaskArgb, 0xFF000000);
        expect(tokens.surfaceArgb, 0xFF0B0B0C);
        expect(tokens.insetSurfaceArgb, 0xFF050506);
        expect(tokens.hairlineBorderArgb, 0x24FFFFFF);
        expect(tokens.oledPureBlack, isTrue);
        expect(tokens.reduceMotion, isTrue);
      }
    });

    test('uses the existing opaque stage and control center colors by default',
        () {
      final prefs = AppearancePreferences.fromJson({
        'accent': 'unknown',
        'oledPureBlack': 'true',
        'reduceMotion': 1,
      });
      expect(prefs, AppearancePreferences.defaults);
      final tokens = VelaVisualTokens.fromPreferences(prefs);
      expect(tokens.stageMaskArgb, 0xFF0D0D0D);
      expect(tokens.surfaceArgb, 0xFF14161D);
      expect(tokens.insetSurfaceArgb, 0xFF0F1117);
      expect(tokens.accentArgb, 0xFFFB7299);
      expect(tokens.hairlineBorderArgb, 0x1FFFFFFF);
      expect(tokens.oledPureBlack, isFalse);
      expect(tokens.reduceMotion, isFalse);
    });

    test('P1 audit: direct OLED tokens force a black stage mask', () {
      final stageMask = VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults,
      ).stageMaskArgb;
      final tokens = VelaVisualTokens(
        accentArgb: 0xFFFB7299,
        accentSoftArgb: 0xFFFF9DB8,
        stageMaskArgb: stageMask,
        surfaceArgb: 0xFF0B0B0C,
        insetSurfaceArgb: 0xFF050506,
        hairlineBorderArgb: 0x24FFFFFF,
        oledPureBlack: true,
        reduceMotion: false,
      );
      expect(tokens.stageMaskArgb, 0xFF000000);
    });
  });

  group('v0.9.4 preferences', () {
    test('playback round-trips overrides and retains old JSON behavior', () {
      final legacy = PlaybackPreferences.fromJson({
        'autoNextEpisode': false,
        'pauseOnMinimize': true,
      });
      expect(legacy.autoPlayNextEpisode, isFalse);
      expect(legacy.pauseOnMinimize, isTrue);
      expect(legacy.holdBoostRate, 2.0);
      expect(legacy.autoSkipOpEd, isFalse);
      expect(legacy.screenshotIncludeSubtitles, isTrue);

      final custom = legacy.copyWith(
        holdBoostRate: 2.5,
        autoSkipOpEd: true,
        screenshotIncludeSubtitles: false,
      );
      expect(custom, isNot(legacy));
      expect(custom, isNot(custom.copyWith(holdBoostRate: 3.0)));
      expect(custom, isNot(custom.copyWith(autoSkipOpEd: false)));
      expect(custom, isNot(custom.copyWith(screenshotIncludeSubtitles: true)));
      expect(custom.copyWith(), custom);
      final restored = PlaybackPreferences.fromJson(custom.toJson());
      expect(restored, custom);
      expect(restored.hashCode, custom.hashCode);
    });

    test('playback bounds rates and tolerates malformed new fields', () {
      expect(const PlaybackPreferences(holdBoostRate: 10).holdBoostRate, 4.0);
      expect(
        PlaybackPreferences.defaults.copyWith(holdBoostRate: 1).holdBoostRate,
        1.25,
      );
      expect(
        PlaybackPreferences.fromJson({'holdBoostRate': 10}).holdBoostRate,
        4.0,
      );
      expect(
        PlaybackPreferences.fromJson({'holdBoostRate': 1}).holdBoostRate,
        1.25,
      );
      expect(
        PlaybackPreferences.fromJson({
          'holdBoostRate': double.nan,
          'autoSkipOpEd': 1,
          'screenshotIncludeSubtitles': null,
        }),
        PlaybackPreferences.defaults,
      );
    });

    test('danmaku margin is bounded and round-trips without altering legacy keys',
        () {
      final old = DanmakuFilterConfig.fromJson({'showScrolling': false});
      expect(old.showScroll, isFalse);
      expect(old.bottomSafeMarginPx, 0.0);
      final custom = old.copyWith(bottomSafeMarginPx: 56.5);
      final restored = DanmakuFilterConfig.fromJson(custom.toJson());
      expect(restored.toJson(), custom.toJson());
      expect(restored.bottomSafeMarginPx, 56.5);
      expect(custom.copyWith().bottomSafeMarginPx, 56.5);
      expect(const DanmakuFilterConfig(bottomSafeMarginPx: -1)
          .bottomSafeMarginPx, 0.0);
      expect(custom.copyWith(bottomSafeMarginPx: 241).bottomSafeMarginPx, 240.0);
      expect(
        DanmakuFilterConfig.fromJson({'bottomSafeMarginPx': 999})
            .bottomSafeMarginPx,
        240.0,
      );
      expect(
        DanmakuFilterConfig.fromJson({'bottomSafeMarginPx': 'NaN'})
            .bottomSafeMarginPx,
        0.0,
      );
    });
  });
}
