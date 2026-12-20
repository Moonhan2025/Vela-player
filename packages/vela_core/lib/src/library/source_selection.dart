import 'dart:async';

import 'package:meta/meta.dart';

import '../media/media_display_info.dart';
import '../media/media_source.dart';
import 'identity_resolution_engine.dart';
import 'library_records.dart';
import 'media_source_endpoint.dart';

/// Trusted evidence for one media timeline and optionally one verified track.
/// [trusted] allows exact inheritance when fingerprints match; [trackVerified]
/// is a separate check required before any subtitle or danmaku offset transfer.
@immutable
final class StreamTimelineEvidence {
  StreamTimelineEvidence({
    required String fingerprint,
    required String trackId,
    this.trusted = false,
    this.trackVerified = false,
  }) : fingerprint = fingerprint.trim(),
       trackId = trackId.trim() {
    if (this.fingerprint.isEmpty || this.trackId.isEmpty) {
      throw ArgumentError('Incomplete timeline evidence');
    }
  }

  final String fingerprint;
  final String trackId;
  final bool trusted;
  final bool trackVerified;

  bool sameTrustedTimeline(StreamTimelineEvidence? other) =>
      other != null &&
      trusted &&
      other.trusted &&
      fingerprint == other.fingerprint;

  bool sameVerifiedTrack(StreamTimelineEvidence? other) =>
      other != null &&
      trackVerified &&
      other.trackVerified &&
      trackId == other.trackId;

  @override
  bool operator ==(Object other) =>
      other is StreamTimelineEvidence &&
      fingerprint == other.fingerprint &&
      trackId == other.trackId &&
      trusted == other.trusted &&
      trackVerified == other.trackVerified;

  @override
  int get hashCode => Object.hash(fingerprint, trackId, trusted, trackVerified);
}

/// Immutable identity of one playable stream version. Only explicit revisions,
/// parts, trusted timeline evidence and exact confirmations establish equality.
@immutable
final class StreamIdentity {
  StreamIdentity({
    required this.episode,
    required this.sourceKey,
    String? assetRevision,
    String? bindingRevision,
    String? part,
    this.timeline,
    this.conflicted = false,
    this.revoked = false,
  }) : assetRevision = _cleanToken(assetRevision),
       bindingRevision = _cleanToken(bindingRevision),
       part = _cleanToken(part);

  final LogicalEpisodeKey episode;
  final SourceItemKey sourceKey;
  final String? assetRevision;
  final String? bindingRevision;
  final String? part;
  final StreamTimelineEvidence? timeline;
  final bool conflicted;
  final bool revoked;

  bool get isolated => conflicted || revoked;

  @override
  bool operator ==(Object other) =>
      other is StreamIdentity &&
      episode == other.episode &&
      sourceKey == other.sourceKey &&
      assetRevision == other.assetRevision &&
      bindingRevision == other.bindingRevision &&
      part == other.part &&
      timeline == other.timeline &&
      conflicted == other.conflicted &&
      revoked == other.revoked;

  @override
  int get hashCode => Object.hash(
    episode,
    sourceKey,
    assetRevision,
    bindingRevision,
    part,
    timeline,
    conflicted,
    revoked,
  );
}

/// A user confirmation applies only to this exact unordered pair, never as a
/// transitive link to a third stream.
@immutable
final class StreamConfirmation {
  StreamConfirmation(this.first, this.second) {
    if (first == second) {
      throw ArgumentError('Confirmation requires two distinct streams');
    }
  }

  final StreamIdentity first;
  final StreamIdentity second;

  bool matches(StreamIdentity a, StreamIdentity b) =>
      (first == a && second == b) || (first == b && second == a);

  @override
  bool operator ==(Object other) =>
      other is StreamConfirmation &&
      ((first == other.first && second == other.second) ||
          (first == other.second && second == other.first));

  @override
  int get hashCode => Object.hashAllUnordered([first, second]);
}

enum StreamAdmissionOutcome {
  zeroStart,
  ownBreakpoint,
  explicitNearby,
  exactInheritance,
  isolated,
}

enum StreamAdmissionReason {
  firstUnknownVersion,
  sameAssetImmutableRevision,
  trustedSameTimeline,
  confirmedPair,
  differentEpisode,
  differentPart,
  differentVersion,
  differentSource,
  conflictingEvidence,
  bindingChanged,
  unknownVersion,
  referenceIsolated,
  isolatedBinding,
}

