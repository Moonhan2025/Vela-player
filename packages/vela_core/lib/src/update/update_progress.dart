import 'package:meta/meta.dart';

import '../config/download_source_config.dart';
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
  paused,
}

enum UpdateDownloadStep { manifest, sampling, transfer }

@immutable
class UpdateProgressSnapshot {
  const UpdateProgressSnapshot({
    required this.phase,
    this.downloadStep,
    DownloadRouteNotice? route,
    this.receivedBytes = 0,
    this.totalBytes,
    this.bytesPerSecond,
    this.targetVersion,
    this.installMode,
    this.origin,
    this.source,
    this.expectedSha256,
    this.actualSha256,
    this.errorCode,
    this.errorMessage,
    this.canRetry = false,
  }) : route = phase == UpdatePhase.downloading &&
            downloadStep != UpdateDownloadStep.manifest
        ? route
        : null;

  final UpdatePhase phase;
  final UpdateDownloadStep? downloadStep;

  /// Live task only. Never persist a route or the authority to change it.
  final DownloadRouteNotice? route;
  final int receivedBytes;
  final int? totalBytes;
  final int? bytesPerSecond;
  final String? targetVersion;
  final UpdateInstallMode? installMode;
  final UpdatePackageOrigin? origin;
  final DownloadHitSource? source;
  final String? expectedSha256;
  final String? actualSha256;
  final String? errorCode;
  final String? errorMessage;
  final bool canRetry;

  UpdateProgressSnapshot copyWith({
    UpdatePhase? phase,
    Object? downloadStep = keepNullable,
    Object? route = keepNullable,
    int? receivedBytes,
    Object? totalBytes = keepNullable,
    Object? bytesPerSecond = keepNullable,
    Object? targetVersion = keepNullable,
    Object? installMode = keepNullable,
    Object? origin = keepNullable,
    Object? source = keepNullable,
    Object? expectedSha256 = keepNullable,
    Object? actualSha256 = keepNullable,
    Object? errorCode = keepNullable,
    Object? errorMessage = keepNullable,
    bool? canRetry,
  }) => UpdateProgressSnapshot(
    phase: phase ?? this.phase,
    downloadStep: (phase ?? this.phase) == UpdatePhase.downloading
        ? copyNullable(downloadStep, this.downloadStep)
        : null,
    route: copyNullable(route, this.route),
    receivedBytes: receivedBytes ?? this.receivedBytes,
    totalBytes: copyNullable(totalBytes, this.totalBytes),
    bytesPerSecond: copyNullable(bytesPerSecond, this.bytesPerSecond),
    targetVersion: copyNullable(targetVersion, this.targetVersion),
    installMode: copyNullable(installMode, this.installMode),
    origin: copyNullable(origin, this.origin),
    source: copyNullable(source, this.source),
    expectedSha256: copyNullable(expectedSha256, this.expectedSha256),
    actualSha256: copyNullable(actualSha256, this.actualSha256),
    errorCode: copyNullable(errorCode, this.errorCode),
    errorMessage: copyNullable(errorMessage, this.errorMessage),
    canRetry: canRetry ?? this.canRetry,
  );

  Map<String, Object?> toJson() => {
    'phase': phase.name,
    if (phase == UpdatePhase.downloading) 'downloadStep': ?downloadStep?.name,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
    'bytesPerSecond': ?bytesPerSecond,
    'targetVersion': targetVersion,
    'installMode': installMode?.name,
    'origin': origin?.name,
    'source': ?source?.name,
    'expectedSha256': expectedSha256,
    'actualSha256': actualSha256,
    'errorCode': errorCode,
    'errorMessage': errorMessage,
    'canRetry': canRetry,
  };

  factory UpdateProgressSnapshot.fromJson(Map<String, Object?> json) {
    final parsedRate = jsonInt(json['bytesPerSecond']);
    final phase = jsonEnum(json['phase'], UpdatePhase.values) ?? UpdatePhase.idle;
    return UpdateProgressSnapshot(
      phase: phase,
      downloadStep: phase == UpdatePhase.downloading
          ? jsonEnum(json['downloadStep'], UpdateDownloadStep.values)
          : null,
      receivedBytes: jsonInt(json['receivedBytes'], minimum: 0) ?? 0,
      totalBytes: jsonInt(json['totalBytes'], minimum: 0),
      bytesPerSecond: parsedRate != null && parsedRate >= 0 ? parsedRate : null,
      targetVersion: jsonString(json['targetVersion']),
      installMode: jsonEnum(json['installMode'], UpdateInstallMode.values),
      origin: jsonEnum(json['origin'], UpdatePackageOrigin.values),
      source: jsonEnum(json['source'], DownloadHitSource.values),
      expectedSha256: jsonString(json['expectedSha256']),
      actualSha256: jsonString(json['actualSha256']),
      errorCode: jsonString(json['errorCode']),
      errorMessage: jsonString(json['errorMessage']),
      canRetry: jsonBool(json['canRetry']) ?? false,
    );
  }
}

