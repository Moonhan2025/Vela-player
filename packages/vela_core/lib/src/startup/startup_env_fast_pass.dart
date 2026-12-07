import 'package:meta/meta.dart';

/// Lightweight, local-only startup environment fingerprint used to decide
/// whether a previously verified machine can optimistically bypass the
/// blocking Vulkan probe while still running full verification asynchronously.
@immutable
final class StartupEnvSignature {
  const StartupEnvSignature({
    required this.osBuild,
    required this.osUbr,
    required this.gpuDriverFingerprint,
    required this.vulkanLoaderBytes,
    required this.vulkanLoaderMtimeMs,
    required this.libmpvBytes,
    required this.libmpvMtimeMs,
    required this.appVersion,
  });

  final int osBuild;
  final int osUbr;

  /// Stable hash or normalized string of GPU hardware IDs + driver versions
  /// (never contains local user names or drive paths).
  final String gpuDriverFingerprint;
  final int vulkanLoaderBytes;
  final int vulkanLoaderMtimeMs;
  final int libmpvBytes;
  final int libmpvMtimeMs;
  final String appVersion;

  bool get hasRequiredBinaries =>
      vulkanLoaderBytes > 0 &&
      libmpvBytes > 0 &&
      gpuDriverFingerprint.trim().isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
        'osBuild': osBuild,
        'osUbr': osUbr,
        'gpuDriverFingerprint': gpuDriverFingerprint,
        'vulkanLoaderBytes': vulkanLoaderBytes,
        'vulkanLoaderMtimeMs': vulkanLoaderMtimeMs,
        'libmpvBytes': libmpvBytes,
        'libmpvMtimeMs': libmpvMtimeMs,
        'appVersion': appVersion,
      };

  static StartupEnvSignature? fromJson(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final osBuild = _readNonNegativeInt(raw['osBuild']);
    final osUbr = _readNonNegativeInt(raw['osUbr']);
    final gpuDriverFingerprint = _readString(raw['gpuDriverFingerprint']);
    final vulkanLoaderBytes = _readNonNegativeInt(raw['vulkanLoaderBytes']);
    final vulkanLoaderMtimeMs = _readInt(raw['vulkanLoaderMtimeMs']);
    final libmpvBytes = _readNonNegativeInt(raw['libmpvBytes']);
    final libmpvMtimeMs = _readInt(raw['libmpvMtimeMs']);
    final appVersion = _readString(raw['appVersion']);
    if (osBuild == null ||
        osUbr == null ||
        gpuDriverFingerprint == null ||
        vulkanLoaderBytes == null ||
        vulkanLoaderMtimeMs == null ||
        libmpvBytes == null ||
        libmpvMtimeMs == null ||
        appVersion == null) {
      return null;
    }
    return StartupEnvSignature(
      osBuild: osBuild,
      osUbr: osUbr,
      gpuDriverFingerprint: gpuDriverFingerprint,
      vulkanLoaderBytes: vulkanLoaderBytes,
      vulkanLoaderMtimeMs: vulkanLoaderMtimeMs,
      libmpvBytes: libmpvBytes,
      libmpvMtimeMs: libmpvMtimeMs,
      appVersion: appVersion,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is StartupEnvSignature &&
        other.osBuild == osBuild &&
        other.osUbr == osUbr &&
        other.gpuDriverFingerprint == gpuDriverFingerprint &&
        other.vulkanLoaderBytes == vulkanLoaderBytes &&
        other.vulkanLoaderMtimeMs == vulkanLoaderMtimeMs &&
        other.libmpvBytes == libmpvBytes &&
        other.libmpvMtimeMs == libmpvMtimeMs &&
        other.appVersion == appVersion;
  }

  @override
  int get hashCode => Object.hash(
        osBuild,
        osUbr,
        gpuDriverFingerprint,
        vulkanLoaderBytes,
        vulkanLoaderMtimeMs,
        libmpvBytes,
        libmpvMtimeMs,
        appVersion,
      );

  static int? _readInt(Object? raw) {
    if (raw is int) {
      return raw;
    }
    return null;
  }

  static int? _readNonNegativeInt(Object? raw) {
    if (raw is int && raw >= 0) {
      return raw;
    }
    return null;
  }

  static String? _readString(Object? raw) {
    if (raw is String) {
      return raw;
    }
    return null;
  }
}

