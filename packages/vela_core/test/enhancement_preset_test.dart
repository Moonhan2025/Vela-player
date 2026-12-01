import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

QualitySlotSpec _slot(
  int index, {
  QualityTier tier = QualityTier.flagship,
  bool upscale = true,
  bool rife = true,
  bool experimental = false,
  String name = '',
}) {
  return QualitySlotSpec(
    slotIndex: index,
    name: name.isEmpty ? '槽位 $index' : name,
    tier: tier,
    backend: QualityBackendKind.tensorRt,
    usesUpscale: upscale,
    usesRife: rife,
    isExperimental: experimental,
  );
}

void main() {
  group('EnhancementPreset metadata', () {
    test('indexes and short labels follow the S0–S3 ladder', () {
      expect(EnhancementPreset.s0Passthrough.index, 0);
      expect(EnhancementPreset.s1UpscaleRife.index, 1);
      expect(EnhancementPreset.s2AjiBalanced.index, 2);
      expect(EnhancementPreset.s3RifeOnly.index, 3);
      expect(EnhancementPreset.s0Passthrough.shortLabel, 'S0');
      expect(EnhancementPreset.s1UpscaleRife.shortLabel, 'S1');
      expect(EnhancementPreset.s2AjiBalanced.shortLabel, 'S2');
      expect(EnhancementPreset.s3RifeOnly.shortLabel, 'S3');
    });

    test('display names match the frozen Chinese labels', () {
      expect(EnhancementPreset.s0Passthrough.displayName, 'S0 原画直通');
      expect(EnhancementPreset.s1UpscaleRife.displayName, 'S1 超分 + RIFE 4.26');
      expect(
        EnhancementPreset.s2AjiBalanced.displayName,
        'S2 AnimeJaNai V3.1 Balanced',
      );
      expect(EnhancementPreset.s3RifeOnly.displayName, 'S3 纯 RIFE 4.26');
    });

    test('runtime/upscale/RIFE requirements', () {
      expect(EnhancementPreset.s0Passthrough.requiresRuntime, isFalse);
      expect(EnhancementPreset.s1UpscaleRife.requiresRuntime, isTrue);
      expect(EnhancementPreset.s2AjiBalanced.requiresRuntime, isTrue);
      expect(EnhancementPreset.s3RifeOnly.requiresRuntime, isTrue);

      expect(EnhancementPreset.s0Passthrough.usesUpscale, isFalse);
      expect(EnhancementPreset.s0Passthrough.usesRife, isFalse);
      expect(EnhancementPreset.s1UpscaleRife.usesUpscale, isTrue);
      expect(EnhancementPreset.s1UpscaleRife.usesRife, isTrue);
      expect(EnhancementPreset.s2AjiBalanced.usesUpscale, isTrue);
      expect(EnhancementPreset.s2AjiBalanced.usesRife, isFalse);
      expect(EnhancementPreset.s3RifeOnly.usesUpscale, isFalse);
      expect(EnhancementPreset.s3RifeOnly.usesRife, isTrue);
    });
  });

  group('EnhancementPresetResolver', () {
    test('S0 always resolves to slot 0, even without slots', () {
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s0Passthrough,
          slots: const <QualitySlotSpec>[],
        ),
        0,
      );
    });

    test('S1 picks the lowest-index non-experimental flagship slot', () {
      final slots = <QualitySlotSpec>[
        _slot(5),
        _slot(2, experimental: true),
        _slot(1, name: 'HD Upscale + RIFE 2x'),
        _slot(3, tier: QualityTier.upscaleOnly, rife: false),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s1UpscaleRife,
          slots: slots,
        ),
        1,
      );
    });

    test('S1 ignores upscale-only and interpolation-only slots', () {
      final slots = <QualitySlotSpec>[
        _slot(1, tier: QualityTier.upscaleOnly, rife: false),
        _slot(2, tier: QualityTier.interpolationOnly, upscale: false),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s1UpscaleRife,
          slots: slots,
        ),
        isNull,
      );
    });

    test('S2 picks the first balanced V3.1 upscale-only slot', () {
      final slots = <QualitySlotSpec>[
        _slot(1, tier: QualityTier.upscaleOnly, rife: false, name: 'HD Upscale'),
        _slot(
          2,
          tier: QualityTier.upscaleOnly,
          rife: false,
          name: 'V3.1Sharp1 Balanced',
          experimental: true,
        ),
        _slot(
          3,
          tier: QualityTier.upscaleOnly,
          rife: false,
          name: 'V3.1Sharp1 Balanced',
        ),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s2AjiBalanced,
          slots: slots,
        ),
        3,
      );
    });

    test('S2 matches balanced/v3.1 case-insensitively', () {
      final slots = <QualitySlotSpec>[
        _slot(
          4,
          tier: QualityTier.upscaleOnly,
          rife: false,
          name: '2x animejanai v3.1 BALANCED',
        ),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s2AjiBalanced,
          slots: slots,
        ),
        4,
      );
    });

    test('S2 excludes nc_test_only / test-only names even when not flagged',
        () {
      final slots = <QualitySlotSpec>[
        _slot(
          2,
          tier: QualityTier.upscaleOnly,
          rife: false,
          name: 'AnimeJaNai_V2_Compact_2x_nc_test_only',
        ),
        _slot(
          3,
          tier: QualityTier.upscaleOnly,
          rife: false,
          name: 'Balanced test-only',
        ),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s2AjiBalanced,
          slots: slots,
        ),
        isNull,
      );
    });

    test('S3 picks the first non-experimental interpolation-only slot', () {
      final slots = <QualitySlotSpec>[
        _slot(
          1,
          tier: QualityTier.interpolationOnly,
          upscale: false,
          experimental: true,
          name: 'RIFE 2x',
        ),
        _slot(
          2,
          tier: QualityTier.interpolationOnly,
          upscale: false,
          name: '纯 RIFE 4.26',
        ),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s3RifeOnly,
          slots: slots,
        ),
        2,
      );
    });

    test('S3 ignores flagship slots', () {
      final slots = <QualitySlotSpec>[_slot(1)];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s3RifeOnly,
          slots: slots,
        ),
        isNull,
      );
    });

    test('returns null when no compatible slot exists', () {
      final slots = <QualitySlotSpec>[
        _slot(1),
        _slot(2, tier: QualityTier.upscaleOnly, rife: false),
      ];
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s3RifeOnly,
          slots: slots,
        ),
        isNull,
      );
      expect(
        EnhancementPresetResolver.resolveSlot(
          preset: EnhancementPreset.s2AjiBalanced,
          slots: const <QualitySlotSpec>[],
        ),
        isNull,
      );
    });
  });
}