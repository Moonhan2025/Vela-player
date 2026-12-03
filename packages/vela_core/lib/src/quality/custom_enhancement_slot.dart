import 'package:meta/meta.dart';

import '../json_fields.dart';

const int kMaxCustomEnhancementSlots = 5;
const String kCustomSlotMarkerPrefix = '# vela-custom-slot=';

enum CustomSlotSpeedPolicy { followGlobalLock, alwaysLock1x, allowSpeed }

enum MpvScalePreset {
  mpvDefault('default', '默认'),
  spline36('spline36', 'Spline36（均衡）'),
  ewaLanczosSharp('ewa_lanczossharp', 'EWA Lanczos Sharp（锐利）'),
  hermite('hermite', 'Hermite（柔和缩降）'),
  bilinear('bilinear', 'Bilinear（极速）');

  const MpvScalePreset(this.storageKey, this.displayLabel);
  final String storageKey;
  final String displayLabel;

  static MpvScalePreset fromStorage(Object? raw) => values.firstWhere(
    (preset) => preset.storageKey == raw,
    orElse: () => mpvDefault,
  );
}

enum MpvToneMapping {
  auto('auto', '自动'),
  bt2446a('bt.2446a', 'BT.2446a'),
  spline('spline', 'Spline'),
  mobius('mobius', 'Mobius'),
  reinhard('reinhard', 'Reinhard'),
  hable('hable', 'Hable'),
  clip('clip', 'Clip');

  const MpvToneMapping(this.storageKey, this.displayLabel);
  final String storageKey;
  final String displayLabel;

  static MpvToneMapping fromStorage(Object? raw) => values.firstWhere(
    (mapping) => mapping.storageKey == raw,
    orElse: () => auto,
  );
}

enum EnhancementHighRiskFeature {
  unlockRangeEnvelope,
  preUpscaleResize,
  tripleModelCascade,
  globalEngineOverrides,
  rawSlotIni,
}

@immutable
final class MpvPostProcessConfig {
  const MpvPostProcessConfig({
    this.deband = false,
    this._debandIterations = 1,
    this._debandThreshold = 32.0,
    this._debandRange = 16.0,
    this._debandGrain = 24.0,
    this._sharpen = 0.0,
    this.scalePreset = MpvScalePreset.mpvDefault,
    this._brightness = 0,
    this._contrast = 0,
    this._saturation = 0,
    this._gamma = 0,
    this.toneMapping = MpvToneMapping.auto,
    this.glslShaderPaths = const <String>[],
  });

  static const MpvPostProcessConfig identity = MpvPostProcessConfig();

  /// Properties whose baseline the desktop must capture and restore.
  static const List<String> baselinePropertyNames = <String>[
    'deband',
    'deband-iterations',
    'deband-threshold',
    'deband-range',
    'deband-grain',
    'sharpen',
    'scale',
    'cscale',
    'dscale',
    'brightness',
    'contrast',
    'saturation',
    'gamma',
    'tone-mapping',
    'glsl-shaders',
  ];

  final bool deband;
  final int _debandIterations;
  final double _debandThreshold;
  final double _debandRange;
  final double _debandGrain;
  final double _sharpen;
  final MpvScalePreset scalePreset;
  final int _brightness;
  final int _contrast;
  final int _saturation;
  final int _gamma;
  final MpvToneMapping toneMapping;
  final List<String> glslShaderPaths;

  int get debandIterations => _debandIterations.clamp(1, 4);
  double get debandThreshold => jsonDouble(_debandThreshold, 0, 128) ?? 32.0;
  double get debandRange => jsonDouble(_debandRange, 1, 64) ?? 16.0;
  double get debandGrain => jsonDouble(_debandGrain, 0, 64) ?? 24.0;
  double get sharpen => jsonDouble(_sharpen, -2, 2) ?? 0.0;
  int get brightness => _brightness.clamp(-100, 100);
  int get contrast => _contrast.clamp(-100, 100);
  int get saturation => _saturation.clamp(-100, 100);
  int get gamma => _gamma.clamp(-100, 100);