const int _kBytesPerKiB = 1024;
const int _kBytesPerMiB = 1024 * 1024;
const int _kBytesPerGiB = 1024 * 1024 * 1024;

({String value, String unit}) _splitTransferBytes(int bytes) {
  final safe = bytes < 0 ? 0 : bytes;
  if (safe < _kBytesPerKiB) {
    return (value: '$safe', unit: 'B');
  }
  if (safe < _kBytesPerMiB) {
    return (value: (safe / _kBytesPerKiB).toStringAsFixed(1), unit: 'KB');
  }
  if (safe < _kBytesPerGiB) {
    return (value: (safe / _kBytesPerMiB).toStringAsFixed(1), unit: 'MB');
  }
  return (value: (safe / _kBytesPerGiB).toStringAsFixed(2), unit: 'GB');
}

/// Formats a byte count using binary IEC thresholds with KB/MB/GB labels.
String formatTransferBytes(int bytes) {
  final parts = _splitTransferBytes(bytes);
  return '${parts.value} ${parts.unit}';
}

/// Formats a transfer rate in bytes/sec (`<= 0` -> `"0 KB/s"`).
String formatTransferRate(int bytesPerSecond) {
  if (bytesPerSecond <= 0) return '0 KB/s';
  if (bytesPerSecond < _kBytesPerMiB) {
    return '${(bytesPerSecond / _kBytesPerKiB).toStringAsFixed(1)} KB/s';
  }
  return '${(bytesPerSecond / _kBytesPerMiB).toStringAsFixed(2)} MB/s';
}

/// Combines received bytes, optional total bytes, and optional transfer rate
/// into a compact progress label.
String formatDownloadProgress({
  required int receivedBytes,
  int? totalBytes,
  int? bytesPerSecond,
}) {
  final received = _splitTransferBytes(receivedBytes);
  final String sizeText;
  if (totalBytes != null && totalBytes > 0) {
    final total = _splitTransferBytes(totalBytes);
    sizeText = received.unit == total.unit
        ? '${received.value} / ${total.value} ${total.unit}'
        : '${received.value} ${received.unit} / ${total.value} ${total.unit}';
  } else {
    sizeText = '${received.value} ${received.unit}';
  }
  if (bytesPerSecond != null && bytesPerSecond > 0) {
    return '$sizeText · ${formatTransferRate(bytesPerSecond)}';
  }
  return sizeText;
}

/// Sliding-window smoothed transfer-rate estimator (default 2000ms window).
final class TransferRateWindow {
  TransferRateWindow({this.windowMs = 2000});

  final int windowMs;
  final List<({int elapsedMs, int cumulativeBytes})> _samples =
      <({int elapsedMs, int cumulativeBytes})>[];

  /// Records cumulative downloaded bytes at [elapsedMs] and returns the
  /// smoothed rate in bytes/sec (`>= 0`).
  int record({required int elapsedMs, required int cumulativeBytes}) {
    final safeBytes = cumulativeBytes < 0 ? 0 : cumulativeBytes;
    final effectiveWindow = windowMs > 0 ? windowMs : 1;

    if (_samples.isNotEmpty) {
      final last = _samples.last;
      if (elapsedMs < last.elapsedMs || safeBytes < last.cumulativeBytes) {
        // Reset on clock rollback or transfer restart so rates never invert.
        _samples
          ..clear()
          ..add((elapsedMs: elapsedMs, cumulativeBytes: safeBytes));
        return 0;
      }
      if (elapsedMs == last.elapsedMs) {
        _samples[_samples.length - 1] = (
          elapsedMs: elapsedMs,
          cumulativeBytes: safeBytes,
        );
      } else {
        _samples.add((elapsedMs: elapsedMs, cumulativeBytes: safeBytes));
      }
    } else {
      _samples.add((elapsedMs: elapsedMs, cumulativeBytes: safeBytes));
      return 0;
    }

    final cutoff = elapsedMs - effectiveWindow;
    while (_samples.length > 2 && _samples.first.elapsedMs < cutoff) {
      _samples.removeAt(0);
    }

    final oldest = _samples.first;
    final newest = _samples.last;
    final deltaMs = newest.elapsedMs - oldest.elapsedMs;
    if (deltaMs <= 0) return 0;
    final deltaBytes = newest.cumulativeBytes - oldest.cumulativeBytes;
    if (deltaBytes <= 0) return 0;
    return (deltaBytes * 1000 / deltaMs).round();
  }

  void reset() => _samples.clear();
}