@immutable
final class StreamAdmissionDecision {
  const StreamAdmissionDecision._({
    required this.admitted,
    required this.outcome,
    required this.reason,
    required this.inheritProgress,
    required this.inheritCompletion,
    required this.retainTracker,
    required this.inheritOffset,
    required this.useOwnBreakpoint,
    required this.explicitNearbyAllowed,
    required this.isolated,
  });

  final bool admitted;
  final StreamAdmissionOutcome outcome;
  final StreamAdmissionReason reason;
  final bool inheritProgress;
  final bool inheritCompletion;
  final bool retainTracker;
  final bool inheritOffset;
  final bool useOwnBreakpoint;
  final bool explicitNearbyAllowed;
  final bool isolated;

  bool get exactInheritance =>
      outcome == StreamAdmissionOutcome.exactInheritance;
  bool get inheritTiming => retainTracker;
}

/// Pure admission policy shared by source selection, resume and watch timing.
final class StreamAdmissionPolicy {
  StreamAdmissionPolicy({Iterable<StreamConfirmation> confirmations = const []})
    : confirmations = List.unmodifiable(confirmations);

  final List<StreamConfirmation> confirmations;

  bool isAdmissible(StreamIdentity identity) => !identity.isolated;

  StreamAdmissionDecision decide({
    required StreamIdentity target,
    StreamIdentity? reference,
    bool hasOwnBreakpoint = false,
    bool explicitNearbyAttempt = false,
  }) {
    if (target.isolated) {
      return StreamAdmissionDecision._(
        admitted: false,
        outcome: StreamAdmissionOutcome.isolated,
        reason: StreamAdmissionReason.isolatedBinding,
        inheritProgress: false,
        inheritCompletion: false,
        retainTracker: false,
        inheritOffset: false,
        useOwnBreakpoint: false,
        explicitNearbyAllowed: false,
        isolated: true,
      );
    }
    if (reference == null) {
      return _fresh(
        hasOwnBreakpoint: hasOwnBreakpoint,
        explicitNearbyAttempt: false,
        reason: StreamAdmissionReason.firstUnknownVersion,
      );
    }
    if (target.episode != reference.episode) {
      return _fresh(
        hasOwnBreakpoint: hasOwnBreakpoint,
        explicitNearbyAttempt: false,
        reason: StreamAdmissionReason.differentEpisode,
      );
    }
    final referenceIsolated = reference.isolated;
    final samePart = target.part == reference.part;
    final sameSource = target.sourceKey == reference.sourceKey;
    final bindingChangedSameSource =
        sameSource && target.bindingRevision != reference.bindingRevision;
    final trustedFingerprintConflict =
        target.timeline != null &&
        reference.timeline != null &&
        target.timeline!.trusted &&
        reference.timeline!.trusted &&
        target.timeline!.fingerprint != reference.timeline!.fingerprint;
    // Revocation, explicit trusted-fingerprint contradictions and a changed
    // same-source binding revision veto every inheritance, nearby and offset
    // path before any positive evidence is considered.
    final identityVeto =
        referenceIsolated ||
        trustedFingerprintConflict ||
        bindingChangedSameSource;
    final sameAsset =
        !identityVeto &&
        samePart &&
        sameSource &&
        target.assetRevision != null &&
        target.bindingRevision != null &&
        target.assetRevision == reference.assetRevision &&
        target.bindingRevision == reference.bindingRevision;
    final sameTimeline =
        !identityVeto &&
        samePart &&
        target.timeline != null &&
        target.timeline!.sameTrustedTimeline(reference.timeline);
    final confirmed =
        !identityVeto &&
        samePart &&
        target.assetRevision != null &&
        reference.assetRevision != null &&
        confirmations.any((pair) => pair.matches(target, reference));
    final inheritOffset =
        !identityVeto &&
        samePart &&
        target.timeline != null &&
        target.timeline!.sameVerifiedTrack(reference.timeline);
    if (sameAsset || sameTimeline || confirmed) {
      return StreamAdmissionDecision._(
        admitted: true,
        outcome: StreamAdmissionOutcome.exactInheritance,
        reason: sameAsset
            ? StreamAdmissionReason.sameAssetImmutableRevision
            : sameTimeline
            ? StreamAdmissionReason.trustedSameTimeline
            : StreamAdmissionReason.confirmedPair,
        inheritProgress: true,
        inheritCompletion: true,
        retainTracker: true,
        inheritOffset: inheritOffset,
        useOwnBreakpoint: false,
        explicitNearbyAllowed: false,
        isolated: false,
      );
    }
    final reason = referenceIsolated
        ? StreamAdmissionReason.referenceIsolated
        : trustedFingerprintConflict
        ? StreamAdmissionReason.conflictingEvidence
        : bindingChangedSameSource
        ? StreamAdmissionReason.bindingChanged
        : !samePart
        ? StreamAdmissionReason.differentPart
        : target.assetRevision == null || reference.assetRevision == null
        ? StreamAdmissionReason.unknownVersion
        : !sameSource
        ? StreamAdmissionReason.differentSource
        : StreamAdmissionReason.differentVersion;
    return _fresh(
      hasOwnBreakpoint: hasOwnBreakpoint,
      explicitNearbyAttempt: !identityVeto && samePart && explicitNearbyAttempt,
      reason: reason,
    );
  }