  bool get hasGlslShaders => glslShaderPaths.isNotEmpty;

  bool get isIdentity =>
      deband == identity.deband &&
      debandIterations == identity.debandIterations &&
      debandThreshold == identity.debandThreshold &&
      debandRange == identity.debandRange &&
      debandGrain == identity.debandGrain &&
      sharpen == identity.sharpen &&
      scalePreset == identity.scalePreset &&
      brightness == identity.brightness &&
      contrast == identity.contrast &&
      saturation == identity.saturation &&
      gamma == identity.gamma &&
      toneMapping == identity.toneMapping &&
      !hasGlslShaders;

  /// The desktop applies shader paths separately after checking local files.
  Map<String, String> toMpvProperties() => <String, String>{
    'deband': _yesNo(deband),
    'deband-iterations': '$debandIterations',
    'deband-threshold': '$debandThreshold',
    'deband-range': '$debandRange',
    'deband-grain': '$debandGrain',
    'sharpen': '$sharpen',
    if (scalePreset != MpvScalePreset.mpvDefault) ...{
      'scale': scalePreset.storageKey,
      'cscale': scalePreset.storageKey,
      'dscale': scalePreset.storageKey,
    },
    'brightness': '$brightness',
    'contrast': '$contrast',
    'saturation': '$saturation',
    'gamma': '$gamma',
    'tone-mapping': toneMapping.storageKey,
  };

  Map<String, Object?> toSanitizedExportJson() => <String, Object?>{
    ...toJson(),
    'glslShaderPaths': const <String>[],
  };

  Map<String, Object?> toJson() => <String, Object?>{
    'deband': deband,
    'debandIterations': debandIterations,
    'debandThreshold': debandThreshold,
    'debandRange': debandRange,
    'debandGrain': debandGrain,
    'sharpen': sharpen,
    'scalePreset': scalePreset.storageKey,
    'brightness': brightness,
    'contrast': contrast,
    'saturation': saturation,
    'gamma': gamma,
    'toneMapping': toneMapping.storageKey,
    'glslShaderPaths': <String>[...glslShaderPaths],
  };

  factory MpvPostProcessConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return identity;
    return identity.copyWith(
      deband: jsonBool(raw['deband']),
      debandIterations: jsonInt(raw['debandIterations']),
      debandThreshold: _readDouble(raw['debandThreshold']),
      debandRange: _readDouble(raw['debandRange']),
      debandGrain: _readDouble(raw['debandGrain']),
      sharpen: _readDouble(raw['sharpen']),
      scalePreset: MpvScalePreset.fromStorage(raw['scalePreset']),
      brightness: jsonInt(raw['brightness']),
      contrast: jsonInt(raw['contrast']),
      saturation: jsonInt(raw['saturation']),
      gamma: jsonInt(raw['gamma']),
      toneMapping: MpvToneMapping.fromStorage(raw['toneMapping']),
      glslShaderPaths: jsonStrings(raw['glslShaderPaths']),
    );
  }

  MpvPostProcessConfig copyWith({
    bool? deband,
    int? debandIterations,
    double? debandThreshold,
    double? debandRange,
    double? debandGrain,
    double? sharpen,
    MpvScalePreset? scalePreset,
    int? brightness,
    int? contrast,
    int? saturation,
    int? gamma,
    MpvToneMapping? toneMapping,
    List<String>? glslShaderPaths,
  }) => MpvPostProcessConfig(
    deband: deband ?? this.deband,
    debandIterations: debandIterations ?? this.debandIterations,
    debandThreshold: debandThreshold ?? this.debandThreshold,
    debandRange: debandRange ?? this.debandRange,
    debandGrain: debandGrain ?? this.debandGrain,
    sharpen: sharpen ?? this.sharpen,
    scalePreset: scalePreset ?? this.scalePreset,
    brightness: brightness ?? this.brightness,
    contrast: contrast ?? this.contrast,
    saturation: saturation ?? this.saturation,
    gamma: gamma ?? this.gamma,
    toneMapping: toneMapping ?? this.toneMapping,
    glslShaderPaths: List<String>.unmodifiable(
      glslShaderPaths ?? this.glslShaderPaths,
    ),
  );
}

