import 'package:meta/meta.dart';

/// Machine-local preferences shared by startup and sidecar orchestration.
@immutable
class AppRuntimePreferences {
  const AppRuntimePreferences({
    this.allowMultiInstance = false,
    this.lowMemoryMode = false,
    this.lowMemoryReduceMotion = true,
    this.skipStartupSplash = false,
  });

  static const defaults = AppRuntimePreferences();

  final bool allowMultiInstance;
  final bool lowMemoryMode;
  final bool lowMemoryReduceMotion;
  final bool skipStartupSplash;

  /// Effective reduce-motion switch: motion is only reduced when both low
  /// memory mode and its reduce-motion toggle are enabled.
  bool get effectiveReduceMotion => lowMemoryMode && lowMemoryReduceMotion;

  /// Effective splash-skip flag: skips startup splash either when explicitly
  /// opted in or whenever reduce-motion is active.
  bool get effectiveSkipStartupSplash =>
      skipStartupSplash || effectiveReduceMotion;

  /// Toggles low-memory mode: enabling it defaults [lowMemoryReduceMotion] to
  /// `true`; disabling it preserves the user's sub-toggle preference while
  /// [effectiveReduceMotion] becomes `false`.
  AppRuntimePreferences withLowMemoryMode(bool enabled) => copyWith(
    lowMemoryMode: enabled,
    lowMemoryReduceMotion: enabled ? true : lowMemoryReduceMotion,
  );

  factory AppRuntimePreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    final rawReduceMotion = raw['lowMemoryReduceMotion'];
    return AppRuntimePreferences(
      allowMultiInstance: raw['allowMultiInstance'] == true,
      lowMemoryMode: raw['lowMemoryMode'] == true,
      lowMemoryReduceMotion: rawReduceMotion is bool ? rawReduceMotion : true,
      skipStartupSplash: raw['skipStartupSplash'] == true,
    );
  }

  AppRuntimePreferences copyWith({
    bool? allowMultiInstance,
    bool? lowMemoryMode,
    bool? lowMemoryReduceMotion,
    bool? skipStartupSplash,
  }) {
    return AppRuntimePreferences(
      allowMultiInstance: allowMultiInstance ?? this.allowMultiInstance,
      lowMemoryMode: lowMemoryMode ?? this.lowMemoryMode,
      lowMemoryReduceMotion:
          lowMemoryReduceMotion ?? this.lowMemoryReduceMotion,
      skipStartupSplash: skipStartupSplash ?? this.skipStartupSplash,
    );
  }

  Map<String, Object?> toJson() => {
    'allowMultiInstance': allowMultiInstance,
    'lowMemoryMode': lowMemoryMode,
    'lowMemoryReduceMotion': lowMemoryReduceMotion,
    'skipStartupSplash': skipStartupSplash,
  };

  @override
  bool operator ==(Object other) =>
      other is AppRuntimePreferences &&
      allowMultiInstance == other.allowMultiInstance &&
      lowMemoryMode == other.lowMemoryMode &&
      lowMemoryReduceMotion == other.lowMemoryReduceMotion &&
      skipStartupSplash == other.skipStartupSplash;

  @override
  int get hashCode => Object.hash(
    allowMultiInstance,
    lowMemoryMode,
    lowMemoryReduceMotion,
    skipStartupSplash,
  );
}
