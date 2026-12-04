import 'package:meta/meta.dart';

/// Machine-local preferences shared by startup and sidecar orchestration.
@immutable
class AppRuntimePreferences {
  const AppRuntimePreferences({
    this.allowMultiInstance = false,
    this.lowMemoryMode = false,
  });

  static const defaults = AppRuntimePreferences();

  final bool allowMultiInstance;
  final bool lowMemoryMode;

  factory AppRuntimePreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return AppRuntimePreferences(
      allowMultiInstance: raw['allowMultiInstance'] == true,
      lowMemoryMode: raw['lowMemoryMode'] == true,
    );
  }

  AppRuntimePreferences copyWith({
    bool? allowMultiInstance,
    bool? lowMemoryMode,
  }) {
    return AppRuntimePreferences(
      allowMultiInstance: allowMultiInstance ?? this.allowMultiInstance,
      lowMemoryMode: lowMemoryMode ?? this.lowMemoryMode,
    );
  }

  Map<String, Object?> toJson() => {
    'allowMultiInstance': allowMultiInstance,
    'lowMemoryMode': lowMemoryMode,
  };
}