@immutable
final class CustomEnhancementChain {
  const CustomEnhancementChain({
    this.minResolution = '960x540',
    this.maxResolution = '1920x1080',
    this._minFps = 0.0,
    this._maxFps = 31.0,
    this.upscale = false,
    this.modelNames = const <String>[],
    this._preUpscaleResizeFactor,
    this._preUpscaleResizeHeight,
    this.rife = false,
    this.rifeModel = '426',
    this._rifeFactorNumerator = 2,
    this._rifeFactorDenominator = 1,
    this._rifeSceneDetectThreshold = 0.150,
    this.rifeSceneDetectEnhanced = false,
    this.rifeEnsemble = false,
    this.rifeBeforeUpscale = true,
  });

  static const CustomEnhancementChain purePostProcess = CustomEnhancementChain();
  static const int maxModelsPerChain = 3;

  final String minResolution;
  final String maxResolution;
  final double _minFps;
  final double _maxFps;
  final bool upscale;
  final List<String> modelNames;
  final double? _preUpscaleResizeFactor;
  final int? _preUpscaleResizeHeight;
  final bool rife;
  final String rifeModel;
  final int _rifeFactorNumerator;
  final int _rifeFactorDenominator;
  final double _rifeSceneDetectThreshold;
  final bool rifeSceneDetectEnhanced;
  final bool rifeEnsemble;
  final bool rifeBeforeUpscale;

  double get minFps => jsonDouble(_minFps, 0, double.maxFinite) ?? 0.0;
  double get maxFps => jsonDouble(_maxFps, 0, double.maxFinite) ?? 31.0;
  double? get preUpscaleResizeFactor {
    final factor = _preUpscaleResizeFactor;
    return factor != null && factor.isFinite && factor > 0 ? factor : null;
  }

  int? get preUpscaleResizeHeight {
    final height = _preUpscaleResizeHeight;
    return height != null && height > 0 ? height : null;
  }

  int get rifeFactorNumerator =>
      _rifeFactorNumerator > 0 ? _rifeFactorNumerator : 2;
  int get rifeFactorDenominator =>
      _rifeFactorDenominator > 0 ? _rifeFactorDenominator : 1;
  double get rifeSceneDetectThreshold =>
      jsonDouble(_rifeSceneDetectThreshold, 0, 1) ?? 0.150;

  Iterable<String> get _iniModelNames =>
      modelNames.where(_isIniText).take(maxModelsPerChain);

  bool get usesUpscale => upscale && _iniModelNames.isNotEmpty;
  bool get usesRife => rife;
  bool get usesAi => usesUpscale || usesRife;
  bool get usesTripleCascade =>
      upscale && _iniModelNames.length == maxModelsPerChain;
  bool get usesPreUpscaleResize => usesUpscale &&
      (preUpscaleResizeFactor != null || preUpscaleResizeHeight != null);
  double get effectiveRifeFactor =>
      usesRife ? rifeFactorNumerator / rifeFactorDenominator : 1.0;

