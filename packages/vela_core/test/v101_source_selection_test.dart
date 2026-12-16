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
}
