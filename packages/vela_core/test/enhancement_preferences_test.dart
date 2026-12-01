import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('EnhancementPreferences', () {
    test('defaults are disabled S0 with no BYOR root', () {
      const defaults = EnhancementPreferences.defaults;
      expect(EnhancementPreferences.schemaVersion, 2);
      expect(defaults.enabled, isFalse);
      expect(defaults.preset, EnhancementPreset.s0Passthrough);
      expect(defaults.byorRoot, '');
      expect(defaults.hasByorRoot, isFalse);
      expect(defaults.runtimeSource, EnhancementRuntimeSource.none);
      expect(defaults.proxyOverride, '');
    });

    test('toJson writes the frozen schema', () {
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s2AjiBalanced,
        byorRoot: 'D:/VelaRuntime',
      );
      expect(prefs.toJson(), <String, Object?>{
        'schemaVersion': 2,
        'enabled': true,
        'preset': 's2AjiBalanced',
        'byorRoot': 'D:/VelaRuntime',
        'runtimeSource': 'byor',
        'proxyOverride': '',
      });
    });

    test('JSON round-trip preserves all fields', () {
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s3RifeOnly,
        byorRoot: 'E:/BYOR/aji',
      );
      final decoded = jsonDecode(jsonEncode(prefs.toJson()));
      final restored = EnhancementPreferences.fromJson(decoded);

      expect(restored, isNotNull);
      expect(restored!.enabled, isTrue);
      expect(restored.preset, EnhancementPreset.s3RifeOnly);
      expect(restored.byorRoot, 'E:/BYOR/aji');
    });

    test('fromJson(null) reports an absent preference file', () {
      expect(EnhancementPreferences.fromJson(null), isNull);
    });

    test('non-map payload falls back to defaults', () {
      final restored = EnhancementPreferences.fromJson('corrupted');
      expect(restored, isNotNull);
      expect(restored!.enabled, isFalse);
      expect(restored.preset, EnhancementPreset.s0Passthrough);
      expect(restored.byorRoot, '');
    });

    test('invalid field types fall back field by field', () {
      final restored = EnhancementPreferences.fromJson(<Object?, Object?>{
        'enabled': 'yes',
        'preset': 42,
        'byorRoot': 7,
      });
      expect(restored, isNotNull);
      expect(restored!.enabled, isFalse);
      expect(restored.preset, EnhancementPreset.s0Passthrough);
      expect(restored.byorRoot, '');
    });

    test('unknown preset names fall back to S0', () {
      final restored = EnhancementPreferences.fromJson(<String, Object?>{
        'preset': 's9NcTestOnly',
      });
      expect(restored!.preset, EnhancementPreset.s0Passthrough);
    });

    test('valid preset names are restored and roots trimmed', () {
      final restored = EnhancementPreferences.fromJson(<String, Object?>{
        'enabled': true,
        'preset': 's1UpscaleRife',
        'byorRoot': '  D:/VelaRuntime  ',
      });
      expect(restored!.enabled, isTrue);
      expect(restored.preset, EnhancementPreset.s1UpscaleRife);
      expect(restored.byorRoot, 'D:/VelaRuntime');
      expect(restored.hasByorRoot, isTrue);
    });

    test('unknown/newer schema versions are tolerated', () {
      final restored = EnhancementPreferences.fromJson(<String, Object?>{
        'schemaVersion': 99,
        'enabled': true,
        'preset': 's3RifeOnly',
        'byorRoot': 'D:/BYOR',
      });
      expect(restored!.enabled, isTrue);
      expect(restored.preset, EnhancementPreset.s3RifeOnly);
      expect(restored.byorRoot, 'D:/BYOR');
    });
  });

  group('EnhancementNativeFirst', () {
    test('locks TensorRT native without silent fallback', () {
      expect(EnhancementNativeFirst.backend, 'TensorRT');
      expect(EnhancementNativeFirst.native, 'on');
      expect(EnhancementNativeFirst.backendAutoFallback, 'no');
    });
  });
}