  /// AnimeJaNai 3.12.5 keys use 1-based chain and model indices.
  Map<String, String> toIniEntries(int chainIndex) {
    RangeError.checkValueInInterval(
      chainIndex,
      1,
      CustomEnhancementSlot.maxChains,
      'chainIndex',
    );
    final prefix = 'chain_$chainIndex';
    final models = upscale ? _iniModelNames.toList() : const <String>[];
    final resizeFactor = preUpscaleResizeFactor;
    final resizeHeight = preUpscaleResizeHeight;
    return <String, String>{
      '${prefix}_min_resolution': _resolution(minResolution, '960x540'),
      '${prefix}_max_resolution': _resolution(maxResolution, '1920x1080'),
      '${prefix}_min_fps': '$minFps',
      '${prefix}_max_fps': '$maxFps',
      '${prefix}_upscale': _yesNo(models.isNotEmpty),
      for (var i = 0; i < models.length; i++)
        '${prefix}_model_${i + 1}_name': models[i],
      if (models.isNotEmpty && resizeFactor != null)
        '${prefix}_model_1_resize_factor_before_upscale':
            _resizePercentageForIni(resizeFactor),
      if (models.isNotEmpty && resizeHeight != null)
        '${prefix}_model_1_resize_height_before_upscale': '$resizeHeight',
      '${prefix}_rife': _yesNo(usesRife),
      '${prefix}_rife_model': usesRife ? _safeIniText(rifeModel, '426') : '',
      '${prefix}_rife_factor_numerator': '$rifeFactorNumerator',
      '${prefix}_rife_factor_denominator': '$rifeFactorDenominator',
      '${prefix}_rife_scene_detect_threshold': '$rifeSceneDetectThreshold',
      '${prefix}_rife_scene_detect_enhanced': _yesNo(rifeSceneDetectEnhanced),
      '${prefix}_rife_ensemble': _yesNo(rifeEnsemble),
      '${prefix}_rife_before_upscale': _yesNo(rifeBeforeUpscale),
    };
  }

  static String _resizePercentageForIni(double factor) {
    // AnimeJaNai 3.12.5 reads this INI key as a percentage.
    final percentage = (factor <= 4.0 ? factor * 100.0 : factor).clamp(1.0, 400.0);
    final whole = percentage.toInt();
    return percentage == whole ? whole.toString() : percentage.toString();
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'minResolution': minResolution,
    'maxResolution': maxResolution,
    'minFps': minFps,
    'maxFps': maxFps,
    'upscale': upscale,
    'modelNames': modelNames.take(maxModelsPerChain).toList(),
    'preUpscaleResizeFactor': preUpscaleResizeFactor,
    'preUpscaleResizeHeight': preUpscaleResizeHeight,
    'rife': rife,
    'rifeModel': rifeModel,
    'rifeFactorNumerator': rifeFactorNumerator,
    'rifeFactorDenominator': rifeFactorDenominator,
    'rifeSceneDetectThreshold': rifeSceneDetectThreshold,
    'rifeSceneDetectEnhanced': rifeSceneDetectEnhanced,
    'rifeEnsemble': rifeEnsemble,
    'rifeBeforeUpscale': rifeBeforeUpscale,
  };

  CustomEnhancementChain _withoutLocalPaths() => copyWith(
    minResolution: _resolution(minResolution, purePostProcess.minResolution),
    maxResolution: _resolution(maxResolution, purePostProcess.maxResolution),
    modelNames: modelNames.where((name) => !_localPath.hasMatch(name)).toList(),
    rifeModel: _portableText(rifeModel, fallback: purePostProcess.rifeModel),
  );

