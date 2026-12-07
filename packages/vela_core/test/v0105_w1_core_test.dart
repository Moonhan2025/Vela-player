import 'dart:math' as math;
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('StartupEnvFastPassPolicy', () {
    const baseSignature = StartupEnvSignature(
      osBuild: 26100,
      osUbr: 2314,
      gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
      vulkanLoaderBytes: 1500000,
      vulkanLoaderMtimeMs: 1700000000000,
      libmpvBytes: 64000000,
      libmpvMtimeMs: 1700000001000,
      appVersion: '0.10.5',
    );

    final now = DateTime.utc(2026, 12, 7, 12, 0, 0);

    StartupEnvCacheRecord validCache({
      int schemaVersion = StartupEnvCacheRecord.currentSchemaVersion,
      StartupEnvSignature signature = baseSignature,
      String? verifiedAtUtcIso,
      String lastStatusName = 'ready',
    }) =>
        StartupEnvCacheRecord(
          schemaVersion: schemaVersion,
          signature: signature,
          verifiedAtUtcIso: verifiedAtUtcIso ??
              now.subtract(const Duration(hours: 2)).toIso8601String(),
          lastStatusName: lastStatusName,
        );

    test('round-trips signature and cache record JSON and rejects malformed input', () {
      final record = validCache();
      final decoded = StartupEnvCacheRecord.fromJson(record.toJson());
      expect(decoded, isNotNull);
      expect(decoded!.schemaVersion, StartupEnvCacheRecord.currentSchemaVersion);
      expect(decoded.signature, baseSignature);
      expect(decoded.signature.hashCode, baseSignature.hashCode);
      expect(decoded.lastStatusName, 'ready');
      expect(decoded.verifiedAtUtc, isNotNull);

      expect(StartupEnvSignature.fromJson('bad'), isNull);
      expect(StartupEnvSignature.fromJson(<String, Object?>{}), isNull);
      expect(
        StartupEnvSignature.fromJson(<String, Object?>{
          ...baseSignature.toJson(),
          'vulkanLoaderBytes': -1,
        }),
        isNull,
      );
      expect(StartupEnvCacheRecord.fromJson(null), isNull);
      expect(
        StartupEnvCacheRecord.fromJson(<String, Object?>{
          'schemaVersion': '1',
          'signature': baseSignature.toJson(),
          'verifiedAtUtcIso': now.toIso8601String(),
          'lastStatusName': 'ready',
        }),
        isNull,
      );
    });

    test('allows optimistic fast-pass when binaries, cache, signature, and age are valid', () {
      final result = StartupEnvFastPassPolicy.evaluate(
        cached: validCache(),
        current: baseSignature,
        nowUtc: now,
      );
      expect(result.decision, StartupFastPassDecision.allowOptimistic);
      expect(result.reason, StartupFastPassReason.matchedVerifiedCache);
      expect(result.allowOptimistic, isTrue);
    });

    test('requires blocking probe when required binaries or GPU fingerprint are missing', () {
      for (final missing in <StartupEnvSignature>[
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'gpu:1',
          vulkanLoaderBytes: 0,
          vulkanLoaderMtimeMs: 0,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'gpu:1',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1,
          libmpvBytes: 0,
          libmpvMtimeMs: 0,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: '   ',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1,
          appVersion: '0.10.5',
        ),
      ]) {
        final result = StartupEnvFastPassPolicy.evaluate(
          cached: validCache(signature: missing),
          current: missing,
          nowUtc: now,
        );
        expect(result.allowOptimistic, isFalse);
        expect(result.reason, StartupFastPassReason.binariesUnavailable);
      }
    });

    test('requires blocking probe on missing, schema-mismatched, or invalid-date cache', () {
      expect(
        StartupEnvFastPassPolicy.evaluate(
          cached: null,
          current: baseSignature,
          nowUtc: now,
        ).reason,
        StartupFastPassReason.missingCache,
      );
      expect(
        StartupEnvFastPassPolicy.evaluate(
          cached: validCache(schemaVersion: 99),
          current: baseSignature,
          nowUtc: now,
        ).reason,
        StartupFastPassReason.corruptedOrInvalidCache,
      );
      expect(
        StartupEnvFastPassPolicy.evaluate(
          cached: validCache(verifiedAtUtcIso: 'not-a-date'),
          current: baseSignature,
          nowUtc: now,
        ).reason,
        StartupFastPassReason.corruptedOrInvalidCache,
      );
    });

    test('requires blocking probe when last status is not ready', () {
      final result = StartupEnvFastPassPolicy.evaluate(
        cached: validCache(lastStatusName: 'vulkanNoDevice'),
        current: baseSignature,
        nowUtc: now,
      );
      expect(result.allowOptimistic, isFalse);
      expect(result.reason, StartupFastPassReason.lastStatusNotReady);
    });

    test('requires blocking probe when any signature field changes', () {
      final mutations = <StartupEnvSignature>[
        const StartupEnvSignature(
          osBuild: 26101,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2400,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.7000',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500001,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000999,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000001,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000002000,
          appVersion: '0.10.5',
        ),
        const StartupEnvSignature(
          osBuild: 26100,
          osUbr: 2314,
          gpuDriverFingerprint: 'pci\\ven_10de&dev_2786:32.0.15.6109',
          vulkanLoaderBytes: 1500000,
          vulkanLoaderMtimeMs: 1700000000000,
          libmpvBytes: 64000000,
          libmpvMtimeMs: 1700000001000,
          appVersion: '0.10.6',
        ),
      ];
      for (final mutated in mutations) {
        final result = StartupEnvFastPassPolicy.evaluate(
          cached: validCache(),
          current: mutated,
          nowUtc: now,
        );
        expect(result.allowOptimistic, isFalse);
        expect(result.reason, StartupFastPassReason.signatureMismatch);
      }
    });

    test('expires old cache and future-skewed timestamps (>1 day)', () {
      final expired = StartupEnvFastPassPolicy.evaluate(
        cached: validCache(
          verifiedAtUtcIso:
              now.subtract(const Duration(days: 30, minutes: 1)).toIso8601String(),
        ),
        current: baseSignature,
        nowUtc: now,
      );
      expect(expired.allowOptimistic, isFalse);
      expect(expired.reason, StartupFastPassReason.cacheExpired);

      final futureSkewed = StartupEnvFastPassPolicy.evaluate(
        cached: validCache(
          verifiedAtUtcIso:
              now.add(const Duration(days: 1, minutes: 1)).toIso8601String(),
        ),
        current: baseSignature,
        nowUtc: now,
      );
      expect(futureSkewed.allowOptimistic, isFalse);
      expect(futureSkewed.reason, StartupFastPassReason.cacheExpired);
    });
  });

  group('AmbientTintColor', () {
    ({double h, double s, double l}) rgbToHsl(int argb) {
      final r = ((argb >> 16) & 0xFF) / 255.0;
      final g = ((argb >> 8) & 0xFF) / 255.0;
      final b = (argb & 0xFF) / 255.0;
      final maxC = math.max(r, math.max(g, b));
      final minC = math.min(r, math.min(g, b));
      final d = maxC - minC;
      final l = (maxC + minC) * 0.5;
      var h = 0.0;
      if (d > 0) {
        if (maxC == r) {
          h = ((g - b) / d) % 6.0;
        } else if (maxC == g) {
          h = ((b - r) / d) + 2.0;
        } else {
          h = ((r - g) / d) + 4.0;
        }
        h *= 60.0;
        if (h < 0) h += 360.0;
      }
      final s = d == 0 ? 0.0 : d / (1.0 - (2.0 * l - 1.0).abs());
      return (h: h, s: s, l: l);
    }

    Uint8List solidRgba(int r, int g, int b, {int a = 255, int side = 8}) {
      final bytes = Uint8List(side * side * 4);
      for (var i = 0; i < bytes.length; i += 4) {
        bytes[i] = r;
        bytes[i + 1] = g;
        bytes[i + 2] = b;
        bytes[i + 3] = a;
      }
      return bytes;
    }

    test('clamps dark muted RGB (55, 40, 72) into perceptible HSL bounds', () {
      const darkPurple = 0xFF372848; // (55, 40, 72)
      final clamped = AmbientTintColor.clampAmbientTintArgb(darkPurple);
      expect((clamped >> 24) & 0xFF, 0xFF);
      final hsl = rgbToHsl(clamped);
      expect(
        hsl.l,
        inInclusiveRange(
          AmbientTintColor.minLightness,
          AmbientTintColor.maxLightness,
        ),
      );
      expect(
        hsl.s,
        inInclusiveRange(
          AmbientTintColor.minSaturation,
          AmbientTintColor.maxSaturation,
        ),
      );
      // Hue remains purple (~268 degrees).
      expect(hsl.h, inInclusiveRange(255, 280));
    });

    test('extractFromRgba rejects invalid/achromatic/dark buffers and clamps valid covers', () {
      expect(
        AmbientTintColor.extractFromRgba(Uint8List(10), 2, 2),
        isNull,
      );
      expect(
        AmbientTintColor.extractFromRgba(Uint8List(16), 0, 4),
        isNull,
      );
      expect(
        AmbientTintColor.extractFromRgba(solidRgba(120, 120, 120), 8, 8),
        isNull,
      );
      expect(
        AmbientTintColor.extractFromRgba(solidRgba(16, 12, 20), 8, 8),
        isNull,
      );

      final darkCover = AmbientTintColor.extractFromRgba(
        solidRgba(55, 40, 72),
        8,
        8,
      );
      expect(darkCover, isNotNull);
      final hsl = rgbToHsl(darkCover!);
      expect(
        hsl.l,
        inInclusiveRange(
          AmbientTintColor.minLightness,
          AmbientTintColor.maxLightness,
        ),
      );
      expect(
        hsl.s,
        inInclusiveRange(
          AmbientTintColor.minSaturation,
          AmbientTintColor.maxSaturation,
        ),
      );
    });

    test('resolveHomeGlowPalette separates neutral OFF glow from vivid ON glow', () {
      final off = AmbientTintColor.resolveHomeGlowPalette(ambientTintArgb: null);
      expect(off.hasCoverTint, isFalse);
      expect(off.matrixAccentTintArgb, AmbientTintColor.neutralOffGlowRgb);
      expect((off.primaryGlowArgb >> 24) & 0xFF, lessThanOrEqualTo(0x10));
      final offHsl = rgbToHsl(off.matrixAccentTintArgb);
      expect(offHsl.s, lessThan(0.25));

      final on = AmbientTintColor.resolveHomeGlowPalette(
        ambientTintArgb: 0xFF372848,
      );
      expect(on.hasCoverTint, isTrue);
      expect((on.primaryGlowArgb >> 24) & 0xFF, greaterThan(0x28));
      final onHsl = rgbToHsl(on.matrixAccentTintArgb);
      expect(onHsl.l, greaterThan(offHsl.l));
      expect(onHsl.s, greaterThan(offHsl.s));
    });
  });
}
