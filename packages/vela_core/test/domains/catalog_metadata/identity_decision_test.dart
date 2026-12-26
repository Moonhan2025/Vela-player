import 'package:test/test.dart';
import 'package:vela_core/src/media/identity/model.dart';
import 'package:vela_core/src/media/identity/resolution/resolution.dart';
import 'package:vela_core/src/media/identity/alignment/alignment.dart';

Subject node(
  String id, {
  String series = 'A',
  int season = 1,
  int? cour,
  int? year,
  int? endYear,
  String? edition,
  int count = 12,
  bool finalSeason = false,
  bool sequel = false,
  Map<String, String> ids = const {},
  bool stale = false,
}) => Subject(
  id: id,
  series: series,
  title: 'Comet',
  season: season,
  cour: cour,
  year: year,
  endYear: endYear,
  edition: edition,
  count: count,
  trusted: true,
  complete: true,
  finalSeason: finalSeason,
  sequel: sequel,
  ids: ids,
  stale: stale,
);

Parsed claims({
  int? year,
  int? season,
  int? cour,
  String? edition,
  bool finalSeason = false,
  bool sequel = false,
  List<num> episodes = const [],
  Numbering numbering = Numbering.local,
}) => Parsed(
  raw: 'Comet',
  title: 'Comet',
  year: year,
  season: season,
  cour: cour,
  edition: edition,
  finalSeason: finalSeason,
  sequel: sequel,
  episodes: episodes,
  numbering: numbering,
);

Decision decide(List<Subject> rows, Parsed p, {Query? query}) {
  final graph = SeasonGraph(rows);
  final q = query ?? Query(p.raw);
  return const Resolver().decide(q, p, [
    for (final s in rows)
      (hit: Hit(s, exact: true), alignment: graph.align(s, p, q)),
  ]);
}

