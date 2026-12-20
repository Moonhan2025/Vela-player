import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  LogicalEpisodeKey episode([String key = 's01e01']) =>
      LogicalEpisodeKey('orbit', key);
  SourceItemKey sourceKey(String endpoint, String id) =>
      (endpointId: endpoint, providerItemId: id);
  StreamIdentity stream({
    String episodeKey = 's01e01',
    String endpoint = 'disk',
    String id = 'a',
    String? asset = 'asset-r1',
    String? binding = 'bind-r1',
    String? part,
    StreamTimelineEvidence? timeline,
    bool conflicted = false,
    bool revoked = false,
  }) => StreamIdentity(
    episode: episode(episodeKey),
    sourceKey: sourceKey(endpoint, id),
    assetRevision: asset,
    bindingRevision: binding,
    part: part,
    timeline: timeline,
    conflicted: conflicted,
    revoked: revoked,
  );

  test('first-time unknown version on the same episode starts at zero', () {
    final policy = StreamAdmissionPolicy();
    final first = policy.decide(target: stream(asset: null, binding: null));
    expect(first.admitted, isTrue);
    expect(first.outcome, StreamAdmissionOutcome.zeroStart);
    expect(first.reason, StreamAdmissionReason.firstUnknownVersion);
    expect(first.inheritProgress, isFalse);
    expect(first.inheritCompletion, isFalse);
    expect(first.retainTracker, isFalse);
    expect(first.inheritTiming, isFalse);
    expect(first.inheritOffset, isFalse);

    final prior = stream(id: 'a', asset: null, binding: null);
    final next = stream(endpoint: 'nas', id: 'b', asset: null, binding: null);
    final decision = policy.decide(target: next, reference: prior);
    expect(decision.admitted, isTrue);
    expect(decision.outcome, StreamAdmissionOutcome.zeroStart);
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    expect(decision.inheritCompletion, isFalse);
    expect(decision.retainTracker, isFalse);
    expect(decision.inheritOffset, isFalse);
  });

  test(
    'only same source with immutable asset and binding revisions inherits',
    () {
      final policy = StreamAdmissionPolicy();
      final original = stream(
        asset: 'asset-r1',
        binding: 'bind-r1',
        part: 'part-1',
      );
      final sameVersion = stream(
        asset: 'asset-r1',
        binding: 'bind-r1',
        part: 'part-1',
      );
      final inherited = policy.decide(target: sameVersion, reference: original);
      expect(inherited.outcome, StreamAdmissionOutcome.exactInheritance);
      expect(
        inherited.reason,
        StreamAdmissionReason.sameAssetImmutableRevision,
      );
      expect(inherited.inheritProgress, isTrue);
      expect(inherited.inheritCompletion, isTrue);
      expect(inherited.retainTracker, isTrue);
      expect(inherited.inheritTiming, isTrue);
      expect(inherited.inheritOffset, isFalse);

      // Different source with the same revision strings is not same asset.
      final crossSourceMirror = stream(
        endpoint: 'nas',
        id: 'mirror',
        asset: 'asset-r1',
        binding: 'bind-r1',
        part: 'part-1',
      );
      final crossSource = policy.decide(
        target: crossSourceMirror,
        reference: original,
      );
      expect(crossSource.exactInheritance, isFalse);
      expect(crossSource.inheritProgress, isFalse);
      expect(crossSource.retainTracker, isFalse);

      // Missing or changed binding revision does not qualify as same asset.
      final missingBinding = stream(
        asset: 'asset-r1',
        binding: null,
        part: 'part-1',
      );
      expect(
        policy
            .decide(target: missingBinding, reference: missingBinding)
            .exactInheritance,
        isFalse,
      );
      final changedBinding = stream(
        asset: 'asset-r1',
        binding: 'bind-r2',
        part: 'part-1',
      );
      expect(
        policy
            .decide(target: changedBinding, reference: original)
            .exactInheritance,
        isFalse,
      );

      final differentCut = stream(
        endpoint: 'nas',
        id: 'cut',
        asset: 'asset-r2',
        binding: 'bind-r1',
        part: 'part-1',
      );
      final cut = policy.decide(target: differentCut, reference: original);
      expect(cut.exactInheritance, isFalse);
      expect(cut.inheritProgress, isFalse);
      expect(cut.retainTracker, isFalse);

      final otherPart = stream(
        endpoint: 'nas',
        id: 'part2',
        asset: 'asset-r1',
        binding: 'bind-r1',
        part: 'part-2',
      );
      final partDecision = policy.decide(
        target: otherPart,
        reference: original,
      );
      expect(partDecision.exactInheritance, isFalse);
      expect(partDecision.reason, StreamAdmissionReason.differentPart);

      final unknownA = stream(asset: null, binding: 'bind-r1', part: 'part-1');
      final unknownB = stream(
        endpoint: 'nas',
        id: 'unknown-b',
        asset: null,
        binding: 'bind-r1',
        part: 'part-1',
      );
      expect(
        policy.decide(target: unknownB, reference: unknownA).exactInheritance,
        isFalse,
      );
      expect(
        policy.decide(target: unknownA, reference: unknownA).exactInheritance,
        isFalse,
      );
    },
  );

  test('trusted timeline inherits, offsets require a verified same track', () {
    final policy = StreamAdmissionPolicy();
    final original = stream(
      asset: 'asset-r1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-a',
        trusted: true,
        trackVerified: true,
      ),
    );
    final sameTimelineDifferentTrack = stream(
      endpoint: 'nas',
      id: 'b',
      asset: 'asset-r2',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-b',
        trusted: true,
        trackVerified: true,
      ),
    );
    final inherited = policy.decide(
      target: sameTimelineDifferentTrack,
      reference: original,
    );
    expect(inherited.outcome, StreamAdmissionOutcome.exactInheritance);
    expect(inherited.reason, StreamAdmissionReason.trustedSameTimeline);
    expect(inherited.inheritProgress, isTrue);
    expect(inherited.retainTracker, isTrue);
    expect(inherited.inheritOffset, isFalse);

    final sameTimelineSameTrack = stream(
      endpoint: 'nas',
      id: 'bt',
      asset: 'asset-r2',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-a',
        trusted: true,
        trackVerified: true,
      ),
    );
    final exactOffset = policy.decide(
      target: sameTimelineSameTrack,
      reference: original,
    );
    expect(exactOffset.exactInheritance, isTrue);
    expect(exactOffset.inheritOffset, isTrue);

    final untrusted = stream(
      endpoint: 'nas',
      id: 'c',
      asset: 'asset-r3',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-a',
        trusted: false,
        trackVerified: false,
      ),
    );
    final untrustedDecision = policy.decide(
      target: untrusted,
      reference: original,
    );
    expect(untrustedDecision.exactInheritance, isFalse);
    expect(untrustedDecision.inheritProgress, isFalse);
    expect(untrustedDecision.retainTracker, isFalse);
    expect(untrustedDecision.inheritOffset, isFalse);

    final differentFingerprint = stream(
      endpoint: 'nas',
      id: 'd',
      asset: 'asset-r4',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-2',
        trackId: 'track-a',
        trusted: true,
        trackVerified: true,
      ),
    );
    expect(
      policy
          .decide(target: differentFingerprint, reference: original)
          .exactInheritance,
      isFalse,
    );

    final offsetA = stream(
      id: 'oa',
      asset: 'old-cut',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-old',
        trackId: 'track-z',
        trusted: false,
        trackVerified: true,
      ),
    );
    final offsetB = stream(
      endpoint: 'nas',
      id: 'ob',
      asset: 'new-cut',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-new',
        trackId: 'track-z',
        trusted: false,
        trackVerified: true,
      ),
    );
    final offsetDecision = policy.decide(target: offsetB, reference: offsetA);
    expect(offsetDecision.exactInheritance, isFalse);
    expect(offsetDecision.inheritProgress, isFalse);
    expect(offsetDecision.retainTracker, isFalse);
    expect(offsetDecision.inheritOffset, isFalse);

    final unverifiedTrack = stream(
      endpoint: 'nas',
      id: 'oc',
      asset: 'new-cut',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-new',
        trackId: 'track-z',
        trusted: false,
        trackVerified: false,
      ),
    );
    expect(
      policy.decide(target: unverifiedTrack, reference: offsetA).inheritOffset,
      isFalse,
    );

    final otherPart = stream(
      endpoint: 'nas',
      id: 'op',
      asset: 'new-cut',
      part: 'part-2',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-new',
        trackId: 'track-z',
        trusted: false,
        trackVerified: true,
      ),
    );
    expect(
      policy.decide(target: otherPart, reference: offsetA).inheritOffset,
      isFalse,
    );
  });

  test('user confirmation is limited to one exact pair and not transitive', () {
    final a = stream(id: 'a', asset: 'asset-a');
    final b = stream(endpoint: 'nas', id: 'b', asset: 'asset-b');
    final c = stream(endpoint: 'cloud', id: 'c', asset: 'asset-c');
    final ab = StreamAdmissionPolicy(confirmations: [StreamConfirmation(a, b)]);
    final direct = ab.decide(target: b, reference: a);
    expect(direct.outcome, StreamAdmissionOutcome.exactInheritance);
    expect(direct.reason, StreamAdmissionReason.confirmedPair);
    expect(ab.decide(target: a, reference: b).exactInheritance, isTrue);
    expect(ab.decide(target: c, reference: b).exactInheritance, isFalse);
    expect(ab.decide(target: c, reference: a).exactInheritance, isFalse);

    final chain = StreamAdmissionPolicy(
      confirmations: [StreamConfirmation(a, b), StreamConfirmation(b, c)],
    );
    expect(chain.decide(target: c, reference: b).exactInheritance, isTrue);
    expect(chain.decide(target: c, reference: a).exactInheritance, isFalse);

    final changedRevision = stream(endpoint: 'nas', id: 'b', asset: 'asset-b2');
    expect(
      chain.decide(target: changedRevision, reference: a).exactInheritance,
      isFalse,
    );
    final otherEpisode = stream(
      episodeKey: 's01e02',
      id: 'a',
      asset: 'asset-a',
    );
    expect(
      chain.decide(target: otherEpisode, reference: a).exactInheritance,
      isFalse,
    );
  });

  test(
    'confirmation cannot bypass identity contradictions or revoked state',
    () {
      StreamAdmissionPolicy policyFor(StreamIdentity a, StreamIdentity b) =>
          StreamAdmissionPolicy(confirmations: [StreamConfirmation(a, b)]);

      final validA = stream(id: 'a', asset: 'asset-a', part: 'part-1');
      final otherPart = stream(
        endpoint: 'nas',
        id: 'b',
        asset: 'asset-b',
        part: 'part-2',
      );
      expect(
        policyFor(
          validA,
          otherPart,
        ).decide(target: otherPart, reference: validA).exactInheritance,
        isFalse,
      );

      final missingAsset = stream(
        endpoint: 'nas',
        id: 'c',
        asset: null,
        part: 'part-1',
      );
      expect(
        policyFor(
          validA,
          missingAsset,
        ).decide(target: missingAsset, reference: validA).exactInheritance,
        isFalse,
      );

      final fingerprintA = stream(
        id: 'fa',
        asset: 'asset-a',
        part: 'part-1',
        timeline: StreamTimelineEvidence(
          fingerprint: 'tl-a',
          trackId: 'track-a',
          trusted: true,
        ),
      );
      final fingerprintB = stream(
        endpoint: 'nas',
        id: 'fb',
        asset: 'asset-b',
        part: 'part-1',
        timeline: StreamTimelineEvidence(
          fingerprint: 'tl-b',
          trackId: 'track-b',
          trusted: true,
        ),
      );
      expect(
        policyFor(fingerprintA, fingerprintB)
            .decide(target: fingerprintB, reference: fingerprintA)
            .exactInheritance,
        isFalse,
      );

      final sameSourceRebound = stream(
        id: 'a',
        asset: 'asset-a',
        binding: 'bind-r2',
        part: 'part-1',
      );
      expect(
        policyFor(
          validA,
          sameSourceRebound,
        ).decide(target: sameSourceRebound, reference: validA).exactInheritance,
        isFalse,
      );

      final revokedB = stream(
        endpoint: 'nas',
        id: 'revoked-b',
        asset: 'asset-b',
        part: 'part-1',
        revoked: true,
      );
      final revokedPolicy = StreamAdmissionPolicy(
        confirmations: [StreamConfirmation(validA, revokedB)],
      );
      expect(
        revokedPolicy.decide(target: revokedB, reference: validA).admitted,
        isFalse,
      );
      expect(
        revokedPolicy
            .decide(target: validA, reference: revokedB)
            .exactInheritance,
        isFalse,
      );

      // Different segment, revoke and conflict cannot enable explicit nearby.
      final reference = stream(id: 'near-a', asset: 'asset-r1', part: 'part-1');
      final otherSegment = stream(
        endpoint: 'nas',
        id: 'near-b',
        asset: 'asset-r2',
        part: 'part-2',
      );
      final segmentNearby = StreamAdmissionPolicy().decide(
        target: otherSegment,
        reference: reference,
        explicitNearbyAttempt: true,
      );
      expect(segmentNearby.explicitNearbyAllowed, isFalse);
      expect(
        segmentNearby.outcome,
        isNot(StreamAdmissionOutcome.explicitNearby),
      );

      final revokedReference = stream(
        id: 'near-revoked',
        asset: 'asset-r1',
        part: 'part-1',
        revoked: true,
      );
      final revokedNearby = StreamAdmissionPolicy().decide(
        target: reference,
        reference: revokedReference,
        explicitNearbyAttempt: true,
      );
      expect(revokedNearby.explicitNearbyAllowed, isFalse);
      expect(
        revokedNearby.outcome,
        isNot(StreamAdmissionOutcome.explicitNearby),
      );

      final conflictedTarget = stream(
        endpoint: 'nas',
        id: 'near-conflict',
        asset: 'asset-r2',
        part: 'part-1',
        conflicted: true,
      );
      final conflictNearby = StreamAdmissionPolicy().decide(
        target: conflictedTarget,
        reference: reference,
        explicitNearbyAttempt: true,
      );
      expect(conflictNearby.admitted, isFalse);
      expect(conflictNearby.explicitNearbyAllowed, isFalse);
    },
  );

  test('unknown or different versions allow only own start modes', () {
    final policy = StreamAdmissionPolicy();
    final reference = stream(id: 'a', asset: 'asset-r1');
    final target = stream(endpoint: 'nas', id: 'b', asset: 'asset-r2');
    final zero = policy.decide(target: target, reference: reference);
    expect(zero.outcome, StreamAdmissionOutcome.zeroStart);
    expect(zero.useOwnBreakpoint, isFalse);
    expect(zero.explicitNearbyAllowed, isFalse);
    expect(zero.inheritProgress, isFalse);
    expect(zero.inheritCompletion, isFalse);
    expect(zero.retainTracker, isFalse);

    final own = policy.decide(
      target: target,
      reference: reference,
      hasOwnBreakpoint: true,
    );
    expect(own.outcome, StreamAdmissionOutcome.ownBreakpoint);
    expect(own.useOwnBreakpoint, isTrue);
    expect(own.inheritProgress, isFalse);
    expect(own.retainTracker, isFalse);

    final nearby = policy.decide(
      target: target,
      reference: reference,
      explicitNearbyAttempt: true,
    );
    expect(nearby.outcome, StreamAdmissionOutcome.explicitNearby);
    expect(nearby.explicitNearbyAllowed, isTrue);
    expect(nearby.inheritProgress, isFalse);
    expect(nearby.inheritCompletion, isFalse);
    expect(nearby.retainTracker, isFalse);
    expect(nearby.inheritOffset, isFalse);
  });

  test('conflicted or revoked bindings stay isolated', () {
    final policy = StreamAdmissionPolicy();
    final clean = stream(id: 'clean', asset: 'asset-r1');
    for (final bad in [
      stream(id: 'bad-conflict', asset: 'asset-r1', conflicted: true),
      stream(id: 'bad-revoked', asset: 'asset-r1', revoked: true),
    ]) {
      final blocked = policy.decide(target: bad, reference: clean);
      expect(blocked.admitted, isFalse);
      expect(blocked.isolated, isTrue);
      expect(blocked.outcome, StreamAdmissionOutcome.isolated);
      expect(blocked.exactInheritance, isFalse);
      expect(blocked.inheritProgress, isFalse);
      expect(blocked.retainTracker, isFalse);
      expect(blocked.inheritOffset, isFalse);
    }

    final revokedReference = stream(
      id: 'revoked',
      asset: 'asset-r1',
      revoked: true,
    );
    final fresh = policy.decide(target: clean, reference: revokedReference);
    expect(fresh.admitted, isTrue);
    expect(fresh.outcome, StreamAdmissionOutcome.zeroStart);
    expect(fresh.reason, StreamAdmissionReason.referenceIsolated);
    expect(fresh.exactInheritance, isFalse);
    expect(fresh.retainTracker, isFalse);

    final cleanTrack = stream(
      id: 'clean2',
      asset: 'asset-r1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl',
        trackId: 't',
        trusted: true,
        trackVerified: true,
      ),
    );
    final revokedTrack = stream(
      id: 'revoked2',
      asset: 'asset-r1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl',
        trackId: 't',
        trusted: true,
        trackVerified: true,
      ),
      revoked: true,
    );
    final isolated = policy.decide(target: cleanTrack, reference: revokedTrack);
    expect(isolated.exactInheritance, isFalse);
    expect(isolated.inheritOffset, isFalse);
  });

  test('different episodes never migrate even with the same URL or key', () {
    final policy = StreamAdmissionPolicy();
    final first = stream(
      episodeKey: 's01e01',
      id: 'same-url',
      asset: 'asset-r1',
    );
    final second = stream(
      episodeKey: 's01e02',
      id: 'same-url',
      asset: 'asset-r1',
    );
    final decision = policy.decide(target: second, reference: first);
    expect(decision.admitted, isTrue);
    expect(decision.outcome, StreamAdmissionOutcome.zeroStart);
    expect(decision.reason, StreamAdmissionReason.differentEpisode);
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    expect(decision.inheritCompletion, isFalse);
    expect(decision.retainTracker, isFalse);
    expect(decision.inheritOffset, isFalse);

    final trackA = stream(
      episodeKey: 's01e01',
      id: 'u1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'x',
        trackId: 't',
        trusted: true,
        trackVerified: true,
      ),
    );
    final trackB = stream(
      episodeKey: 's01e02',
      id: 'u2',
      timeline: StreamTimelineEvidence(
        fingerprint: 'x',
        trackId: 't',
        trusted: true,
        trackVerified: true,
      ),
    );
    expect(
      policy.decide(target: trackB, reference: trackA).inheritOffset,
      isFalse,
    );
  });

  test('equal-length different cuts never inherit regardless of facts', () {
    final policy = StreamAdmissionPolicy();
    final original = stream(id: 'a', asset: 'asset-r1');
    final equalCut = stream(endpoint: 'nas', id: 'b', asset: 'asset-r2');
    final originalFacts = SourceItemFacts(
      sourceKey: original.sourceKey,
      availability: SourceItemAvailability.available,
      fileSizeBytes: 734003200,
      videoHeight: 1080,
      bitrateBps: 8000000,
      resolutionHint: '1080p',
    );
    final equalCutFacts = SourceItemFacts(
      sourceKey: equalCut.sourceKey,
      availability: SourceItemAvailability.available,
      fileSizeBytes: 734003200,
      videoHeight: 1080,
      bitrateBps: 8000000,
      resolutionHint: '1080p',
    );
    expect(equalCutFacts.fileSizeBytes, originalFacts.fileSizeBytes);
    expect(equalCutFacts.resolutionHint, originalFacts.resolutionHint);
    expect(equalCutFacts.bitrateBps, originalFacts.bitrateBps);
    final decision = policy.decide(target: equalCut, reference: original);
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    expect(decision.retainTracker, isFalse);
  });

  test('source selection drops a stream identity bound to another episode', () {
    final first = episode('s01e01');
    final second = episode('s01e02');
    final item = SourceItemRef(
      endpointId: 'disk',
      providerItemId: 'shared-url',
      locator: 'media.example/shared',
      kind: MediaSourceKind.localFile,
      seriesCanonicalId: 'orbit',
      episodeKey: 's01e01',
    );
    final policy = SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const []),
      streamIdentities: {
        item.key: StreamIdentity(
          episode: second,
          sourceKey: item.key,
          assetRevision: 'asset-r1',
        ),
      },
    );
    expect(policy.candidates(first, [item]), isEmpty);
  });

  test(
    'incomplete timeline evidence and mismatched identities are rejected',
    () {
      expect(
        () => StreamTimelineEvidence(fingerprint: ' ', trackId: 't'),
        throwsArgumentError,
      );
      expect(
        () => StreamTimelineEvidence(fingerprint: 'f', trackId: ''),
        throwsArgumentError,
      );
      final item = SourceItemRef(
        endpointId: 'disk',
        providerItemId: 'a',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 'orbit',
        episodeKey: 's01e01',
      );
      final wrong = StreamIdentity(
        episode: episode(),
        sourceKey: sourceKey('disk', 'other'),
        assetRevision: 'asset-r1',
      );
      final policy = SourceSelectionPolicy(
        identity: IdentityResolutionEngine(const []),
        streamIdentities: {item.key: wrong},
      );
      expect(() => policy.candidates(episode(), [item]), throwsArgumentError);
    },
  );

  test('same asset cannot bypass conflicting trusted fingerprints', () {
    final policy = StreamAdmissionPolicy();
    final original = stream(
      asset: 'asset-r1',
      binding: 'bind-r1',
      part: 'part-1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-a',
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
    );
    final sameAssetConflicting = stream(
      asset: 'asset-r1',
      binding: 'bind-r1',
      part: 'part-1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-b',
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
    );
    final decision = policy.decide(
      target: sameAssetConflicting,
      reference: original,
    );
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    expect(decision.inheritCompletion, isFalse);
    expect(decision.retainTracker, isFalse);
    expect(decision.inheritOffset, isFalse);

    final differentSourceConflict = stream(
      endpoint: 'nas',
      id: 'b',
      asset: 'asset-r2',
      binding: 'bind-r1',
      part: 'part-1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-b',
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
    );
    final freshConflict = policy.decide(
      target: differentSourceConflict,
      reference: original,
      explicitNearbyAttempt: true,
    );
    expect(freshConflict.exactInheritance, isFalse);
    expect(freshConflict.explicitNearbyAllowed, isFalse);
    expect(freshConflict.outcome, isNot(StreamAdmissionOutcome.explicitNearby));
    expect(freshConflict.inheritOffset, isFalse);
  });

  test('same timeline cannot bypass same-source binding revision change', () {
    final policy = StreamAdmissionPolicy();
    final original = stream(
      asset: 'asset-r1',
      binding: 'bind-r1',
      part: 'part-1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
    );
    final rebound = stream(
      asset: 'asset-r1',
      binding: 'bind-r2',
      part: 'part-1',
      timeline: StreamTimelineEvidence(
        fingerprint: 'tl-1',
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
    );
    final decision = policy.decide(target: rebound, reference: original);
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    expect(decision.retainTracker, isFalse);
    expect(decision.inheritOffset, isFalse);

    final noNearby = policy.decide(
      target: rebound,
      reference: original,
      explicitNearbyAttempt: true,
    );
    expect(noNearby.explicitNearbyAllowed, isFalse);
    expect(noNearby.outcome, isNot(StreamAdmissionOutcome.explicitNearby));
    expect(noNearby.inheritOffset, isFalse);

    final reboundOtherAsset = stream(
      asset: 'asset-r2',
      binding: 'bind-r2',
      part: 'part-1',
    );
    final changedNearby = policy.decide(
      target: reboundOtherAsset,
      reference: original,
      explicitNearbyAttempt: true,
    );
    expect(changedNearby.explicitNearbyAllowed, isFalse);
    expect(changedNearby.outcome, isNot(StreamAdmissionOutcome.explicitNearby));
    expect(changedNearby.inheritOffset, isFalse);
  });

  test('tracker keeps timing only for an admitted same-version switch', () {
    final episodeKey = episode();
    final a = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('disk', 'a'),
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
    );
    final sameVersion = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('disk', 'a'),
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
    );
    final crossSourceSameRevision = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('nas', 'b'),
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
    );
    final otherCut = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('nas', 'c'),
      assetRevision: 'asset-r2',
      bindingRevision: 'bind-r1',
    );
    final tracker = EffectiveWatchTracker(episodeKey, stream: a);
    PlaybackState state(int ms) => PlaybackState(
      status: PlaybackStatus.playing,
      position: Duration(milliseconds: ms),
      duration: const Duration(minutes: 30),
    );
    tracker.sample(elapsedMs: 0, state: state(0));
    tracker.sample(elapsedMs: 15000, state: state(15000));
    expect(tracker.watchedMs, 15000);

    final retained = tracker.switchStream(sameVersion);
    expect(retained.outcome, StreamAdmissionOutcome.exactInheritance);
    expect(retained.retainTracker, isTrue);
    expect(tracker.streamIdentity, sameVersion);
    expect(tracker.watchedMs, 15000);

    final crossSourceReset = tracker.switchStream(crossSourceSameRevision);
    expect(crossSourceReset.exactInheritance, isFalse);
    expect(crossSourceReset.retainTracker, isFalse);
    expect(tracker.streamIdentity, crossSourceSameRevision);
    expect(tracker.watchedMs, 0);

    tracker.sample(elapsedMs: 20000, state: state(35000));
    tracker.sample(elapsedMs: 35000, state: state(50000));
    expect(tracker.watchedMs, 15000);
    final reset = tracker.switchStream(otherCut);
    expect(reset.outcome, StreamAdmissionOutcome.zeroStart);
    expect(reset.retainTracker, isFalse);
    expect(reset.inheritProgress, isFalse);
    expect(tracker.streamIdentity, otherCut);
    expect(tracker.watchedMs, 0);

    final revoked = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('nas', 'd'),
      assetRevision: 'asset-r2',
      bindingRevision: 'bind-r1',
      revoked: true,
    );
    final denied = tracker.switchStream(revoked);
    expect(denied.admitted, isFalse);
    expect(denied.isolated, isTrue);
    expect(tracker.streamIdentity, otherCut);
    expect(tracker.watchedMs, 0);
    expect(
      () => tracker.switchStream(
        StreamIdentity(
          episode: episode('s01e02'),
          sourceKey: sourceKey('nas', 'e'),
          assetRevision: 'asset-r2',
        ),
      ),
      throwsStateError,
    );
  });

  test('tracker with stream identity rejects identity-less switchSource', () {
    final episodeKey = episode();
    final streamed = StreamIdentity(
      episode: episodeKey,
      sourceKey: sourceKey('disk', 'a'),
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
    );
    final tracker = EffectiveWatchTracker(episodeKey, stream: streamed);
    tracker.sample(
      elapsedMs: 0,
      state: const PlaybackState(status: PlaybackStatus.playing),
    );
    tracker.sample(
      elapsedMs: 15000,
      state: PlaybackState(
        status: PlaybackStatus.playing,
        position: const Duration(milliseconds: 15000),
        duration: const Duration(minutes: 30),
      ),
    );
    expect(tracker.watchedMs, 15000);
    expect(() => tracker.switchSource(episodeKey), throwsStateError);
    expect(tracker.watchedMs, 15000);
    expect(tracker.streamIdentity, streamed);

    final switched = EffectiveWatchTracker(episodeKey);
    switched.switchStream(streamed);
    expect(() => switched.switchSource(episodeKey), throwsStateError);
  });

  test('legacy tracker switch keeps same-episode retention', () {
    final episodeKey = episode();
    final tracker = EffectiveWatchTracker(episodeKey);
    tracker.sample(
      elapsedMs: 0,
      state: const PlaybackState(status: PlaybackStatus.playing),
    );
    tracker.sample(
      elapsedMs: 15000,
      state: PlaybackState(
        status: PlaybackStatus.playing,
        position: const Duration(milliseconds: 15000),
        duration: const Duration(minutes: 30),
      ),
    );
    expect(tracker.watchedMs, 15000);
    tracker.switchSource(episodeKey);
    expect(tracker.watchedMs, 15000);
    expect(
      () => tracker.switchSource(LogicalEpisodeKey('orbit', 's02e01')),
      throwsStateError,
    );
  });
}