  factory CustomEnhancementChain.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return purePostProcess;
    return purePostProcess.copyWith(
      minResolution: jsonString(raw['minResolution']),
      maxResolution: jsonString(raw['maxResolution']),
      minFps: _readDouble(raw['minFps']),
      maxFps: _readDouble(raw['maxFps']),
      upscale: jsonBool(raw['upscale']),
      modelNames: jsonStrings(raw['modelNames']),
      preUpscaleResizeFactor: _readDouble(raw['preUpscaleResizeFactor']),
      preUpscaleResizeHeight: jsonInt(raw['preUpscaleResizeHeight']),
      rife: jsonBool(raw['rife']),
      rifeModel: jsonString(raw['rifeModel']),
      rifeFactorNumerator: jsonInt(raw['rifeFactorNumerator']),
      rifeFactorDenominator: jsonInt(raw['rifeFactorDenominator']),
      rifeSceneDetectThreshold: _readDouble(raw['rifeSceneDetectThreshold']),
      rifeSceneDetectEnhanced: jsonBool(raw['rifeSceneDetectEnhanced']),
      rifeEnsemble: jsonBool(raw['rifeEnsemble']),
      rifeBeforeUpscale: jsonBool(raw['rifeBeforeUpscale']),
    );
  }

  CustomEnhancementChain copyWith({
    String? minResolution,
    String? maxResolution,
    double? minFps,
    double? maxFps,
    bool? upscale,
    List<String>? modelNames,
    double? preUpscaleResizeFactor,
    int? preUpscaleResizeHeight,
    bool clearPreUpscaleResizeFactor = false,
    bool clearPreUpscaleResizeHeight = false,
    bool? rife,
    String? rifeModel,
    int? rifeFactorNumerator,
    int? rifeFactorDenominator,
    double? rifeSceneDetectThreshold,
    bool? rifeSceneDetectEnhanced,
    bool? rifeEnsemble,
    bool? rifeBeforeUpscale,
  }) => CustomEnhancementChain(
    minResolution: minResolution ?? this.minResolution,
    maxResolution: maxResolution ?? this.maxResolution,
    minFps: minFps ?? this.minFps,
    maxFps: maxFps ?? this.maxFps,
    upscale: upscale ?? this.upscale,
    modelNames: List<String>.unmodifiable(
      (modelNames ?? this.modelNames).take(maxModelsPerChain),
    ),
    preUpscaleResizeFactor: clearPreUpscaleResizeFactor
        ? null
        : preUpscaleResizeFactor ?? this.preUpscaleResizeFactor,
    preUpscaleResizeHeight: clearPreUpscaleResizeHeight
        ? null
        : preUpscaleResizeHeight ?? this.preUpscaleResizeHeight,
    rife: rife ?? this.rife,
    rifeModel: rifeModel ?? this.rifeModel,
    rifeFactorNumerator: rifeFactorNumerator ?? this.rifeFactorNumerator,
    rifeFactorDenominator: rifeFactorDenominator ?? this.rifeFactorDenominator,
    rifeSceneDetectThreshold:
        rifeSceneDetectThreshold ?? this.rifeSceneDetectThreshold,
    rifeSceneDetectEnhanced:
        rifeSceneDetectEnhanced ?? this.rifeSceneDetectEnhanced,
    rifeEnsemble: rifeEnsemble ?? this.rifeEnsemble,
    rifeBeforeUpscale: rifeBeforeUpscale ?? this.rifeBeforeUpscale,
  );
}

String _yesNo(bool value) => value ? 'yes' : 'no';

double? _readDouble(Object? value) => value is num ? value.toDouble() : null;

final _resolutionPattern = RegExp(r'^[0-9]+x[0-9]+$');

String _resolution(String value, String fallback) =>
    _resolutionPattern.hasMatch(value) ? value : fallback;

@immutable
final class CustomSlotRawIniValidationResult {
  const CustomSlotRawIniValidationResult({
    required this.isValid,
    required this.sanitizedKeys,
    required this.errors,
  });

  final bool isValid;
  final Map<String, String> sanitizedKeys;
  final List<String> errors;
}

const _maxRawKeys = 32;
const _reservedRawKeys = <String>{
  'backend',
  'native',
  'backend_auto_fallback',
  'config_version',
  'default_slot',
  'vf',
  'profile_name',
};
final _rawKeyPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final _iniControl = RegExp(
  r'[\x00-\x08\x0a-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]',
);
final _rawIniSyntax = RegExp(r'[\[\]#;]');
final _drivePath = RegExp(r'[a-zA-Z]:[/\\]');
final _structuredChainKey = RegExp(
  r'^chain_[0-9]+_(?:min_resolution|max_resolution|min_fps|max_fps|upscale|'
  r'model_[0-9]+_(?:name|resize_(?:factor|height)_before_upscale)|'
  r'rife(?:_model|_factor_(?:numerator|denominator)|'
  r'_scene_detect_(?:threshold|enhanced)|_ensemble|_before_upscale)?)$',
);

