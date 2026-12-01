import 'package:meta/meta.dart';

import 'enhancement_preset.dart';

/// Persisted enhancement preferences (`vela_enhancement.json`).
///
/// This is a pure data contract: the app layer owns atomic writes, serial
/// queueing and corruption recovery. [fromJson] is deliberately tolerant so a
/// partially corrupted file never blocks startup.
@immutable
class EnhancementPreferences {
  const EnhancementPreferences({
    required this.enabled,
    required this.preset,
    required this.byorRoot,
  });

  static const int schemaVersion = 1;

  static const EnhancementPreferences defaults = EnhancementPreferences(
    enabled: false,
    preset: EnhancementPreset.s0Passthrough,
    byorRoot: '',
  );

  final bool enabled;
  final EnhancementPreset preset;

  /// BYOR runtime root; empty string means "not bound".
  final String byorRoot;

  bool get hasByorRoot => byorRoot.trim().isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'enabled': enabled,
    'preset': preset.name,
    'byorRoot': byorRoot,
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

    var preset = defaults.preset;
    if (presetValue is String) {
      for (final candidate in EnhancementPreset.values) {
        if (candidate.name == presetValue) {
          preset = candidate;
          break;
        }
      }
    }

    return EnhancementPreferences(
      enabled: enabledValue is bool ? enabledValue : defaults.enabled,
      preset: preset,
      byorRoot: rootValue is String ? rootValue.trim() : defaults.byorRoot,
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