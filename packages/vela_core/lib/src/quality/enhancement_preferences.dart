import 'package:meta/meta.dart';

import 'custom_enhancement_slot.dart';
import 'enhancement_preset.dart';

/// Active source of the AnimeJaNai enhancement runtime.
enum EnhancementRuntimeSource { none, byor, managed }

/// Shared display labels for the four enhancement tiers.
abstract final class QualityTierLabels {
  static const String passthrough = '原画';
  static const String dualEngine = '双擎';
  static const String upscale = '超分';
  static const String interpolate = '补帧';
}

/// Semantic slots that can be bound to an enhancement chain.
enum EnhancementConfigurableSlot { upscale, interpolate, dualEngine }

enum EnhancementChainOrigin { managed, byor }

/// A chain discovered in a managed or BYOR runtime.
@immutable
final class EnhancementChainOption {
  const EnhancementChainOption({
    required this.id,
    required this.sourceSlot,
    required this.chainKey,
    required this.label,
    required this.slotCategory,
    required this.origin,
    required this.usesRife,
    this.modelSummary = '',
  });

  /// Composite `origin:s<sourceSlot>:chainKey`, e.g. `managed:s2:chain_1`.
  final String id;
  final int sourceSlot;
  final String chainKey;
  final String label;
  final EnhancementConfigurableSlot slotCategory;
  final EnhancementChainOrigin origin;
  final bool usesRife;
  final String modelSummary;
}

/// Optional chain overrides. A null binding uses the slot's default chain.
@immutable
final class EnhancementSlotBindings {
  const EnhancementSlotBindings({
    this.upscaleOptionId,
    this.interpolateOptionId,
    this.dualEngineOptionId,
  });

  static const EnhancementSlotBindings defaults = EnhancementSlotBindings();

  static final _optionIdPattern = RegExp(r'^(managed|byor):s[0-9]+:[^\s:]+$');

  final String? upscaleOptionId;
  final String? interpolateOptionId;
  final String? dualEngineOptionId;

  String? optionIdFor(EnhancementConfigurableSlot slot) => switch (slot) {
    EnhancementConfigurableSlot.upscale => upscaleOptionId,
    EnhancementConfigurableSlot.interpolate => interpolateOptionId,
    EnhancementConfigurableSlot.dualEngine => dualEngineOptionId,
  };

  EnhancementSlotBindings withBinding(
    EnhancementConfigurableSlot slot,
    String? optionId,
  ) {
    final id = _readOptionId(optionId);
    return EnhancementSlotBindings(
      upscaleOptionId: slot == EnhancementConfigurableSlot.upscale
          ? id
          : upscaleOptionId,
      interpolateOptionId: slot == EnhancementConfigurableSlot.interpolate
          ? id
          : interpolateOptionId,
      dualEngineOptionId: slot == EnhancementConfigurableSlot.dualEngine
          ? id
          : dualEngineOptionId,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'upscaleOptionId': upscaleOptionId,
    'interpolateOptionId': interpolateOptionId,
    'dualEngineOptionId': dualEngineOptionId,
  };

  factory EnhancementSlotBindings.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return EnhancementSlotBindings(
      upscaleOptionId: _readOptionId(raw['upscaleOptionId']),
      interpolateOptionId: _readOptionId(raw['interpolateOptionId']),
      dualEngineOptionId: _readOptionId(raw['dualEngineOptionId']),
    );
  }

  static String? _readOptionId(Object? raw) {
    if (raw is! String) return null;
    final id = raw.trim();
    return _optionIdPattern.hasMatch(id) ? id : null;
  }
}

