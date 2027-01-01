import 'package:meta/meta.dart';

import 'download_source_config.dart';

/// Machine-local preferences shared by startup and sidecar orchestration.
@immutable
class AppRuntimePreferences {
  const AppRuntimePreferences({
    this.allowMultiInstance = false,
    this.lowMemoryMode = false,
    this.lowMemoryReduceMotion = true,
    this.skipStartupSplash = false,
    this.alternatePosters = true,
    this.downloadSource = DownloadSourcePreferences.defaults,
  });

  static const defaults = AppRuntimePreferences();

  final bool allowMultiInstance;
  final bool lowMemoryMode;
  final bool lowMemoryReduceMotion;
  final bool skipStartupSplash;
  final bool alternatePosters;
  final DownloadSourcePreferences downloadSource;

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
      downloadSource: DownloadSourcePreferences.fromJson(raw['downloadSource']),
      skipStartupSplash: raw['skipStartupSplash'] == true,
      alternatePosters: raw['alternatePosters'] != false,
    );
  }

  AppRuntimePreferences copyWith({
    bool? allowMultiInstance,
    bool? lowMemoryMode,
    bool? lowMemoryReduceMotion,
    bool? skipStartupSplash,
    bool? alternatePosters,
    DownloadSourcePreferences? downloadSource,
  }) {
    return AppRuntimePreferences(
      allowMultiInstance: allowMultiInstance ?? this.allowMultiInstance,
      lowMemoryMode: lowMemoryMode ?? this.lowMemoryMode,
      lowMemoryReduceMotion:
          lowMemoryReduceMotion ?? this.lowMemoryReduceMotion,
      downloadSource: downloadSource ?? this.downloadSource,
      skipStartupSplash: skipStartupSplash ?? this.skipStartupSplash,
      alternatePosters: alternatePosters ?? this.alternatePosters,
    );
  }

  Map<String, Object?> toJson() => {
    'allowMultiInstance': allowMultiInstance,
    'lowMemoryMode': lowMemoryMode,
    'lowMemoryReduceMotion': lowMemoryReduceMotion,
    'skipStartupSplash': skipStartupSplash,
    if (!alternatePosters) 'alternatePosters': false,
    if (downloadSource != DownloadSourcePreferences.defaults) 'downloadSource': downloadSource.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is AppRuntimePreferences &&
      allowMultiInstance == other.allowMultiInstance &&
      lowMemoryMode == other.lowMemoryMode &&
      lowMemoryReduceMotion == other.lowMemoryReduceMotion &&
      downloadSource == other.downloadSource &&
      alternatePosters == other.alternatePosters &&
      skipStartupSplash == other.skipStartupSplash;

  @override
  int get hashCode => Object.hash(
    allowMultiInstance,
    lowMemoryMode,
    lowMemoryReduceMotion,
    skipStartupSplash,
    alternatePosters,
    downloadSource,
  );
}
