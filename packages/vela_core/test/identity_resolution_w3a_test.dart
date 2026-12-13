import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

final now = DateTime.utc(2026, 12, 13);
const hash = '0123456789abcdef0123456789abcdef';

SourceItemRef item(String endpoint, {String? base, String? locator}) =>
    SourceItemRef(
      endpointId: endpoint,
      providerItemId: 'same-id',
      kind: MediaSourceKind.privateCloud,
      locator: locator,
      seriesCanonicalId: base,
    );

IdentityEvidence evidence(
  String endpoint, {
  String id = 'original',
  String? digest = hash,
  String? scope = 'orbit-s1',
  int? subject = 42,
  int? number = 1,
  int? season,
  String title = 'Orbit',
  bool special = false,
}) => IdentityEvidence(
  evidenceId: 'scan-$endpoint',
  sourceKey: item(endpoint).key,
  origin: 'scan',
  observedAt: now,
  seasonNumber: season,
  isSpecial: special,
  episode: MediaEpisodeIdentity(
    episodeKey: 'ep-01',
    series: MediaIdentity(
      canonicalId: id,
      title: title,
      seriesKey: scope,
      bangumiId: subject,
    ),
    episodeIndex: 1,
    episodeNumber: number,
    partialFileHash16Mb: digest,
  ),
);

IdentityOverride merge(String from, String to, int sequence) => IdentityOverride(
  overrideId: 'merge-$sequence',
  sequence: sequence,
  kind: IdentityOverrideKind.merge,
  fromSeriesId: from,
  toSeriesId: to,
  createdAt: now,
);

