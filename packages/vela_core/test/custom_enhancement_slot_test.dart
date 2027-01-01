import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('post processing clamps all ranges and emits only allowed properties', () {
    const config = MpvPostProcessConfig(
      deband: true,
      debandIterations: 9,
      debandThreshold: -1.0,
      debandRange: 0.0,
      debandGrain: 90.0,
      sharpen: -3.0,
      brightness: 101,
      contrast: -101,
      saturation: 200,
      gamma: -200,
      scalePreset: MpvScalePreset.spline36,
      toneMapping: MpvToneMapping.bt2446a,
      glslShaderPaths: ['local-filter.glsl'],
    );

    expect(MpvPostProcessConfig.identity.isIdentity, isTrue);
    expect(config.hasGlslShaders, isTrue);
    expect(config.isIdentity, isFalse);
    expect(config.toMpvProperties(), {
      'deband': 'yes',
      'deband-iterations': '4',
      'deband-threshold': '0.0',
      'deband-range': '1.0',
      'deband-grain': '64.0',
      'sharpen': '-2.0',
      'scale': 'spline36',
      'cscale': 'spline36',
      'dscale': 'spline36',
      'brightness': '100',
      'contrast': '-100',
      'saturation': '100',
      'gamma': '-100',
      'tone-mapping': 'bt.2446a',
    });
    expect(
      MpvPostProcessConfig.baselinePropertyNames.toSet(),
      {...config.toMpvProperties().keys, 'glsl-shaders'},
    );
    expect(MpvPostProcessConfig.fromJson(config.toJson()).toJson(), config.toJson());
  });

  const cascade = CustomEnhancementChain(
    upscale: true,
    modelNames: ['model-a', 'model-b', 'model-c'],
    preUpscaleResizeFactor: 0.75,
    preUpscaleResizeHeight: 720,
    rife: true,
    rifeModel: '426',
    rifeFactorNumerator: 5,
    rifeFactorDenominator: 2,
    rifeSceneDetectThreshold: 0.2,
    rifeSceneDetectEnhanced: true,
    rifeEnsemble: true,
    rifeBeforeUpscale: false,
  );

  test('chain writes the AnimeJaNai 3.12.5 keys for all three indices', () {
    for (final index in [1, 2, 3]) {
      final entries = cascade.toIniEntries(index);
      expect(entries, {
        'chain_${index}_min_resolution': '960x540',
        'chain_${index}_max_resolution': '1920x1080',
        'chain_${index}_min_fps': '0.0',
        'chain_${index}_max_fps': '31.0',
        'chain_${index}_upscale': 'yes',
        'chain_${index}_model_1_name': 'model-a',
        'chain_${index}_model_2_name': 'model-b',
        'chain_${index}_model_3_name': 'model-c',
        'chain_${index}_model_1_resize_factor_before_upscale': '75',
        'chain_${index}_model_1_resize_height_before_upscale': '720',
        'chain_${index}_rife': 'yes',
        'chain_${index}_rife_model': '426',
        'chain_${index}_rife_factor_numerator': '5',
        'chain_${index}_rife_factor_denominator': '2',
        'chain_${index}_rife_scene_detect_threshold': '0.2',
        'chain_${index}_rife_scene_detect_enhanced': 'yes',
        'chain_${index}_rife_ensemble': 'yes',
        'chain_${index}_rife_before_upscale': 'no',
      });
    }
    expect(() => cascade.toIniEntries(0), throwsRangeError);
    expect(() => cascade.toIniEntries(4), throwsRangeError);
    expect(cascade.effectiveRifeFactor, 2.5);
    expect(cascade.copyWith(clearPreUpscaleResizeFactor: true)
        .preUpscaleResizeFactor, isNull);
    expect(CustomEnhancementChain.fromJson(cascade.toJson()).toJson(), cascade.toJson());
  });

  test('pre-upscale resize converts ratios and clamps INI percentages', () {
    const cases = [
      (0.005, '1'),
      (0.5, '50'),
      (0.625, '62.5'),
      (0.75, '75'),
      (1.0, '100'),
      (4.0, '400'),
      (4.5, '4.5'),
      (75.0, '75'),
      (401.0, '400'),
    ];
    for (final (factor, percentage) in cases) {
      final chain = cascade.copyWith(
        preUpscaleResizeFactor: factor,
        clearPreUpscaleResizeHeight: true,
      );
      final restored = CustomEnhancementChain.fromJson(chain.toJson());
      expect(restored.preUpscaleResizeFactor, factor);
      expect(
        restored.toIniEntries(1)['chain_1_model_1_resize_factor_before_upscale'],
        percentage,
        reason: 'input factor $factor',
      );
    }
  });

  test('slot round-trips local JSON and tracks active risks', () {
    const slot = CustomEnhancementSlot(
      id: 'slot-a',
      name: 'Sharp',
      chains: [cascade, CustomEnhancementChain(rife: true)],
      postProcess: MpvPostProcessConfig(glslShaderPaths: ['filters/local.glsl']),
      unlockRangeEnvelope: true,
      isExperimental: true,
      speedPolicy: CustomSlotSpeedPolicy.allowSpeed,
      extraRawKeys: {'buffer_limit': '3'},
    );

    expect(slot.usesUpscale, isTrue);
    expect(slot.usesRife, isTrue);
    expect(slot.requiresAiRuntime, isTrue);
    expect(slot.isPurePostProcess, isFalse);
    expect(slot.maxRifeFactor, 2.5);
    expect(slot.activeHighRiskFeatures, {
      EnhancementHighRiskFeature.unlockRangeEnvelope,
      EnhancementHighRiskFeature.preUpscaleResize,
      EnhancementHighRiskFeature.tripleModelCascade,
      EnhancementHighRiskFeature.rawSlotIni,
    });
    expect(slot.toSlotIniLines(), containsAll([
      '# vela-custom-slot=slot-a',
      'profile_name=Sharp',
      'chain_1_model_3_name=model-c',
      'chain_2_rife=yes',
      'buffer_limit=3',
    ]));
    expect(
      CustomEnhancementSlot.fromJson(jsonDecode(jsonEncode(slot.toJson())))!.toJson(),
      slot.toJson(),
    );
    final imported = CustomEnhancementSlot.fromImportJson(
      slot.toSanitizedExportJson(),
      overrideId: 'slot-b',
    )!;
    expect(imported.id, 'slot-b');
    expect(imported.name, slot.name);
    expect(imported.postProcess.hasGlslShaders, isFalse);
    expect(imported.speedPolicy, CustomSlotSpeedPolicy.allowSpeed);
    expect(imported.extraRawKeys, slot.extraRawKeys);

    const pure = CustomEnhancementSlot(id: 'pure', name: 'Pure');
    expect(pure.isPurePostProcess, isTrue);
    expect(pure.maxRifeFactor, 1.0);
  });

  test('Raw INI parses slot entries, whole-line comments and CRLF', () {
    final parsed = parseAndValidateCustomSlotRawIni(
      ' # comment\r\n; comment\r\n\r\n cache_size =  7\r\nmode=fast=on',
    );
    expect(parsed.isValid, isTrue);
    expect(parsed.sanitizedKeys, {'cache_size': '7', 'mode': 'fast=on'});
    for (final key in [
      'backend', 'native', 'backend_auto_fallback', 'config_version',
      'default_slot', 'vf', 'profile_name', 'Vf', 'välué', 'bad-key',
    ]) {
      expect(validateCustomSlotRawIni({key: 'x'}).isValid, isFalse, reason: key);
    }
    for (final value in ['a\nb', '[global]', '../x', '${String.fromCharCode(67)}:/private']) {
      expect(validateCustomSlotRawIni({'name': value}).isValid, isFalse);
    }
    expect(parseAndValidateCustomSlotRawIni('[slot_2]\nmode=no').isValid, isFalse);
    expect(parseAndValidateCustomSlotRawIni('mode=1\nmode=2').isValid, isFalse);
    expect(validateCustomSlotRawIni({
      for (var i = 0; i < 32; i++) 'key_$i': 'x',
    }).isValid, isTrue);
    expect(validateCustomSlotRawIni({
      for (var i = 0; i < 33; i++) 'key_$i': 'x',
    }).isValid, isFalse);
  });

  test('global overrides serialize only logging and held frames', () {
    final overrides = GlobalEngineOverrides.fromJson({
      'backend': 'DirectML',
      'native': 'off',
      'backendAutoFallback': true,
      'reuseHeldFrames': false,
      'logging': true,
    });
    expect(GlobalEngineOverrides.defaults.hasOverrides, isFalse);
    expect(overrides.hasOverrides, isTrue);
    expect(overrides.toGlobalIniEntries(), {
      'reuse_held_frames': 'no',
      'logging': 'yes',
    });
    expect(GlobalEngineOverrides.fromJson(overrides.toJson()).toJson(), overrides.toJson());
    expect(overrides.copyWith(clearLogging: true).toGlobalIniEntries(), {
      'reuse_held_frames': 'no',
    });
  });

  test('slot speed policy layers explicit overrides over the existing lock', () {
    const spec = QualitySlotSpec(
      slotIndex: 4,
      name: 'Pure',
      tier: QualityTier.custom,
      backend: QualityBackendKind.glsl,
      customSlotId: 'pure',
      isPurePostProcess: true,
    );
    expect(spec.customSlotId, 'pure');
    expect(SpeedLockPolicy.isLockedForSlot(
      activeSlot: spec.slotIndex,
      allowSpeedWithEnhancement: false,
      isPurePostProcess: spec.isPurePostProcess,
      speedPolicy: spec.speedPolicy,
    ), isFalse);
    expect(SpeedLockPolicy.isLockedForSlot(
      activeSlot: 4,
      allowSpeedWithEnhancement: false,
    ), isTrue);
    expect(SpeedLockPolicy.isLockedForSlot(
      activeSlot: 4,
      allowSpeedWithEnhancement: false,
      speedPolicy: CustomSlotSpeedPolicy.allowSpeed,
    ), isFalse);
    expect(SpeedLockPolicy.isLockedForSlot(
      activeSlot: 4,
      allowSpeedWithEnhancement: true,
      isPurePostProcess: true,
      speedPolicy: CustomSlotSpeedPolicy.alwaysLock1x,
    ), isTrue);
  });
}
