import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('EnhancementPreferences', () {
    test('defaults are disabled S0 with no BYOR root', () {
      const defaults = EnhancementPreferences.defaults;
      expect(EnhancementPreferences.schemaVersion, 3);
      expect(defaults.enabled, isFalse);
      expect(defaults.preset, EnhancementPreset.s0Passthrough);
      expect(defaults.byorRoot, '');
      expect(defaults.hasByorRoot, isFalse);
      expect(defaults.runtimeSource, EnhancementRuntimeSource.none);
      expect(defaults.proxyOverride, '');
      expect(defaults.slotBindings, same(EnhancementSlotBindings.defaults));
    });

    test('toJson writes the frozen schema', () {
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s2AjiBalanced,
        byorRoot: 'D:/VelaRuntime',
      );
      expect(prefs.toJson(), <String, Object?>{
        'schemaVersion': 3,
        'enabled': true,
        'preset': 's2AjiBalanced',
        'byorRoot': 'D:/VelaRuntime',
        'runtimeSource': 'byor',
        'proxyOverride': '',
        'slotBindings': <String, Object?>{
          'upscaleOptionId': null,
          'interpolateOptionId': null,
          'dualEngineOptionId': null,
        },
        'customSlots': <Object?>[],
        'activeCustomSlotId': null,
        'globalEngineOverrides': <String, Object?>{
          'reuseHeldFrames': null,
          'logging': null,
        },
      });
    });

    test('JSON round-trip preserves all fields', () {
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s3RifeOnly,
        byorRoot: 'E:/BYOR/aji',
        slotBindings: EnhancementSlotBindings(
          interpolateOptionId: 'byor:s7:chain_2',
        ),
      );
      final decoded = jsonDecode(jsonEncode(prefs.toJson()));
      final restored = EnhancementPreferences.fromJson(decoded);

      expect(restored, isNotNull);
      expect(restored!.enabled, isTrue);
      expect(restored.preset, EnhancementPreset.s3RifeOnly);
      expect(restored.byorRoot, 'E:/BYOR/aji');
      expect(restored.slotBindings.toJson(), prefs.slotBindings.toJson());
      expect(
        restored.copyWith(enabled: false).slotBindings,
        same(restored.slotBindings),
      );
      expect(
        restored
            .copyWith(slotBindings: EnhancementSlotBindings.defaults)
            .slotBindings,
        same(EnhancementSlotBindings.defaults),
      );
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
      expect(restored.slotBindings, same(EnhancementSlotBindings.defaults));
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

    test('v1 and v2 preferences migrate with empty workshop settings', () {
      for (final version in [1, 2]) {
        final prefs = EnhancementPreferences.fromJson({
          'schemaVersion': version,
          'enabled': true,
          'preset': 's2AjiBalanced',
          'slotBindings': {'upscaleOptionId': 'managed:s2:chain_1'},
        })!;
        expect(prefs.preset, EnhancementPreset.s2AjiBalanced);
        expect(prefs.enabled, isTrue);
        expect(prefs.slotBindings.upscaleOptionId, 'managed:s2:chain_1');
        expect(prefs.customSlots, isEmpty);
        expect(prefs.activeCustomSlotId, isNull);
        expect(prefs.globalEngineOverrides.hasOverrides, isFalse);
      }
    });

    test('v3 preserves the workshop settings and removes active slots safely', () {
      const slot = CustomEnhancementSlot(id: 'a', name: 'A');
      const other = CustomEnhancementSlot(id: 'b', name: 'B');
      const prefs = EnhancementPreferences(
        enabled: true,
        preset: EnhancementPreset.s3RifeOnly,
        byorRoot: '',
        customSlots: [slot, other],
        activeCustomSlotId: 'a',
        globalEngineOverrides: GlobalEngineOverrides(logging: true),
      );
      final restored = EnhancementPreferences.fromJson(
        jsonDecode(jsonEncode(prefs.toJson())),
      )!;
      expect(restored.toJson(), prefs.toJson());
      expect(restored.activeCustomSlot?.name, 'A');
      expect(restored.globalEngineOverrides.logging, isTrue);
      expect(restored.withoutCustomSlot('b').activeCustomSlotId, 'a');
      final removed = restored.withoutCustomSlot('a');
      expect(removed.activeCustomSlotId, isNull);
      expect(removed.preset, EnhancementPreset.s0Passthrough);
      expect(removed.customSlots.single.id, 'b');
    });
  });

  group('EnhancementSlotBindings', () {
    test('separates chain IDs from different source slots and runtimes', () {
      const chain = EnhancementChainOption(
        id: 'managed:s2:chain_1',
        sourceSlot: 2,
        chainKey: 'chain_1',
        label: 'AnimeJaNai Balanced',
        slotCategory: EnhancementConfigurableSlot.upscale,
        origin: EnhancementChainOrigin.managed,
        usesRife: false,
      );
      final bindings = EnhancementSlotBindings.defaults
          .withBinding(chain.slotCategory, chain.id)
          .withBinding(EnhancementConfigurableSlot.interpolate, 'byor:s2:chain_1')
          .withBinding(
            EnhancementConfigurableSlot.dualEngine,
            'managed:s1:chain_1',
          );
      final decoded = EnhancementSlotBindings.fromJson(bindings.toJson());
      expect(decoded.toJson(), <String, Object?>{
        'upscaleOptionId': 'managed:s2:chain_1',
        'interpolateOptionId': 'byor:s2:chain_1',
        'dualEngineOptionId': 'managed:s1:chain_1',
      });
      expect(decoded.optionIdFor(chain.slotCategory), chain.id);
      expect(chain.modelSummary, isEmpty);

      final updated = decoded.withBinding(chain.slotCategory, null);
      expect(updated.optionIdFor(chain.slotCategory), isNull);
      expect(updated.interpolateOptionId, 'byor:s2:chain_1');
      expect(updated.dualEngineOptionId, 'managed:s1:chain_1');
      expect(decoded.upscaleOptionId, chain.id);
    });

    test('trims valid IDs and normalizes malformed IDs', () {
      final bindings = EnhancementSlotBindings.fromJson(<Object?, Object?>{
        'upscaleOptionId': 1,
        'interpolateOptionId': '  byor:s13:chain_2  ',
        'dualEngineOptionId': 'managed:chain_1',
      });
      expect(bindings.upscaleOptionId, isNull);
      expect(bindings.interpolateOptionId, 'byor:s13:chain_2');
      expect(bindings.dualEngineOptionId, isNull);
      for (final invalid in <String>[
        ' ',
        'other:s2:chain_1',
        'byor:s-1:chain_1',
      ]) {
        expect(
          bindings
              .withBinding(EnhancementConfigurableSlot.interpolate, invalid)
              .interpolateOptionId,
          isNull,
        );
      }
      expect(
        EnhancementSlotBindings.fromJson('corrupt'),
        same(EnhancementSlotBindings.defaults),
      );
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
