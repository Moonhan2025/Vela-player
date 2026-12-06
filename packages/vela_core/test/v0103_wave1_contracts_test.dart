import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('UpdateProgressSnapshot bytesPerSecond & transfer formatting', () {
    test('round-trips bytesPerSecond and omits when null', () {
      const base = UpdateProgressSnapshot(
        phase: UpdatePhase.downloading,
        receivedBytes: 1024,
        totalBytes: 4096,
      );
      expect(base.toJson().containsKey('bytesPerSecond'), isFalse);

      final withRate = base.copyWith(bytesPerSecond: 2048);
      final encoded = jsonDecode(jsonEncode(withRate.toJson())) as Map<String, Object?>;
      expect(encoded['bytesPerSecond'], 2048);
      expect(UpdateProgressSnapshot.fromJson(encoded).bytesPerSecond, 2048);

      final cleared = withRate.copyWith(bytesPerSecond: null);
      expect(cleared.bytesPerSecond, isNull);
    });

    test('fromJson falls back to null on negative or non-integer bytesPerSecond', () {
      expect(
        UpdateProgressSnapshot.fromJson({
          'phase': 'downloading',
          'bytesPerSecond': -1,
        }).bytesPerSecond,
        isNull,
      );
      expect(
        UpdateProgressSnapshot.fromJson({
          'phase': 'downloading',
          'bytesPerSecond': -500,
        }).bytesPerSecond,
        isNull,
      );
      expect(
        UpdateProgressSnapshot.fromJson({
          'phase': 'downloading',
          'bytesPerSecond': 'fast',
        }).bytesPerSecond,
        isNull,
      );
      expect(
        UpdateProgressSnapshot.fromJson({
          'phase': 'downloading',
          'bytesPerSecond': 12.5,
        }).bytesPerSecond,
        isNull,
      );
      expect(
        UpdateProgressSnapshot.fromJson({
          'phase': 'downloading',
          'bytesPerSecond': 0,
        }).bytesPerSecond,
        0,
      );
    });

    test('formatTransferBytes formats IEC thresholds accurately', () {
      expect(formatTransferBytes(-10), '0 B');
      expect(formatTransferBytes(0), '0 B');
      expect(formatTransferBytes(1023), '1023 B');
      expect(formatTransferBytes(1024), '1.0 KB');
      expect(formatTransferBytes(512 * 1024), '512.0 KB');
      expect(formatTransferBytes(1024 * 1024), '1.0 MB');
      expect(formatTransferBytes((12.5 * 1024 * 1024).round()), '12.5 MB');
      expect(formatTransferBytes(1024 * 1024 * 1024), '1.00 GB');
    });

    test('formatTransferRate formats <=0, KB/s, and MB/s', () {
      expect(formatTransferRate(-100), '0 KB/s');
      expect(formatTransferRate(0), '0 KB/s');
      expect(formatTransferRate(512), '0.5 KB/s');
      expect(formatTransferRate(512 * 1024), '512.0 KB/s');
      expect(formatTransferRate(1024 * 1024), '1.00 MB/s');
      expect(formatTransferRate((4.25 * 1024 * 1024).round()), '4.25 MB/s');
    });

    test('formatDownloadProgress merges same-unit labels and appends rate', () {
      expect(
        formatDownloadProgress(
          receivedBytes: (12.5 * 1024 * 1024).round(),
          totalBytes: 50 * 1024 * 1024,
          bytesPerSecond: (4.25 * 1024 * 1024).round(),
        ),
        '12.5 / 50.0 MB · 4.25 MB/s',
      );
      expect(
        formatDownloadProgress(
          receivedBytes: 512 * 1024,
          totalBytes: 50 * 1024 * 1024,
        ),
        '512.0 KB / 50.0 MB',
      );
      expect(
        formatDownloadProgress(
          receivedBytes: (12.5 * 1024 * 1024).round(),
          totalBytes: null,
          bytesPerSecond: 512 * 1024,
        ),
        '12.5 MB · 512.0 KB/s',
      );
      expect(
        formatDownloadProgress(
          receivedBytes: 1024,
          totalBytes: 0,
          bytesPerSecond: 0,
        ),
        '1.0 KB',
      );
    });

    test('TransferRateWindow computes smoothed rate and handles edge cases', () {
      final window = TransferRateWindow(windowMs: 2000);
      expect(window.record(elapsedMs: 100, cumulativeBytes: 0), 0);
      // Same timestamp -> zero deltaMs -> 0 (no divide-by-zero)
      expect(window.record(elapsedMs: 100, cumulativeBytes: 500), 0);
      // +1000ms, +1000 bytes -> 1000 B/s
      expect(window.record(elapsedMs: 1100, cumulativeBytes: 1500), 1000);
      // Zero byte increment at +1000ms -> 500 B/s over 2000ms window
      expect(window.record(elapsedMs: 2100, cumulativeBytes: 1500), 500);
      // Stall past window -> 0 B/s
      window.record(elapsedMs: 4200, cumulativeBytes: 1500);
      expect(window.record(elapsedMs: 4500, cumulativeBytes: 1500), 0);

      // Clock rollback resets window safely instead of returning negative
      expect(window.record(elapsedMs: 3000, cumulativeBytes: 2000), 0);
      expect(window.record(elapsedMs: 3500, cumulativeBytes: 3000), 2000);

      // Cumulative bytes drop (restart) resets window safely
      expect(window.record(elapsedMs: 4000, cumulativeBytes: 100), 0);
      expect(window.record(elapsedMs: 4500, cumulativeBytes: 600), 1000);

      window.reset();
      expect(window.record(elapsedMs: 5000, cumulativeBytes: 1000), 0);
    });
  });

  group('AppRuntimePreferences & VelaVisualTokens migration', () {
    test('effectiveReduceMotion truth table and withLowMemoryMode', () {
      const defaults = AppRuntimePreferences.defaults;
      expect(defaults.lowMemoryMode, isFalse);
      expect(defaults.lowMemoryReduceMotion, isTrue);
      expect(defaults.effectiveReduceMotion, isFalse);

      final enabled = defaults.withLowMemoryMode(true);
      expect(enabled.lowMemoryMode, isTrue);
      expect(enabled.lowMemoryReduceMotion, isTrue);
      expect(enabled.effectiveReduceMotion, isTrue);

      final subDisabled = enabled.copyWith(lowMemoryReduceMotion: false);
      expect(subDisabled.effectiveReduceMotion, isFalse);

      // Turning lowMemoryMode off preserves lowMemoryReduceMotion=false
      final offPreserved = subDisabled.withLowMemoryMode(false);
      expect(offPreserved.lowMemoryMode, isFalse);
      expect(offPreserved.lowMemoryReduceMotion, isFalse);
      expect(offPreserved.effectiveReduceMotion, isFalse);

      // Re-enabling lowMemoryMode defaults lowMemoryReduceMotion back to true
      final reEnabled = offPreserved.withLowMemoryMode(true);
      expect(reEnabled.lowMemoryMode, isTrue);
      expect(reEnabled.lowMemoryReduceMotion, isTrue);
      expect(reEnabled.effectiveReduceMotion, isTrue);

      expect(
        reEnabled,
        const AppRuntimePreferences(
          allowMultiInstance: false,
          lowMemoryMode: true,
          lowMemoryReduceMotion: true,
        ),
      );
      expect(
        reEnabled.hashCode,
        const AppRuntimePreferences(
          allowMultiInstance: false,
          lowMemoryMode: true,
          lowMemoryReduceMotion: true,
        ).hashCode,
      );
    });

    test('fromJson falls back lowMemoryReduceMotion to true on missing or bad type', () {
      final legacy = AppRuntimePreferences.fromJson({'lowMemoryMode': true});
      expect(legacy.lowMemoryReduceMotion, isTrue);
      expect(legacy.effectiveReduceMotion, isTrue);

      final malformed = AppRuntimePreferences.fromJson({
        'lowMemoryMode': true,
        'lowMemoryReduceMotion': 'false',
      });
      expect(malformed.lowMemoryReduceMotion, isTrue);

      final explicitFalse = AppRuntimePreferences.fromJson({
        'lowMemoryMode': true,
        'lowMemoryReduceMotion': false,
      });
      expect(explicitFalse.lowMemoryReduceMotion, isFalse);
      expect(explicitFalse.effectiveReduceMotion, isFalse);
    });

    test('VelaVisualTokens.fromPreferences enforces lowMemoryMode migration', () {
      const legacyAppearanceWithMotionOff = AppearancePreferences(
        reduceMotion: true,
      );
      // Old user had reduceMotion=true, but lowMemoryMode=false -> no reduceMotion
      final migrated = VelaVisualTokens.fromPreferences(
        legacyAppearanceWithMotionOff,
        runtimePreferences: AppRuntimePreferences.defaults,
      );
      expect(migrated.reduceMotion, isFalse);

      // Low memory enabled + sub-toggle enabled -> reduceMotion=true
      final lowMem = VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults,
        runtimePreferences: const AppRuntimePreferences(
          lowMemoryMode: true,
          lowMemoryReduceMotion: true,
        ),
      );
      expect(lowMem.reduceMotion, isTrue);

      // Explicit override takes precedence
      final forcedOff = VelaVisualTokens.fromPreferences(
        legacyAppearanceWithMotionOff,
        runtimePreferences: const AppRuntimePreferences(lowMemoryMode: true),
        effectiveReduceMotion: false,
      );
      expect(forcedOff.reduceMotion, isFalse);
    });

    test('VelaProfileBackup imports/exports lowMemoryReduceMotion and legacy profiles', () {
      final exported = VelaProfileBackup.sanitized(
        exportedAtUtcIso: '2026-12-06T00:00:00Z',
        appVersion: '0.10.3',
        runtime: const AppRuntimePreferences(
          allowMultiInstance: true,
          lowMemoryMode: true,
          lowMemoryReduceMotion: false,
        ),
      );
      final jsonStr = exported.encodePrettyJson();
      final decoded = VelaProfileBackup.decodeAndValidate(jsonStr);
      expect(decoded.isValid, isTrue);
      expect(decoded.profile!.runtime, exported.runtime);

      // Legacy backup without lowMemoryReduceMotion inside runtime
      final rawMap = jsonDecode(jsonStr) as Map<String, Object?>;
      final runtimeMap = Map<String, Object?>.from(
        rawMap['runtime']! as Map<String, Object?>,
      )..remove('lowMemoryReduceMotion');
      rawMap['runtime'] = runtimeMap;
      final legacyResult = VelaProfileBackup.decodeAndValidate(jsonEncode(rawMap));
      expect(legacyResult.isValid, isTrue);
      expect(legacyResult.profile!.runtime!.lowMemoryReduceMotion, isTrue);
      expect(legacyResult.profile!.runtime!.lowMemoryMode, isTrue);
    });
  });
}