@immutable
final class StartupEnvCacheRecord {
  const StartupEnvCacheRecord({
    this.schemaVersion = currentSchemaVersion,
    required this.signature,
    required this.verifiedAtUtcIso,
    required this.lastStatusName,
  });

  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final StartupEnvSignature signature;
  final String verifiedAtUtcIso;
  final String lastStatusName;

  DateTime? get verifiedAtUtc => DateTime.tryParse(verifiedAtUtcIso)?.toUtc();

  Map<String, Object?> toJson() => <String, Object?>{
        'schemaVersion': schemaVersion,
        'signature': signature.toJson(),
        'verifiedAtUtcIso': verifiedAtUtcIso,
        'lastStatusName': lastStatusName,
      };

  static StartupEnvCacheRecord? fromJson(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final schemaVersion = raw['schemaVersion'];
    final signature = StartupEnvSignature.fromJson(raw['signature']);
    final verifiedAtUtcIso = raw['verifiedAtUtcIso'];
    final lastStatusName = raw['lastStatusName'];
    if (schemaVersion is! int ||
        signature == null ||
        verifiedAtUtcIso is! String ||
        lastStatusName is! String) {
      return null;
    }
    return StartupEnvCacheRecord(
      schemaVersion: schemaVersion,
      signature: signature,
      verifiedAtUtcIso: verifiedAtUtcIso,
      lastStatusName: lastStatusName,
    );
  }
}

enum StartupFastPassDecision {
  allowOptimistic,
  requireBlockingProbe,
}

enum StartupFastPassReason {
  matchedVerifiedCache,
  missingCache,
  corruptedOrInvalidCache,
  binariesUnavailable,
  lastStatusNotReady,
  signatureMismatch,
  cacheExpired,
}

@immutable
final class StartupFastPassEvaluation {
  const StartupFastPassEvaluation({
    required this.decision,
    required this.reason,
  });

  final StartupFastPassDecision decision;
  final StartupFastPassReason reason;

  bool get allowOptimistic => decision == StartupFastPassDecision.allowOptimistic;
}

abstract final class StartupEnvFastPassPolicy {
  static const Duration defaultMaxCacheAge = Duration(days: 30);

  /// Pure decision:
  /// 1) If `!current.hasRequiredBinaries` -> `requireBlockingProbe (binariesUnavailable)`
  /// 2) If `cached == null` -> `requireBlockingProbe (missingCache)`
  /// 3) If `cached.schemaVersion != StartupEnvCacheRecord.currentSchemaVersion`
  ///    or `cached.verifiedAtUtc == null` -> `requireBlockingProbe (corruptedOrInvalidCache)`
  /// 4) If `cached.lastStatusName != 'ready'` -> `requireBlockingProbe (lastStatusNotReady)`
  /// 5) If `cached.signature != current` -> `requireBlockingProbe (signatureMismatch)`
  /// 6) If `nowUtc.difference(verifiedAt) > maxCacheAge` or `verifiedAt.isAfter(nowUtc.add(const Duration(days: 1)))`
  ///    -> `requireBlockingProbe (cacheExpired)`
  /// 7) Otherwise -> `allowOptimistic (matchedVerifiedCache)`
  static StartupFastPassEvaluation evaluate({
    required StartupEnvCacheRecord? cached,
    required StartupEnvSignature current,
    required DateTime nowUtc,
    Duration maxCacheAge = defaultMaxCacheAge,
  }) {
    if (!current.hasRequiredBinaries) {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.binariesUnavailable,
      );
    }
    if (cached == null) {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.missingCache,
      );
    }
    final verifiedAt = cached.verifiedAtUtc;
    if (cached.schemaVersion != StartupEnvCacheRecord.currentSchemaVersion ||
        verifiedAt == null) {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.corruptedOrInvalidCache,
      );
    }
    if (cached.lastStatusName != 'ready') {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.lastStatusNotReady,
      );
    }
    if (cached.signature != current) {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.signatureMismatch,
      );
    }
    final normalizedNow = nowUtc.toUtc();
    if (normalizedNow.difference(verifiedAt) > maxCacheAge ||
        verifiedAt.isAfter(normalizedNow.add(const Duration(days: 1)))) {
      return const StartupFastPassEvaluation(
        decision: StartupFastPassDecision.requireBlockingProbe,
        reason: StartupFastPassReason.cacheExpired,
      );
    }
    return const StartupFastPassEvaluation(
      decision: StartupFastPassDecision.allowOptimistic,
      reason: StartupFastPassReason.matchedVerifiedCache,
    );
  }
}