void main() {
  final split = IdentityOverride(
    overrideId: 'split',
    sequence: 2,
    kind: IdentityOverrideKind.split,
    sourceKey: item('nas').key,
    fromSeriesId: 'original',
    toSeriesId: 'independent',
    createdAt: now,
  );

  test('split survives URL drift and a repeated hash, title and subject', () {
    final engine = IdentityResolutionEngine([split]);
    for (final endpoint in ['nas', 'other']) {
      expect(engine.resolve(
        item(endpoint, locator: 'https://example.org/new'),
        observation: evidence(endpoint),
        candidates: [evidence('disk')],
      ), endpoint == 'nas' ? 'independent' : 'original');
    }
  });

  test('split wins even when rescan is ambiguous or has no evidence', () {
    final engine = IdentityResolutionEngine([split]);
    expect(engine.resolve(
      item('nas'),
      observation: evidence('nas'),
      candidates: [evidence('disk'), evidence('cloud', id: 'second')],
    ), 'independent');
    expect(engine.resolve(item('nas')), 'independent');
  });

  test('merge redirects every attached source and undo restores exact owners', () {
    final first = merge('secondary', 'primary', 1);
    final second = merge('child', 'secondary', 2);
    final items = [
      item('a', base: 'primary'),
      item('b', base: 'secondary'),
      item('c', base: 'secondary'),
      item('d', base: 'child'),
      item('e', base: 'unrelated'),
    ];
    List<String?> owners(List<IdentityOverride> log) {
      final engine = IdentityResolutionEngine(log);
      return items.map((source) => engine.resolve(source)).toList();
    }
    final before = owners([]);
    expect(owners([second, first]),
        ['primary', 'primary', 'primary', 'primary', 'unrelated']);
    final undo = first.revert(now.add(const Duration(seconds: 1)));
    expect(owners([undo, second]),
        ['primary', 'secondary', 'secondary', 'secondary', 'unrelated']);
    expect(owners([undo, second.revert(now)]), before);
    expect(first.revertedAt, isNull);
    expect(undo.revert(now), same(undo));
    expect(undo.overrideId, first.overrideId);
    expect(undo.revertedAt, isNotNull);
    expect(() => first.revert(now.subtract(const Duration(days: 1))),
        throwsArgumentError);
  });

  test('merged series rescans redirect, then split and revert independently', () {
    final decision = merge('original', 'primary', 1);
    String? rescan(List<IdentityOverride> log) =>
        IdentityResolutionEngine(log).resolve(
          item('nas'),
          observation: evidence('nas'),
          candidates: [evidence('disk')],
        );
    expect(rescan([decision]), 'primary');
    expect(rescan([split, decision]), 'independent');
    expect(rescan([split, decision.revert(now)]), 'independent');
    expect(rescan([decision, split.revert(now)]), 'primary');
    expect(rescan([decision.revert(now), split.revert(now)]), 'original');
  });

  test('stable journal sequence breaks clock ties and prior splits reappear', () {
    final latest = IdentityOverride(
      overrideId: 'latest',
      sequence: 3,
      kind: IdentityOverrideKind.split,
      fromSeriesId: 'independent',
      toSeriesId: 'another',
      sourceKey: item('nas').key,
      createdAt: now,
    );
    final nas = item('nas', base: 'original');
    expect(IdentityResolutionEngine([latest, split]).resolve(nas), 'another');
    expect(IdentityResolutionEngine([latest.revert(now), split]).resolve(nas),
        'independent');
    expect(IdentityResolutionEngine([latest, split]).resolve(
      item('other', base: 'original'),
    ), 'original');
  });

  test('invalid journal cannot loop or silently change target', () {
    expect(() => merge('a', 'a', 1), throwsArgumentError);
    expect(() => IdentityResolutionEngine([split, split]), throwsArgumentError);
    expect(() => IdentityResolutionEngine([split, merge('a', 'b', 2)]),
        throwsArgumentError);
    expect(() => IdentityResolutionEngine([
      merge('a', 'b', 1), merge('b', 'c', 2), merge('c', 'a', 3),
    ]), throwsArgumentError);
    expect(() => IdentityOverride(
      overrideId: 'missing-key',
      sequence: 1,
      kind: IdentityOverrideKind.split,
      fromSeriesId: 'a',
      toSeriesId: 'b',
      createdAt: now,
    ), throwsArgumentError);
  });

  test('canonical identity outlives renaming, source migration and URL drift', () {
    final ids = {'tmdb': '42'};
    final original = LibrarySeriesRecord(
      canonicalId: 'stable',
      displayTitle: 'Orbit',
      originalTitle: 'Original',
      createdAt: now,
      updatedAt: now,
      externalIds: ids,
    );
    ids.clear();
    final renamed = original.renamed('New', now.add(const Duration(days: 1)));
    expect(renamed.canonicalId, 'stable');
    expect(renamed.displayTitle, 'New');
    expect(renamed.externalIds, {'tmdb': '42'});
    expect(renamed.externalIds.clear, throwsUnsupportedError);
    expect(original.displayTitle, 'Orbit');
    final engine = IdentityResolutionEngine([]);
    for (final ref in [
      item('old', base: original.canonicalId, locator: 'https://example.org/a'),
      item('old', base: renamed.canonicalId, locator: 'https://example.org/b'),
      item('new', base: renamed.canonicalId),
    ]) {
      expect(engine.resolve(ref, observation: evidence(ref.endpointId),
          candidates: [evidence('other')]), 'stable');
    }
    expect(engine.resolve(item('new'), observation: evidence('new'),
        candidates: [evidence('old', id: renamed.canonicalId)]), 'stable');
  });

  test('preserves exact tiers and refuses title-only, guesses or ambiguity', () {
    final engine = IdentityResolutionEngine([]);
    String? match(IdentityEvidence query, List<IdentityEvidence> rows) =>
        engine.resolve(item('nas'), observation: query, candidates: rows);
    final disk = evidence('disk');
    expect(match(evidence('nas', digest: hash.toUpperCase()), [disk]), 'original');
    expect(match(evidence('nas', digest: null), [disk]), 'original');
    expect(match(evidence('nas', digest: null, subject: null), [disk]), 'original');
    expect(match(evidence('nas', digest: null, subject: null,
        scope: 'ＯＲＢＩＴ-Ｓ１'), [disk]), 'original');
    expect(match(evidence('nas', digest: null, subject: null, scope: null),
        [disk]), isNull);
    expect(match(evidence('nas', digest: null, number: null), [disk]), isNull);
    expect(match(evidence('nas'), [disk, evidence('two', id: 'other')]), isNull);
    expect(match(evidence('nas'), [disk, disk]), isNull);
    expect(match(evidence('nas', digest: null, subject: null),
        [disk, evidence('two', subject: 43, number: 2)]), isNull);
    expect(() => match(evidence('other'), [disk]), throwsArgumentError);
  });

  test('even identical hashes cannot override seasons, SPs or contrary IDs', () {
    final engine = IdentityResolutionEngine([]);
    for (final conflict in [
      evidence('nas', subject: 43),
      evidence('nas', number: 2),
      evidence('nas', scope: 'orbit-s2'),
      evidence('nas', season: 2),
      evidence('nas', title: 'Orbit [S02E01].mkv'),
      evidence('nas', title: 'Orbit [SP01].mkv'),
      evidence('nas', special: true),
    ]) {
      expect(engine.resolve(item('nas'), observation: conflict,
          candidates: [evidence('disk', season: 1)]), isNull);
    }
    expect(engine.resolve(item('nas'), observation: evidence('nas'),
        candidates: [evidence('disk', special: true)]), isNull);
  });
}
