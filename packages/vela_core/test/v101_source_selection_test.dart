import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  SourceItemRef item(
    String id,
    String name, {
    bool local = true,
    String ep = 's01e02',
  }) => SourceItemRef(
    endpointId: id,
    providerItemId: name,
    locator: name,
    kind: local ? MediaSourceKind.localFile : MediaSourceKind.privateCloud,
    seriesCanonicalId: 'orbit',
    episodeKey: ep,
  );
  final previous = item('disk', '[Luna] Orbit - 01 [WEB-DL].mkv', ep: 's01e01');
  final low = item('disk', '[Solar] Orbit - 02 [BD].mkv');
  final same = item('disk', '[Luna] Orbit - 02 [WEB-DL].mkv');
  final remote = item('nas', 'Orbit - 02 [BD][HEVC][HDR].mkv', local: false);
  final other = item('nas2', 'Orbit - 02 [2160p].mkv', local: false);
  test('1200 policies share frozen facts only within a projection', () async {
    final engine = IdentityResolutionEngine([]);
    final facts = {low.key: SourceItemFacts(sourceKey: low.key)};
    SourceSelectionPolicy policy() =>
        SourceSelectionPolicy(identity: engine, facts: facts);
    final first = await SourceSelectionPolicy.withSharedFacts(() async {
      final snapshot = policy().facts;
      await Future<void>.value();
      for (var i = 1; i < 1200; i++) {
        expect(identical(policy().facts, snapshot), isTrue);
      }
      return snapshot;
    });
    facts.clear();
    expect(first, hasLength(1));
    expect(first.clear, throwsUnsupportedError);
    expect(policy().facts, isEmpty);
    expect(await SourceSelectionPolicy.withSharedFacts(() async => policy().facts), isEmpty);
  });

  List<SourceItemRef> choose({
    bool quality = false,
    SourceItemRef? manual,
    SourceItemRef? last,
    SourceItemRef? prev,
    bool failed = false,
    bool down = false,
    bool transcode = false,
  }) {
    return SourceSelectionPolicy(
      identity: IdentityResolutionEngine([]),
      manualSource: manual?.key,
      lastSource: last?.key,
      previousSource: prev,
      preferQuality: quality,
      failed: {if (failed) remote.key},
      facts: {
        low.key: SourceItemFacts(sourceKey: low.key, videoHeight: 720),
        same.key: SourceItemFacts(sourceKey: same.key, resolutionHint: '1080p'),
        remote.key: SourceItemFacts(
          sourceKey: remote.key,
          videoHeight: 2160,
          bitrateBps: 18000000,
          directPlay: !transcode,
          availability: down
              ? SourceItemAvailability.offline
              : SourceItemAvailability.available,
        ),
      },
    ).candidates(LogicalEpisodeKey('orbit', 's01e02'), [
      low,
      same,
      previous,
      remote,
      other,
      remote,
    ]);
  }

  test('manual and available recent edition take precedence, previous episode matches group', () {
    expect(choose(), [low, same, remote, other]);
    expect(choose(prev: previous), [same, low, remote, other]);
    expect(choose(last: remote, prev: previous).first, remote);
    expect(choose(manual: low, last: remote, quality: true).first, low);
    expect(choose(last: other).first, low);
  });
  test(
    'quality is opt-in, reliable versions only, explicit failures never win',
    () {
      expect(choose(quality: true, last: low), [remote, same, low, other]);
      expect(choose(quality: true, manual: remote, failed: true), [
        same,
        low,
        other,
      ]);
      expect(choose(last: remote, down: true), [low, same, other]);
      expect(choose(manual: remote, transcode: true), [low, same, other]);
    },
  );

  test('late arrival and reordering never displace manual selection', () {
    final episode = LogicalEpisodeKey('orbit', 's01e02');
    final manual = item('disk', '[Luna] Orbit - 02 [WEB-DL].mkv');
    final late = item(
      'nas',
      '[Solar] Orbit - 02 [BD][2160p].mkv',
      local: false,
    );
    StreamIdentity id(SourceItemRef source) => StreamIdentity(
      episode: episode,
      sourceKey: source.key,
      assetRevision: 'asset-r1',
      bindingRevision: 'bind-r1',
    );
    SourceSelectionPolicy policy({bool failedLate = false}) =>
        SourceSelectionPolicy(
          identity: IdentityResolutionEngine([]),
          manualSource: manual.key,
          preferQuality: true,
          failed: {if (failedLate) late.key},
          streamIdentities: {manual.key: id(manual), late.key: id(late)},
          referenceStream: id(manual),
          facts: {
            late.key: SourceItemFacts(
              sourceKey: late.key,
              availability: SourceItemAvailability.available,
              videoHeight: 2160,
              bitrateBps: 18000000,
            ),
          },
        );
    expect(policy().candidates(episode, [manual, late]).first.key, manual.key);
    expect(policy().candidates(episode, [late, manual]).first.key, manual.key);
    expect(
      policy(failedLate: true)
          .candidates(episode, [late, manual])
          .map((s) => s.key),
      [manual.key],
    );
  });

  test('trusted same-timeline failover is preferred and revoked bindings are isolated', () {
    final episode = LogicalEpisodeKey('orbit', 's01e02');
    final failed = item('nas', 'Orbit - 02 [r1-a].mkv', local: false);
    final sameVersion = item('nas2', 'Orbit - 02 [r1-b].mkv', local: false);
    final otherCut = item('nas3', 'Orbit - 02 [r2].mkv', local: false);
    final revoked = item('nas4', 'Orbit - 02 [bad].mkv', local: false);
    StreamIdentity id(
      SourceItemRef source,
      String asset, {
      String fingerprint = 'tl-1',
      bool revoked = false,
    }) => StreamIdentity(
      episode: episode,
      sourceKey: source.key,
      assetRevision: asset,
      bindingRevision: 'bind-r1',
      timeline: StreamTimelineEvidence(
        fingerprint: fingerprint,
        trackId: 'track-1',
        trusted: true,
        trackVerified: true,
      ),
      revoked: revoked,
    );
    final policy = SourceSelectionPolicy(
      identity: IdentityResolutionEngine([]),
      lastSource: failed.key,
      failed: {failed.key},
      streamIdentities: {
        failed.key: id(failed, 'asset-r1'),
        sameVersion.key: id(sameVersion, 'asset-r1'),
        otherCut.key: id(otherCut, 'asset-r2', fingerprint: 'tl-2'),
        revoked.key: id(revoked, 'asset-r1', revoked: true),
      },
      facts: {
        for (final source in [failed, sameVersion, otherCut, revoked])
          source.key: SourceItemFacts(
            sourceKey: source.key,
            availability: SourceItemAvailability.available,
          ),
      },
    );
    expect(
      policy
          .candidates(episode, [otherCut, revoked, sameVersion, failed])
          .map((s) => s.key),
      [sameVersion.key, otherCut.key],
    );
    expect(
      policy.candidates(episode, [sameVersion, otherCut]).map((s) => s.key),
      [sameVersion.key, otherCut.key],
    );
  });
}
