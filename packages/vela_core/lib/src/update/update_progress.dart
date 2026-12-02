import 'package:meta/meta.dart';

import '../json_fields.dart';

enum UpdateChannel { stable, prerelease }

enum UpdateInstallMode { installer, portable }

enum UpdatePackageOrigin { remoteRelease, localImport }

enum UpdatePhase {
  idle,
  checking,
  available,
  upToDate,
  downloading,
  verifying,
  staging,
  readyToApply,
  applying,
  failed,
}

@immutable
class UpdateProgressSnapshot {
  const UpdateProgressSnapshot({
    required this.phase,
    this.receivedBytes = 0,
    this.totalBytes,
    this.targetVersion,
    this.installMode,
    this.origin,
    this.expectedSha256,
    this.actualSha256,
    this.errorCode,
    this.errorMessage,
    this.canRetry = false,
  });

  final UpdatePhase phase;
  final int receivedBytes;
  final int? totalBytes;
  final String? targetVersion;
  final UpdateInstallMode? installMode;
  final UpdatePackageOrigin? origin;
  final String? expectedSha256;
  final String? actualSha256;
  final String? errorCode;
  final String? errorMessage;
  final bool canRetry;

  UpdateProgressSnapshot copyWith({
    UpdatePhase? phase,
    int? receivedBytes,
    Object? totalBytes = keepNullable,
    Object? targetVersion = keepNullable,
    Object? installMode = keepNullable,
    Object? origin = keepNullable,
    Object? expectedSha256 = keepNullable,
    Object? actualSha256 = keepNullable,
    Object? errorCode = keepNullable,
    Object? errorMessage = keepNullable,
    bool? canRetry,
  }) => UpdateProgressSnapshot(
    phase: phase ?? this.phase,
    receivedBytes: receivedBytes ?? this.receivedBytes,
    totalBytes: copyNullable(totalBytes, this.totalBytes),
    targetVersion: copyNullable(targetVersion, this.targetVersion),
    installMode: copyNullable(installMode, this.installMode),
    origin: copyNullable(origin, this.origin),
    expectedSha256: copyNullable(expectedSha256, this.expectedSha256),
    actualSha256: copyNullable(actualSha256, this.actualSha256),
    errorCode: copyNullable(errorCode, this.errorCode),
    errorMessage: copyNullable(errorMessage, this.errorMessage),
    canRetry: canRetry ?? this.canRetry,
  );

  Map<String, Object?> toJson() => {
    'phase': phase.name,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
    'targetVersion': targetVersion,
    'installMode': installMode?.name,
    'origin': origin?.name,
    'expectedSha256': expectedSha256,
    'actualSha256': actualSha256,
    'errorCode': errorCode,
    'errorMessage': errorMessage,
    'canRetry': canRetry,
  };

  factory UpdateProgressSnapshot.fromJson(Map<String, Object?> json) =>
      UpdateProgressSnapshot(
        phase: jsonEnum(json['phase'], UpdatePhase.values) ?? UpdatePhase.idle,
        receivedBytes: jsonInt(json['receivedBytes'], minimum: 0) ?? 0,
        totalBytes: jsonInt(json['totalBytes'], minimum: 0),
        targetVersion: jsonString(json['targetVersion']),
        installMode: jsonEnum(json['installMode'], UpdateInstallMode.values),
        origin: jsonEnum(json['origin'], UpdatePackageOrigin.values),
        expectedSha256: jsonString(json['expectedSha256']),
        actualSha256: jsonString(json['actualSha256']),
        errorCode: jsonString(json['errorCode']),
        errorMessage: jsonString(json['errorMessage']),
        canRetry: jsonBool(json['canRetry']) ?? false,
      );
}