void main() {
  test('shared platform IDs cannot choose a season by capacity', () {
    const ids = {'platform': 'series'};
    final rows = [
      node('a', count: 24, ids: ids),
      node('b', season: 2, ids: ids),
    ];
    final query = Query('Comet', subjectIds: ids);
    expect(
      decide(rows, claims(episodes: [20]), query: query).verdict,
      Verdict.ambiguous,
    );
    expect(
      decide(
        rows,
        claims(episodes: [20], season: 1),
        query: query,
      ).binding!.subject.id,
      'a',
    );
    expect(
      decide(
        [rows.first, node('b', season: 2)],
        claims(),
        query: query,
      ).binding!.subject.id,
      'a',
    );
  });

  test('precise unique title permits subject only, no invented chapter', () {
    final decision = decide([node('a')], claims());
    expect(decision.binding!.local, isEmpty);
    expect(decision.verdict, Verdict.confirmed);
    expect(decision.corrections, isEmpty);
  });

  test('verified alias, fallback suggestions and stable ID without title', () {
    final s = node('a');
    Decision resolve(Hit hit, {Query? q}) => const Resolver().decide(
      q ?? Query('title'),
      claims(),
      [(hit: hit, alignment: Alignment())],
    );
    expect(
      resolve(Hit(s, exact: true, alias: true)).binding!.reasons,
      contains('verified alias'),
    );
    for (final (score, result) in [
      (0.99, Verdict.suggested),
      (0.79, Verdict.insufficientEvidence),
    ]) {
      final d = resolve(Hit(s, exact: false, similarity: score));
      expect(d.verdict, result);
      expect(d.binding, isNull);
      expect(d.corrections, isNotEmpty);
    }
    expect(
      resolve(
        Hit(s, exact: false, similarity: 0),
        q: Query('', subjectId: 'a'),
      ).binding!.subject,
      s,
    );
    expect(
      const Resolver().decide(Query(''), claims(), []).verdict,
      Verdict.insufficientEvidence,
    );
  });

  test('episode capacity never selects season, version or cour', () {
    for (final rows in [
      [node('a', count: 24), node('b', season: 2)],
      [node('a', count: 24, edition: 'original'), node('b', edition: 'new')],
      [node('a', count: 24, cour: 1), node('b', cour: 2)],
      [node('a', count: 24), node('b', series: 'B')],
    ]) {
      final d = decide(rows, claims(episodes: [17]));
      expect(d.verdict, Verdict.ambiguous);
      expect(d.binding, isNull);
    }
    expect(decide([node('b', season: 2)], claims()).binding, isNull);
    expect(decide([node('b', cour: 2)], claims(season: 1)).binding, isNull);
    expect(
      decide(
        [node('b', season: 2)],
        claims(),
        query: Query('', sourceSeason: 2),
      ).binding!.subject.id,
      'b',
    );
    expect(
      decide([node('b', cour: 2)], claims(cour: 2)).binding!.subject.id,
      'b',
    );
  });

  test('continuous absolute maps are valid only within the same series', () {
    final rows = [node('a'), node('b', season: 2)];
    final p = claims(episodes: [13, 14], numbering: Numbering.either);
    expect(decide(rows, p).binding!.local, [1, 2]);
    expect(decide([...rows, node('c', series: 'B')], p).binding, isNull);
    expect(
      decide(
        rows,
        claims(episodes: [13, 27], numbering: Numbering.either),
      ).binding,
      isNull,
    );
    expect(
      decide(rows, claims(episodes: [1], numbering: Numbering.either)).binding,
      isNull,
    );
  });

  test('tag claims constrain editions, sequels, finales and actual airing interval', () {
    final rows = [
      node('x', year: 1994, edition: 'original'),
      node(
        'y',
        year: 2024,
        endYear: 2025,
        edition: 'remake',
        season: 2,
        sequel: true,
        finalSeason: true,
      ),
    ];
    for (final p in [
      claims(year: 2024),
      claims(year: 2025),
      claims(sequel: true),
      claims(finalSeason: true),
    ]) {
      expect(decide(rows, p).binding!.subject.id, 'y');
    }
    expect(decide(rows, claims(edition: 'original')).binding!.subject.id, 'x');
    expect(decide(rows, claims(year: 2026)).verdict, Verdict.rejected);
    expect(
      decide(rows, claims(year: 2025, edition: 'original')).verdict,
      Verdict.rejected,
    );
    expect(
      decide([node('a')], claims(year: 2025)).verdict,
      Verdict.insufficientEvidence,
    );
    expect(decide([node('a', stale: true)], claims()).binding, isNull);
  });

  test(
    'strong conflicts aggregate even with manual, ID and folder agreement',
    () {
      final s = node(
        'a',
        year: 2010,
        edition: 'original',
        ids: {'provider': '7'},
      );
      final result = decide(
        [s],
        claims(
          year: 2011,
          edition: 'new',
          season: 2,
          finalSeason: true,
          sequel: true,
        ),
        query: Query(
          'Comet',
          manualId: 'a',
          subjectId: 'a',
          subjectIds: {'provider': '8'},
          folder: 'Comet',
        ),
      );
      expect(result.verdict, Verdict.rejected);
      expect(result.ranked.single.conflicts.length, 6);
      expect(result.ranked.single.score, 0);
      expect(result.binding, isNull);
      expect(
        decide(
          [s],
          claims(),
          query: Query('', subjectIds: {'other': '7'}),
        ).binding,
        isNull,
      );
      expect(
        decide(
          [s],
          claims(),
          query: Query('', manualId: 'a', subjectId: 'b'),
        ).binding,
        isNull,
      );
      final p = Parsed(
        raw: '',
        title: 'Comet',
        conflicts: ['duplicate seasons'],
      );
      expect(decide([s], p).reasons, contains('duplicate seasons'));
    },
  );

  test('ID-only hit cannot override a different exact title, manual correction can', () {
    final a = node('a'), b = node('b', series: 'B');
    Decision resolve(Query q) => const Resolver().decide(q, claims(), [
      (hit: Hit(a, exact: true), alignment: Alignment()),
      (hit: Hit(b, exact: false, similarity: 0), alignment: Alignment()),
    ]);
    expect(resolve(Query('Comet', subjectId: 'b')).verdict, Verdict.rejected);
    expect(resolve(Query('Comet', manualId: 'b')).binding!.subject, b);
  });

  test('folder and duration may rank but never confirm namesakes', () {
    Subject withDuration(String id, int seconds) => Subject(
      id: id,
      series: id,
      title: 'Comet',
      trusted: true,
      complete: true,
      chapters: [Chapter(id, 1, durationSeconds: seconds)],
    );
    final a = withDuration('a', 1400), b = withDuration('b', 1600);
    for (final rows in [
      [a, b],
      [b, a],
    ]) {
      final p = claims(episodes: [1]);
      final d = decide(
        rows,
        p,
        query: Query('Comet', folder: 'parent/Comet', durationSeconds: 1600),
      );
      expect(d.ranked.first.subject, b);
      expect(
        d.ranked.first.reasons.where((r) => r.contains('(weak)')),
        hasLength(2),
      );
      expect(d.verdict, Verdict.ambiguous);
      expect(decide(rows, p).ranked.first.subject, a);
      expect(
        decide(
          rows,
          p,
          query: Query('', chapterId: 'a', durationSeconds: 1600),
        ).binding!.subject,
        a,
      );
    }
  });
}
