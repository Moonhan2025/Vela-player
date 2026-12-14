import 'package:meta/meta.dart';

import '../json_fields.dart';

/// Health and breaker status for an individual danmaku source.
enum DanmakuSourceHealthState {
  unqueried,
  querying,
  hit,
  notFound,
  timeout,
  cooldown,
  disabled,
  unavailable,
}

/// Live status snapshot of a single danmaku source (managed or external).
///
/// Only short structured [errorCode] values are permitted; raw exception
/// messages, URLs, or stack traces must never be stored here.
@immutable
final class DanmakuSourceStatusSnapshot {
  DanmakuSourceStatusSnapshot({
    required this.sourceKey,
    required this.displayName,
    required this.enabled,
    required this.state,
    this.hitCount = 0,
    this.consecutiveFailures = 0,
    this.cooldownRemainingMs = 0,
    this.errorCode,
    this.providerManaged = false,
    required this.updatedAt,
  }) {
    if (sourceKey.trim().isEmpty ||
        displayName.trim().isEmpty ||
        hitCount < 0 ||
        consecutiveFailures < 0 ||
        cooldownRemainingMs < 0) {
      throw ArgumentError('Invalid danmaku source status snapshot');
    }
    if (errorCode != null && !_safeErrorCodeRegex.hasMatch(errorCode!)) {
      throw ArgumentError(
        'errorCode must be a short alphanumeric code, never raw exception text',
      );
    }
  }

  static final RegExp _safeErrorCodeRegex = RegExp(r'^[a-zA-Z0-9_.:-]{1,64}$');

  final String sourceKey;
  final String displayName;
  final bool enabled;
  final DanmakuSourceHealthState state;
  final int hitCount;
  final int consecutiveFailures;
  final int cooldownRemainingMs;
  final String? errorCode;
  final bool providerManaged;
  final DateTime updatedAt;

  DanmakuSourceStatusSnapshot copyWith({
    String? sourceKey,
    String? displayName,
    bool? enabled,
    DanmakuSourceHealthState? state,
    int? hitCount,
    int? consecutiveFailures,
    int? cooldownRemainingMs,
    Object? errorCode = keepNullable,
    bool? providerManaged,
    DateTime? updatedAt,
  }) => DanmakuSourceStatusSnapshot(
    sourceKey: sourceKey ?? this.sourceKey,
    displayName: displayName ?? this.displayName,
    enabled: enabled ?? this.enabled,
    state: state ?? this.state,
    hitCount: hitCount ?? this.hitCount,
    consecutiveFailures: consecutiveFailures ?? this.consecutiveFailures,
    cooldownRemainingMs: cooldownRemainingMs ?? this.cooldownRemainingMs,
    errorCode: copyNullable(errorCode, this.errorCode),
    providerManaged: providerManaged ?? this.providerManaged,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuSourceStatusSnapshot &&
          sourceKey == other.sourceKey &&
          displayName == other.displayName &&
          enabled == other.enabled &&
          state == other.state &&
          hitCount == other.hitCount &&
          consecutiveFailures == other.consecutiveFailures &&
          cooldownRemainingMs == other.cooldownRemainingMs &&
          errorCode == other.errorCode &&
          providerManaged == other.providerManaged &&
          updatedAt == other.updatedAt;

  @override
  int get hashCode => Object.hash(
    sourceKey,
    displayName,
    enabled,
    state,
    hitCount,
    consecutiveFailures,
    cooldownRemainingMs,
    errorCode,
    providerManaged,
    updatedAt,
  );
}

/// Minimal portable toggle entry for a danmaku source, shared by the source
/// control center and `.vela-profile` schema v2.
@immutable
final class DanmakuSourceStateEntry {
  const DanmakuSourceStateEntry({
    required this.sourceKey,
    required this.enabled,
  });

  final String sourceKey;
  final bool enabled;

  Map<String, Object?> toJson() => <String, Object?>{
    'sourceKey': sourceKey,
    'enabled': enabled,
  };

  static DanmakuSourceStateEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    if (!raw.keys.every(
      (key) => key == 'sourceKey' || key == 'enabled',
    )) {
      return null;
    }
    final sourceKey = jsonString(raw['sourceKey'])?.trim();
    final enabled = jsonBool(raw['enabled']);
    if (sourceKey == null || sourceKey.isEmpty || enabled == null) {
      return null;
    }
    return DanmakuSourceStateEntry(sourceKey: sourceKey, enabled: enabled);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuSourceStateEntry &&
          sourceKey == other.sourceKey &&
          enabled == other.enabled;

  @override
  int get hashCode => Object.hash(sourceKey, enabled);
}
