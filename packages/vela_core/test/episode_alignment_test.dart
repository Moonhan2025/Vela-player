import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

CatalogEpisode row(int id, num sort, {int kind = 0}) =>
    (externalEpisodeId: id, rawSort: sort, kind: kind);
LocalEpisode<String> local(
  int number, {
  int? season = 2,
  bool special = false,
}) => (
  episodeKey: 's$season-$number',
  seasonNumber: season,
  episodeNumber: number,
  isSpecial: special,
);

void main() {
  final rows = [for (var n = 29; n <= 38; n++) row(n, n)];
  EpisodeAlignment align(
    Iterable<CatalogEpisode> catalog, {
    int? season = 2,
    bool complete = true,
  }) => EpisodeAlignment(
    catalog: catalog,
    isCatalogComplete: complete,
    targetSeasonNumber: season,
  );

  test('mixed seasons exclude unseasoned files and extras from S1', () {
    final result = align([row(7, 7), row(8, 8)], season: 1).match<String>([
      local(8, season: 1), local(7), local(7, season: null),
      local(9, season: null, special: true), local(9, season: 1),
    ]);
    expect(result.byEpisodeKey, {'s1-8': 8});
    expect(result.extras, ['s1-9']);
  });

  test('complete offset maps all ten, sparse and absolute files both ways', () {
    final alignment = align(rows.reversed);
    expect(alignment.catalogComplete, isTrue);
    for (final numbers in [
      [for (var n = 1; n <= 10; n++) n],
      [2, 4, 9],
      [30, 32, 37],
    ]) {
      final result = alignment.match<String>(numbers.map((n) => local(n)));
      expect(result.extras, isEmpty);
      for (final n in numbers) {
        final id = n > 10 ? n : n + 28;
        expect(result.byExternalId[id], ['s2-$n']);
        expect(result.byEpisodeKey['s2-$n'], id);
        expect(alignment.seasonEpisodeNumbers[id], id - 28);
      }
    }
  });

  test(
    'no guessed offsets for incomplete, duplicate or invalid regular rows',
    () {
      for (final alignment in [
        align(rows, complete: false),
        align([row(1, 29), row(2, 31)]),
        align([row(1, 29), row(1, 30)]),
        align([row(1, 29), row(2, 29)]),
        for (final extra in [row(100, 0), row(100, 29.5), row(100, double.nan)])
          align([...rows, extra]),
      ]) {
        expect(alignment.catalogComplete, isFalse);
        expect(alignment.seasonEpisodeNumbers, isEmpty);
        expect(alignment.match<String>([local(2)]).byEpisodeKey, isEmpty);
      }
    },
  );

  test('SP, OP and ED do not participate in regular catalogue validation', () {
    final alignment = align([
      row(29, 29, kind: 1),
      ...rows,
      row(101, 0, kind: 2),
      row(102, 1.5, kind: 3),
    ]);
    expect(alignment.catalogComplete, isTrue);
    expect(alignment.match<String>([local(1)]).byEpisodeKey, {'s2-1': 29});
  });

  test('only a sole default regular season can follow a later binding', () {
    for (final season in [2, 3]) {
      final alignment = align(rows, season: season);
      final first = local(1, season: 1);
      expect(
        alignment.match<String>([first, local(2, special: true)]).byEpisodeKey,
        {'s1-1': 29},
      );
      expect(
        alignment.match<String>([first, local(2, season: season)]).byEpisodeKey,
        {'s$season-2': 30},
      );
    }
  });

  test('11..22 uses relative numbering only with unambiguous evidence', () {
    final alignment = align([for (var n = 22; n >= 11; n--) row(100 + n, n)]);
    Map<String, int> match(List<int> numbers) =>
        alignment.match<String>(numbers.map((n) => local(n))).byEpisodeKey;
    expect(match([1, 11, 12]), {'s2-1': 111, 's2-11': 121, 's2-12': 122});
    expect(match([11, 12]), {'s2-11': 111, 's2-12': 112});
    expect(match([1, 11, 22]), {'s2-11': 111, 's2-22': 122});
  });

  test('disjoint numbering permits two files for the same episode', () {
    final result = align(rows).match<String>([local(1), local(29)]);
    expect(result.byEpisodeKey, {'s2-1': 29, 's2-29': 29});
    expect(result.byExternalId[29], ['s2-1', 's2-29']);
    expect(result.extras, isEmpty);
  });

  test('unknown season and local specials do not establish offsets', () {
    expect(
      align(rows, season: null).match<String>([local(1)]).byEpisodeKey,
      isEmpty,
    );
    expect(
      align(rows).match<String>([local(29, special: true)]).byEpisodeKey,
      isEmpty,
    );
  });

  test('explicit S1 rejects S2 even as extra, unknown season rejects ambiguous numbers', () {
    final catalog = [row(7, 7), row(8, 8)];
    final files = [local(7), local(8), local(8, season: 1)];
    final s1 = align(catalog, season: 1).match<String>(files);
    expect(s1.byEpisodeKey, {'s1-8': 8});
    expect(s1.extras, isEmpty);
    final unknown = align(catalog, season: null).match<String>(files);
    expect(unknown.byEpisodeKey, isEmpty);
    expect(unknown.extras, hasLength(3));
    expect(
      align(
        catalog,
        season: 1,
      ).match<String>([local(7, season: null)]).byEpisodeKey,
      {'snull-7': 7},
    );
  });
}