  bool mayInherit({
    required StreamIdentity target,
    required StreamIdentity reference,
  }) => decide(target: target, reference: reference).exactInheritance;

  bool mayTransferOffset({
    required StreamIdentity target,
    required StreamIdentity reference,
  }) => decide(target: target, reference: reference).inheritOffset;

  static StreamAdmissionDecision _fresh({
    required bool hasOwnBreakpoint,
    required bool explicitNearbyAttempt,
    required StreamAdmissionReason reason,
  }) {
    final nearby = explicitNearbyAttempt && !hasOwnBreakpoint;
    final own = hasOwnBreakpoint && !nearby;
    final outcome = nearby
        ? StreamAdmissionOutcome.explicitNearby
        : own
        ? StreamAdmissionOutcome.ownBreakpoint
        : StreamAdmissionOutcome.zeroStart;
    return StreamAdmissionDecision._(
      admitted: true,
      outcome: outcome,
      reason: reason,
      inheritProgress: false,
      inheritCompletion: false,
      retainTracker: false,
      inheritOffset: false,
      useOwnBreakpoint: own,
      explicitNearbyAllowed: nearby,
      isolated: false,
    );
  }
}

String? _cleanToken(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

/// Build from one snapshot. Preserve input order within a priority tier.
/// Supply failed keys for this viewing session only, never persist them.
final class SourceSelectionPolicy {
  // A detail load can create many policies from the same read-only root.
  // Freeze each facts map once inside that load, never across refreshes.
  static final _snapshotKey = Object();

  static Future<T> withSharedFacts<T>(Future<T> Function() project) =>
      runZoned(project, zoneValues: {
        _snapshotKey: Expando<Map<SourceItemKey, SourceItemFacts>>(),
      });

  static Map<SourceItemKey, SourceItemFacts> _freeze(
    Map<SourceItemKey, SourceItemFacts> facts,
  ) {
    if (facts.isEmpty) return const {};
    final cache = Zone.current[_snapshotKey] as Expando<Map<SourceItemKey, SourceItemFacts>>?;
    if (cache == null) return Map.unmodifiable(facts);
    return cache[facts] ??= Map.unmodifiable(facts);
  }

  SourceSelectionPolicy({
    required this.identity,
    Map<SourceItemKey, SourceItemFacts> facts = const {},
    Set<String> disabledEndpoints = const {},
    Set<SourceItemKey> failed = const {},
    this.manualSource,
    this.lastSource,
    this.previousSource,
    this.preferQuality = false,
    StreamAdmissionPolicy? streamAdmission,
    Map<SourceItemKey, StreamIdentity> streamIdentities = const {},
    this.referenceStream,
  }) : facts = _freeze(facts),
       disabledEndpoints = Set.unmodifiable(disabledEndpoints),
       failed = Set.unmodifiable(failed),
       streamAdmission = streamAdmission ?? StreamAdmissionPolicy(),
       streamIdentities = Map.unmodifiable(streamIdentities);

  final IdentityResolutionEngine identity;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Set<String> disabledEndpoints;
  final Set<SourceItemKey> failed;
  final SourceItemKey? manualSource;
  final SourceItemKey? lastSource;
  final SourceItemRef? previousSource;
  final bool preferQuality;
  final StreamAdmissionPolicy streamAdmission;
  final Map<SourceItemKey, StreamIdentity> streamIdentities;
  final StreamIdentity? referenceStream;

  List<SourceItemRef> candidates(
    LogicalEpisodeKey episode,
    Iterable<SourceItemRef> items,
  ) {
    final reference =
        referenceStream ??
        (lastSource == null ? null : streamIdentities[lastSource]);
    final local = <SourceItemRef>[];
    final remote = <SourceItemRef>[];
    final unverified = <SourceItemRef>[];
    final seen = <SourceItemKey>{};
    for (final item in items) {
      if (item.episodeKey != episode.episodeKey ||
          identity.resolve(item) != episode.resolvedSeriesId ||
          disabledEndpoints.contains(item.endpointId) ||
          failed.contains(item.key) ||
          !seen.add(item.key)) {
        continue;
      }
      final stream = streamIdentities[item.key];
      if (stream != null) {
        if (stream.sourceKey != item.key) {
          throw ArgumentError('Mismatched stream identity');
        }
        if (stream.episode != episode ||
            !streamAdmission.isAdmissible(stream)) {
          continue;
        }
      }
      final fact = facts[item.key];
      if (fact != null && fact.sourceKey != item.key) {
        throw ArgumentError('Mismatched source facts');
      }
      final availability = fact?.availability ?? SourceItemAvailability.unknown;
      if (availability != SourceItemAvailability.available &&
          availability != SourceItemAvailability.unknown) {
        continue;
      }
      if (fact?.directPlay == false) continue;
      if (item.kind == MediaSourceKind.localFile) {
        local.add(item);
      } else {
        (availability == SourceItemAvailability.available ? remote : unverified)
            .add(item);
      }
    }
    final ready = [...local, ...remote];
    final prior = previousSource;
    final continuity =
        prior != null &&
        identity.resolve(prior) == episode.resolvedSeriesId &&
        failed.isEmpty &&
        (lastSource == null || ready.any((s) => s.key == lastSource));
    if (ready.length > 1 &&
        (preferQuality || continuity || reference != null)) {
      final previous = continuity ? _edition(prior) : null;
      final scores =
          [
            for (final (index, source) in ready.indexed)
              (
                index: index,
                score: _rank(
                  source,
                  previous,
                  streamRank: reference == null
                      ? null
                      : _streamRank(source, reference),
                ),
              ),
          ]..sort((a, b) {
            for (var i = 0; i < a.score.length; i++) {
              final diff = b.score[i].compareTo(a.score[i]);
              if (diff != 0) return diff;
            }
            return a.index.compareTo(b.index);
          });
      final original = ready.toList();
      ready.setAll(0, scores.map((s) => original[s.index]));
    }
    void promote(SourceItemKey? key) {
      if (key == null) return;
      final index = ready.indexWhere((s) => s.key == key);
      if (index > 0) ready.insert(0, ready.removeAt(index));
    }

    if (!preferQuality) promote(lastSource);
    ready.addAll(unverified);
    promote(manualSource);
    return List.unmodifiable(ready);
  }

  int _streamRank(SourceItemRef item, StreamIdentity reference) {
    final stream = streamIdentities[item.key];
    if (stream == null) return 0;
    final decision = streamAdmission.decide(
      target: stream,
      reference: reference,
    );
    if (!decision.admitted) return -1;
    return decision.exactInheritance ? 2 : 1;
  }

  // Filename claims are tie breakers, never evidence of episode identity.
  static ({String? group, FilenameMediaClaims claims}) _edition(
    SourceItemRef item,
  ) {
    final name = (item.locator ?? '').split(RegExp(r'[/\\]')).last;
    final group = RegExp(r'^\[([^\]]{2,48})\]').firstMatch(name)?[1];
    return (
      group: group?.trim().toLowerCase(),
      claims: MediaTitleSanitizer.parseFilename(name),
    );
  }

  List<int> _rank(
    SourceItemRef item,
    ({String? group, FilenameMediaClaims claims})? prior, {
    int? streamRank,
  }) {
    final edition = _edition(item);
    final claims = edition.claims;
    final fact = facts[item.key];
    final resolution = fact?.resolutionHint ?? claims.claimedResolution ?? '';
    final height =
        fact?.videoHeight ??
        int.tryParse(
          RegExp(r'(\d{3,4})[pPiI]?$').firstMatch(resolution)?[1] ?? '',
        ) ??
        0;
    return [
      if (preferQuality) ...[
        height,
        fact?.bitrateBps ?? 0,
        if (claims.claimedSource?.startsWith('BD') == true) 1 else 0,
        if (claims.claimedVideoCodec == 'HEVC' ||
            claims.claimedVideoCodec == 'AV1')
          1
        else
          0,
        if (claims.claimedHdr != null) 1 else 0,
      ],
      ?streamRank,
      if (prior != null) ...[
        if (prior.group != null && prior.group == edition.group) 1 else 0,
        if (prior.claims.claimedSource != null &&
            prior.claims.claimedSource == claims.claimedSource)
          1
        else
          0,
      ],
    ];
  }
}