/// Validates only the contents of one slot, with no section headers.
CustomSlotRawIniValidationResult validateCustomSlotRawIni(
  Map<String, String> rawKeys,
) {
  final errors = <String>[];
  final sanitized = <String, String>{};
  if (rawKeys.length > _maxRawKeys) {
    errors.add('At most $_maxRawKeys Raw INI entries are allowed.');
  }
  for (final MapEntry(:key, :value) in rawKeys.entries.take(_maxRawKeys)) {
    if (!_rawKeyPattern.hasMatch(key) ||
        _reservedRawKeys.contains(key) ||
        _structuredChainKey.hasMatch(key)) {
      errors.add('Invalid or reserved Raw INI key.');
    } else if (_iniControl.hasMatch(value) ||
        _rawIniSyntax.hasMatch(value) ||
        _drivePath.hasMatch(value) ||
        value.contains('..')) {
      errors.add('Unsafe Raw INI value for $key.');
    } else {
      sanitized[key] = value.trim();
    }
  }
  return _rawResult(sanitized, errors);
}

CustomSlotRawIniValidationResult parseAndValidateCustomSlotRawIni(String text) {
  final raw = <String, String>{};
  final errors = <String>[];
  final lines = text.replaceAll('\r\n', '\n').split('\n');
  for (var i = 0; i < lines.length; i++) {
    final untrimmed = lines[i];
    if (_iniControl.hasMatch(untrimmed)) {
      errors.add('Unsafe Raw INI text on line ${i + 1}.');
      continue;
    }
    final line = untrimmed.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) continue;
    final separator = line.indexOf('=');
    if (separator < 0) {
      errors.add('Expected key=value on line ${i + 1}.');
      continue;
    }
    final key = line.substring(0, separator).trim();
    if (raw.containsKey(key)) {
      errors.add('Duplicate Raw INI key on line ${i + 1}.');
      continue;
    }
    raw[key] = line.substring(separator + 1);
  }
  final validated = validateCustomSlotRawIni(raw);
  return _rawResult(validated.sanitizedKeys, [...errors, ...validated.errors]);
}

CustomSlotRawIniValidationResult _rawResult(
  Map<String, String> sanitized,
  List<String> errors,
) => CustomSlotRawIniValidationResult(
  isValid: errors.isEmpty,
  sanitizedKeys: Map<String, String>.unmodifiable(sanitized),
  errors: List<String>.unmodifiable(errors),
);

@immutable
final class GlobalEngineOverrides {
  const GlobalEngineOverrides({this.reuseHeldFrames, this.logging});

  static const GlobalEngineOverrides defaults = GlobalEngineOverrides();

  final bool? reuseHeldFrames;
  final bool? logging;

  bool get hasOverrides => reuseHeldFrames != null || logging != null;

  Map<String, String> toGlobalIniEntries() => <String, String>{
    if (reuseHeldFrames case final enabled?) 'reuse_held_frames': _yesNo(enabled),
    if (logging case final enabled?) 'logging': _yesNo(enabled),
  };

  Map<String, Object?> toJson() => <String, Object?>{
    'reuseHeldFrames': reuseHeldFrames,
    'logging': logging,
  };

  factory GlobalEngineOverrides.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return GlobalEngineOverrides(
      reuseHeldFrames: jsonBool(raw['reuseHeldFrames']),
      logging: jsonBool(raw['logging']),
    );
  }

  GlobalEngineOverrides copyWith({
    bool? reuseHeldFrames,
    bool clearReuseHeldFrames = false,
    bool? logging,
    bool clearLogging = false,
  }) => GlobalEngineOverrides(
    reuseHeldFrames: clearReuseHeldFrames
        ? null
        : reuseHeldFrames ?? this.reuseHeldFrames,
    logging: clearLogging ? null : logging ?? this.logging,
  );
}

@immutable
final class CustomEnhancementSlot {
  const CustomEnhancementSlot({
    required this.id,
    required this.name,
    this.note = '',
    this.chains = const <CustomEnhancementChain>[
      CustomEnhancementChain.purePostProcess,
    ],
    this.postProcess = MpvPostProcessConfig.identity,
    this.unlockRangeEnvelope = false,
    this.isExperimental = false,
    this.speedPolicy = CustomSlotSpeedPolicy.followGlobalLock,
    this.extraRawKeys = const <String, String>{},
  });

  static const int maxChains = 3;
  static const int maxNameLength = 32;
  static const int maxNoteLength = 120;
  static const String _fallbackId = 'custom-slot';
  static const String _fallbackName = 'Custom slot';

