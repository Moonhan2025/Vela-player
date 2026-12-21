import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_rule_resolution.dart';

typedef StreamPlayRelease = Future<void> Function();

typedef StreamPlayCancelCallback = void Function(SourceItemRef candidate);

typedef StreamPlayOpenCallback = Future<bool> Function(StreamPlayOpenHandoff handoff);

typedef StreamPlayLeaseFactory = Future<StreamPlayIssuedLease> Function(
  StreamMediaLeaseGrant grant, {
  required StreamTransport transport,
  required StreamAddressPolicy addressPolicy,
  required StreamRequestCancellation cancellation,
});

@immutable
final class StreamPlayAssetEvidence {
  const StreamPlayAssetEvidence({
    this.strongEtag,
    this.etagOrigin,
    this.etagResourcePath,
    this.sourceRevision,
    this.confirmedBindingRevision,
    this.revoked = false,
    this.conflicted = false,
  });

  final String? strongEtag;
  final String? etagOrigin;
  final String? etagResourcePath;
  final String? sourceRevision;
  final String? confirmedBindingRevision;
  final bool revoked;
  final bool conflicted;
}

@immutable
final class StreamPlayEvidenceContext {
  const StreamPlayEvidenceContext({
    required this.episode,
    required this.source,
    required this.mediaUri,
    required this.mediaKind,
    required this.ruleId,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this.cancellation,
  });

  final LogicalEpisodeKey episode;
  final SourceItemRef source;
  final Uri mediaUri;
  final StreamMediaKind mediaKind;
  final String ruleId;
  final String workName;
  final String roadName;
  final String chapterName;
  final StreamRequestCancellation cancellation;

  @override
  String toString() =>
      'StreamPlayEvidenceContext(source: ${source.key}, '
      'kind: ${mediaKind.name})';
}

typedef StreamPlayEvidenceCallback = Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

typedef StreamPlayConfirmCallback = Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

typedef StreamPlayRecoveryCallback = Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

@immutable
final class StreamPlayIssuedLease {
  const StreamPlayIssuedLease({required this.uri, required this.release, this.evidence, this.headerCacheHit = false});

  final bool headerCacheHit;

  final Uri uri;
  final StreamPlayRelease release;
  final StreamPlayAssetEvidence? evidence;
}

@immutable
final class StreamPlayOpenHandoff {
  const StreamPlayOpenHandoff({
    required this.identity,
    required this.source,
    required this.request,
    required this.release,
    this.beginPlayerOpen,
    this.onBackendOpen,
    this.onFirstFrame,
  });

  /// Invoked after identity/version checks, directly before opening the player.
  final bool Function()? beginPlayerOpen;
  final VoidCallback? onBackendOpen;
  final VoidCallback? onFirstFrame;
  final StreamIdentity identity;
  final SourceItemRef source;
  final MediaOpenRequest request;
  final StreamPlayRelease release;

  @override
  String toString() => 'StreamPlayOpenHandoff(source: ${source.key})';
}

/// High-level inline loading phase exposed to [WorkDetailView] during online
/// stream startup so episode cards can show live progress without blocking UI.
enum StreamPlayPhase {
  matchingRoute('匹配线路'),
  sniffingStream('嗅探视频流'),
  openingStream('建立代理与缓冲');

  const StreamPlayPhase(this.label);
  final String label;
}

@immutable
final class StreamPlayPhaseState {
  const StreamPlayPhaseState({
    required this.workId,
    required this.chapterKey,
    required this.phase,
    required this.startedAt,
    this.subjectId,
    this.episodeNumber,
    this.detailLabel,
  });

  final String workId;
  final String chapterKey;
  final StreamPlayPhase phase;
  final DateTime startedAt;
  final int? subjectId;
  final int? episodeNumber;
  final String? detailLabel;

  String get label => detailLabel == null ? phase.label : '${phase.label} $detailLabel';

  StreamPlayPhaseState copyWith({StreamPlayPhase? phase, String? detailLabel}) => StreamPlayPhaseState(
    workId: workId,
    chapterKey: chapterKey,
    phase: phase ?? this.phase,
    startedAt: startedAt,
    subjectId: subjectId,
    episodeNumber: episodeNumber,
    detailLabel: detailLabel ?? this.detailLabel,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamPlayPhaseState &&
          workId == other.workId &&
          chapterKey == other.chapterKey &&
          phase == other.phase &&
          startedAt == other.startedAt &&
          subjectId == other.subjectId &&
          episodeNumber == other.episodeNumber &&
          detailLabel == other.detailLabel;

  @override
  int get hashCode => Object.hash(workId, chapterKey, phase, startedAt, subjectId, episodeNumber, detailLabel);
}

@immutable
final class StreamStartupTimingRecord {
  const StreamStartupTimingRecord({
    required this.ruleId,
    required this.preloadedHit,
    required this.chapterMs,
    required this.sniffMs,
    required this.leaseMs,
    required this.totalMs,
    required this.succeeded,
    this.searchMs = -1,
    this.firstFrameMs = -1,
    this.catalogCacheHit = false,
    this.queryFallbackTier = -1,
    this.fastPathKind = 'none',
    this.raceWinnerIndex = -1,
    this.leaseHeaderCacheHit = false,
    this.sniffCode,
    this.failureCode,
  });

  final String ruleId;
  final bool preloadedHit;
  final int searchMs;
  /// Backend open to the first generation-verified video output sample.
  /// A successful handoff without an observed sample still reports -1.
  final int firstFrameMs;
  final bool catalogCacheHit;
  final int queryFallbackTier;
  final String fastPathKind;
  final int raceWinnerIndex;
  final bool leaseHeaderCacheHit;
  final int chapterMs;
  final int sniffMs;
  final int leaseMs;
  final int totalMs;
  final bool succeeded;
  final String? sniffCode;
  final String? failureCode;

  @override
  String toString() =>
      'StreamStartupTimingRecord(ruleId: $ruleId, preloadedHit: $preloadedHit, '
      'searchMs: $searchMs, '
      'firstFrameMs: $firstFrameMs, '
      'catalogCacheHit: $catalogCacheHit, '
      'queryFallbackTier: $queryFallbackTier, '
      'fastPathKind: $fastPathKind, '
      'raceWinnerIndex: $raceWinnerIndex, '
      'leaseHeaderCacheHit: $leaseHeaderCacheHit, '
      'chapterMs: $chapterMs, sniffMs: $sniffMs, leaseMs: $leaseMs, '
      'totalMs: $totalMs, succeeded: $succeeded, '
      'sniffCode: $sniffCode, failureCode: $failureCode)';
}

typedef StreamStartupTimingCallback = void Function(StreamStartupTimingRecord record);