/// Persisted enhancement preferences (`vela_enhancement.json`).
///
/// This is a pure data contract: the app layer owns atomic writes, serial
/// queueing and corruption recovery. [fromJson] is deliberately tolerant so a
/// partially corrupted file never blocks startup.
/// Pass an immutable slot list to the const constructor. [copyWith] snapshots
/// caller-supplied lists.
@immutable
class EnhancementPreferences {
  const EnhancementPreferences({
    required this.enabled,
    required this.preset,
    required this.byorRoot,
    this.managedRuntimeRoot = '',
    this._runtimeSource,
    this.proxyOverride = '',
    this.slotBindings = EnhancementSlotBindings.defaults,
    this._customSlots = const <CustomEnhancementSlot>[],
    this._activeCustomSlotId,
    this.globalEngineOverrides = GlobalEngineOverrides.defaults,
  });

  static const int schemaVersion = 3;

  static const EnhancementPreferences defaults = EnhancementPreferences(
    enabled: false,
    preset: EnhancementPreset.s0Passthrough,
    byorRoot: '',
  );

  final bool enabled;
  final EnhancementPreset preset;

  /// BYOR runtime root; empty string means "not bound".
  final String byorRoot;

  /// Custom managed runtime root directory; empty uses default VelaDataDir.
  final String managedRuntimeRoot;

  final EnhancementRuntimeSource? _runtimeSource;

  /// Optional user-specified proxy URL override; empty uses system proxy.
  final String proxyOverride;

  final EnhancementSlotBindings slotBindings;

  final List<CustomEnhancementSlot> _customSlots;
  final String? _activeCustomSlotId;
  final GlobalEngineOverrides globalEngineOverrides;

  /// A normalized view of the immutable input to the const constructor.
  List<CustomEnhancementSlot> get customSlots {
    if (_customSlots.isEmpty) return const <CustomEnhancementSlot>[];
    final slots = <CustomEnhancementSlot>[];
    final seen = <String>{};
    for (final slot in _customSlots) {
      final id = slot.id.trim();
      if (id.isEmpty || !seen.add(id)) continue;
      slots.add(id == slot.id ? slot : slot.copyWith(id: id));
      if (slots.length == kMaxCustomEnhancementSlots) break;
    }
    return List<CustomEnhancementSlot>.unmodifiable(slots);
  }

  String? get activeCustomSlotId => activeCustomSlot?.id;

  CustomEnhancementSlot? get activeCustomSlot {
    final id = _activeCustomSlotId?.trim();
    if (id == null) return null;
    for (final slot in customSlots) {
      if (slot.id == id) return slot;
    }
    return null;
  }

  bool get hasByorRoot => byorRoot.trim().isNotEmpty;

  bool get hasCustomManagedRuntimeRoot => managedRuntimeRoot.trim().isNotEmpty;

  /// Effective runtime source, inferring `byor` vs `none` for M5a/v1 payloads
  /// or call sites that omit [runtimeSource].
  EnhancementRuntimeSource get runtimeSource =>
      _runtimeSource ??
      (hasByorRoot
          ? EnhancementRuntimeSource.byor
          : EnhancementRuntimeSource.none);

  EnhancementPreferences copyWith({
    bool? enabled,
    EnhancementPreset? preset,
    String? byorRoot,
    String? managedRuntimeRoot,
    EnhancementRuntimeSource? runtimeSource,
    String? proxyOverride,
    EnhancementSlotBindings? slotBindings,
    List<CustomEnhancementSlot>? customSlots,
    String? activeCustomSlotId,
    bool clearActiveCustomSlot = false,
    GlobalEngineOverrides? globalEngineOverrides,
  }) {
    return EnhancementPreferences(
      enabled: enabled ?? this.enabled,
      preset: preset ?? this.preset,
      byorRoot: byorRoot ?? this.byorRoot,
      managedRuntimeRoot: managedRuntimeRoot ?? this.managedRuntimeRoot,
      runtimeSource: runtimeSource ?? _runtimeSource,
      proxyOverride: proxyOverride ?? this.proxyOverride,
      slotBindings: slotBindings ?? this.slotBindings,
      customSlots: customSlots == null
          ? this.customSlots
          : List<CustomEnhancementSlot>.unmodifiable(customSlots),
      activeCustomSlotId: clearActiveCustomSlot
          ? null
          : activeCustomSlotId ?? this.activeCustomSlotId,
      globalEngineOverrides: globalEngineOverrides ?? this.globalEngineOverrides,
    );
  }