  final String id;
  final String name;
  final String note;
  final List<CustomEnhancementChain> chains;
  final MpvPostProcessConfig postProcess;
  final bool unlockRangeEnvelope;
  final bool isExperimental;
  final CustomSlotSpeedPolicy speedPolicy;
  final Map<String, String> extraRawKeys;

  Iterable<CustomEnhancementChain> get _effectiveChains =>
      chains.take(maxChains);

  bool get usesUpscale => _effectiveChains.any((chain) => chain.usesUpscale);
  bool get usesRife => _effectiveChains.any((chain) => chain.usesRife);
  bool get requiresAiRuntime => _effectiveChains.any((chain) => chain.usesAi);
  bool get isPurePostProcess => !requiresAiRuntime;

  double get maxRifeFactor {
    double? maxFactor;
    for (final chain in _effectiveChains.where((chain) => chain.usesRife)) {
      final factor = chain.effectiveRifeFactor;
      if (maxFactor == null || factor > maxFactor) maxFactor = factor;
    }
    return maxFactor ?? 1.0;
  }

  Set<EnhancementHighRiskFeature> get activeHighRiskFeatures => {
    if (unlockRangeEnvelope) EnhancementHighRiskFeature.unlockRangeEnvelope,
    if (_effectiveChains.any((chain) => chain.usesPreUpscaleResize))
      EnhancementHighRiskFeature.preUpscaleResize,
    if (_effectiveChains.any((chain) => chain.usesTripleCascade))
      EnhancementHighRiskFeature.tripleModelCascade,
    if (extraRawKeys.isNotEmpty) EnhancementHighRiskFeature.rawSlotIni,
  };

  List<String> toSlotIniLines() {
    final keys = <String, String>{
      'profile_name': _truncate(_safeIniText(name, _fallbackName), maxNameLength),
    };
    var chainIndex = 0;
    for (final chain in _effectiveChains) {
      keys.addAll(chain.toIniEntries(++chainIndex));
    }
    final raw = validateCustomSlotRawIni(extraRawKeys);
    return <String>[
      '$kCustomSlotMarkerPrefix${_safeIniText(id, _fallbackId)}',
      for (final entry in keys.entries) '${entry.key}=${entry.value}',
      if (raw.isValid)
        for (final entry in raw.sanitizedKeys.entries)
          '${entry.key}=${entry.value}',
    ];
  }

  Map<String, Object?> toSanitizedExportJson() => _toJson(portable: true);

  static CustomEnhancementSlot? fromImportJson(
    Object? raw, {
    String? overrideId,
  }) => _fromJson(raw, portable: true, overrideId: overrideId);

  Map<String, Object?> toJson() => _toJson(portable: false);

  Map<String, Object?> _toJson({required bool portable}) => <String, Object?>{
    'id': portable ? _portableText(id, fallback: _fallbackId) : id,
    'name': _truncate(
      portable ? _portableText(name, fallback: _fallbackName) : name,
      maxNameLength,
    ),
    'note': _truncate(portable ? _portableText(note) : note, maxNoteLength),
    'chains': <Object?>[
      for (final chain in _effectiveChains)
        (portable ? chain._withoutLocalPaths() : chain).toJson(),
    ],
    'postProcess': portable
        ? postProcess.toSanitizedExportJson()
        : postProcess.toJson(),
    'unlockRangeEnvelope': unlockRangeEnvelope,
    'isExperimental': isExperimental,
    'speedPolicy': speedPolicy.name,
    'extraRawKeys': portable
        ? _portableRawKeys(extraRawKeys)
        : <String, String>{...extraRawKeys},
  };

  static CustomEnhancementSlot? fromJson(Object? raw) =>
      _fromJson(raw, portable: false);

  static CustomEnhancementSlot? _fromJson(
    Object? raw, {
    required bool portable,
    String? overrideId,
  }) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = overrideId ?? jsonString(raw['id']) ?? '';
    final name = jsonString(raw['name']) ?? '';
    if (!_isIniText(id) || !_isIniText(name)) return null;