  EnhancementPreferences withoutCustomSlot(String id) {
    final normalizedId = id.trim();
    final deletingActive = normalizedId == activeCustomSlotId;
    return copyWith(
      customSlots: customSlots.where((slot) => slot.id != normalizedId).toList(),
      clearActiveCustomSlot: deletingActive,
      preset: deletingActive ? EnhancementPreset.s0Passthrough : preset,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'enabled': enabled,
    'preset': preset.name,
    'byorRoot': byorRoot,
    if (hasCustomManagedRuntimeRoot) 'managedRuntimeRoot': managedRuntimeRoot,
    'runtimeSource': runtimeSource.name,
    'proxyOverride': proxyOverride,
    'slotBindings': slotBindings.toJson(),
    'customSlots': <Object?>[for (final slot in customSlots) slot.toJson()],
    'activeCustomSlotId': activeCustomSlotId,
    'globalEngineOverrides': globalEngineOverrides.toJson(),
  };

  /// Returns `null` when [raw] is absent (`null`), otherwise a tolerant
  /// best-effort value: unknown presets fall back to S0, invalid field types
  /// fall back to [defaults], and non-map payloads yield [defaults].
  static EnhancementPreferences? fromJson(Object? raw) {
    if (raw == null) {
      return null;
    }
    if (raw is! Map) {
      return defaults;
    }

    final Object? enabledValue = raw['enabled'];
    final Object? presetValue = raw['preset'];
    final Object? rootValue = raw['byorRoot'];
    final Object? managedRootValue = raw['managedRuntimeRoot'];
    final Object? sourceValue = raw['runtimeSource'];
    final Object? proxyValue = raw['proxyOverride'];
    final Object? customSlotValues = raw['customSlots'];
    final Object? activeSlotValue = raw['activeCustomSlotId'];

    var preset = defaults.preset;
    if (presetValue is String) {
      for (final candidate in EnhancementPreset.values) {
        if (candidate.name == presetValue) {
          preset = candidate;
          break;
        }
      }
    }

    EnhancementRuntimeSource? runtimeSource;
    if (sourceValue is String) {
      for (final candidate in EnhancementRuntimeSource.values) {
        if (candidate.name == sourceValue) {
          runtimeSource = candidate;
          break;
        }
      }
    }

    final byorRoot = rootValue is String ? rootValue.trim() : defaults.byorRoot;
    final managedRuntimeRoot = managedRootValue is String
        ? managedRootValue.trim()
        : defaults.managedRuntimeRoot;
    final proxyOverride =
        proxyValue is String ? proxyValue.trim() : defaults.proxyOverride;

    return EnhancementPreferences(
      enabled: enabledValue is bool ? enabledValue : defaults.enabled,
      preset: preset,
      byorRoot: byorRoot,
      managedRuntimeRoot: managedRuntimeRoot,
      runtimeSource: runtimeSource,
      proxyOverride: proxyOverride,
      slotBindings: EnhancementSlotBindings.fromJson(raw['slotBindings']),
      customSlots: customSlotValues is List<Object?>
          ? <CustomEnhancementSlot>[
              for (final value in customSlotValues)
                ?CustomEnhancementSlot.fromJson(value),
            ]
          : const <CustomEnhancementSlot>[],
      activeCustomSlotId: activeSlotValue is String ? activeSlotValue.trim() : null,
      globalEngineOverrides: GlobalEngineOverrides.fromJson(
        raw['globalEngineOverrides'],
      ),
    );
  }
}

/// Native-first TensorRT properties injected through the VelaDataDir overlay.
///
/// Values mirror AGENTS.md / ADR-001: native CUDA inference is mandatory and
/// silent fallback to another backend is forbidden.
abstract final class EnhancementNativeFirst {
  static const String backend = 'TensorRT';
  static const String native = 'on';
  static const String backendAutoFallback = 'no';
}