    final chainValues = raw['chains'];
    final chains = chainValues is List<Object?>
        ? chainValues
            .whereType<Map<Object?, Object?>>()
            .take(maxChains)
            .map(CustomEnhancementChain.fromJson)
        : const [CustomEnhancementChain.purePostProcess];
    final postProcess = MpvPostProcessConfig.fromJson(raw['postProcess']);
    final note = jsonString(raw['note']) ?? '';
    final rawKeys = raw['extraRawKeys'];
    final stringKeys = <String, String>{
      if (rawKeys is Map<Object?, Object?>)
        for (final entry in rawKeys.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
    };
    final validated = validateCustomSlotRawIni(
      portable ? _portableRawKeys(stringKeys) : stringKeys,
    );
    return CustomEnhancementSlot(
      id: portable ? _portableText(id.trim(), fallback: _fallbackId) : id.trim(),
      name: _truncate(
        portable ? _portableText(name.trim(), fallback: _fallbackName) : name.trim(),
        maxNameLength,
      ),
      note: _truncate(portable ? _portableText(note) : note, maxNoteLength),
      chains: List<CustomEnhancementChain>.unmodifiable(
        portable ? chains.map((chain) => chain._withoutLocalPaths()) : chains,
      ),
      postProcess: portable
          ? postProcess.copyWith(glslShaderPaths: const <String>[])
          : postProcess,
      unlockRangeEnvelope: jsonBool(raw['unlockRangeEnvelope']) ?? false,
      isExperimental: jsonBool(raw['isExperimental']) ?? false,
      speedPolicy: jsonEnum(raw['speedPolicy'], CustomSlotSpeedPolicy.values) ??
          CustomSlotSpeedPolicy.followGlobalLock,
      extraRawKeys: validated.isValid ? validated.sanitizedKeys : const {},
    );
  }

  CustomEnhancementSlot copyWith({
    String? id,
    String? name,
    String? note,
    List<CustomEnhancementChain>? chains,
    MpvPostProcessConfig? postProcess,
    bool? unlockRangeEnvelope,
    bool? isExperimental,
    CustomSlotSpeedPolicy? speedPolicy,
    Map<String, String>? extraRawKeys,
  }) => CustomEnhancementSlot(
    id: id ?? this.id,
    name: _truncate(name ?? this.name, maxNameLength),
    note: _truncate(note ?? this.note, maxNoteLength),
    chains: List<CustomEnhancementChain>.unmodifiable(
      (chains ?? this.chains).take(maxChains),
    ),
    postProcess: postProcess ?? this.postProcess,
    unlockRangeEnvelope: unlockRangeEnvelope ?? this.unlockRangeEnvelope,
    isExperimental: isExperimental ?? this.isExperimental,
    speedPolicy: speedPolicy ?? this.speedPolicy,
    extraRawKeys: Map<String, String>.unmodifiable(
      extraRawKeys ?? this.extraRawKeys,
    ),
  );
}

bool _isIniText(String value) =>
    value.trim().isNotEmpty && !_iniControl.hasMatch(value);

String _safeIniText(String value, String fallback) =>
    _isIniText(value) ? value.trim() : fallback;

// Strip the whole field so a path's enclosing directories and account names
// cannot survive in the portable preset.
final _localPath = RegExp(
  r'[/\\\u2044\u2215\u29f5\uff0f\uff3c]|%(?:2f|5c)|'
  r'(?:^|[^a-z0-9_])[a-z]:\S|%user(?:profile|name)%|\$(?:\{home\}|home\b)',
  caseSensitive: false,
);

String _portableText(String value, {String fallback = ''}) =>
    _localPath.hasMatch(value) ? fallback : value;

Map<String, String> _portableRawKeys(Map<String, String> keys) =>
    <String, String>{
      for (final entry in keys.entries)
        if (_rawKeyPattern.hasMatch(entry.key) &&
            !_localPath.hasMatch(entry.value))
          entry.key: entry.value,
    };

String _truncate(String value, int limit) => value.length <= limit
    ? value
    : String.fromCharCodes(value.runes.take(limit));
