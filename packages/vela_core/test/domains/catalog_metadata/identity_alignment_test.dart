import 'package:test/test.dart';
import 'package:vela_core/src/media/identity/alignment/alignment.dart';
import 'package:vela_core/src/media/identity/model.dart';
import 'package:vela_core/vela_core.dart'
    show CatalogEpisode, projectRegularChapters;

Subject _season(
  int n, {
  int? count,
  int? cour,
  String series = 'a',
  Kind kind = Kind.regular,
  bool trusted = true,
  bool complete = true,
  bool stale = false,
  List<Chapter> chapters = const [],
  Map<int, num> anchors = const {},
}) => Subject(
  id: '$series-$n',
  series: series,
  title: 'A',
  season: n,
  count: count,
  cour: cour,
  kind: kind,
  trusted: trusted,
  complete: complete,
  stale: stale,
  chapters: chapters,
  anchors: anchors,
);

Parsed _input(
  List<num> episodes, {
  int? season,
  int? cour,
  Kind kind = Kind.regular,
  Numbering numbering = Numbering.local,
}) => Parsed(
  raw: 'A',
  title: 'A',
  episodes: episodes,
  season: season,
  cour: cour,
  kind: kind,
  numbering: numbering,
);

void main() {
  final first = _season(1, count: 28);
  final second = _season(2, count: 10);
  final graph = SeasonGraph([first, second]);
  final empty = Query('A');
  final either = _input([29], numbering: Numbering.either);
  test(
    'regular projection requires a complete, gapless, single platform proof',
    () {
      CatalogEpisode row(int id, num sort, [int kind = 0]) =>
          (externalEpisodeId: id, rawSort: sort, kind: kind);
      List<Chapter> project(
        List<CatalogEpisode> rows, {
        bool complete = true,
        bool absolute = true,
        String platform = 'p',
      }) => projectRegularChapters(
        rows,
        platform: platform,
        complete: complete,
        absolute: absolute,
      );
      final rows = [row(5, 30), row(8, 29)];
      final result = project(rows);
      expect(result.map((e) => e.number), [1, 2]);
      expect(result.first.absolute, 29);
      expect(result.first.ids, {'p': '8'});
      expect(result.first.numbers, {'p': 29});
      expect(() => result.clear(), throwsUnsupportedError);
      expect(() => result.first.ids.clear(), throwsUnsupportedError);
      expect(project([row(5, 1)], absolute: false).single.absolute, isNull);
      expect(() => project(rows, absolute: false), throwsFormatException);
      expect(() => project(rows, complete: false), throwsFormatException);
      expect(() => project(rows, platform: ' '), throwsFormatException);
      for (final input in <List<CatalogEpisode>>[
        [],
        [row(1, 1), row(1, 2)],
        [row(1, 1), row(2, 1)],
        [row(1, 1), row(2, 3)],
        [row(1, 1, 1)],
        [row(0, 1)],
        [row(1, 0)],
        [row(1, 1.5)],
        [row(1, double.nan)],
      ]) {
        expect(() => project(input), throwsFormatException, reason: '$input');
      }
    },
  );
  test('reverse lookup uses only verified offsets and declared pairs', () {
    expect(graph.absoluteFor(second, 1), 29);
    expect(graph.absoluteFor(second, 11), isNull);
    final anchor = _season(2, count: 10, anchors: {29: 1});
    final anchored = SeasonGraph([anchor]);
    expect(anchored.absoluteFor(anchor, 1), 29);
    expect(anchored.absoluteFor(anchor, 2), isNull);
    final sparse = _season(
      2,
      chapters: [Chapter('x', 1, absolute: 29), Chapter('y', 3)],
    );
    expect(SeasonGraph([sparse]).absoluteFor(sparse, 1), 29);
    for (final node in [
      _season(2, count: 10, anchors: {29: 1}, trusted: false),
      _season(2, count: 10, anchors: {29: 1}, complete: false),
      _season(2, count: 10, anchors: {29: 1}, stale: true),
      _season(2, count: 10, anchors: {29: 1, 30: 1}),
    ]) {
      expect(SeasonGraph([node]).absoluteFor(node, 1), isNull);
    }
  });
  test('S2E29 is never silently converted to absolute', () {
    final local = graph.align(second, _input([29], season: 2), empty);
    expect(local.conflicts, isNotEmpty);
    expect(local.local, isEmpty);
    expect(
      graph.align(second, _input([], season: 2), empty).uncertain,
      isFalse,
    );
    expect(graph.align(second, _input([], season: 2), empty).local, isEmpty);
  });
  test(
    'qualified and unqualified continuous labels require verified season edges',
    () {
      for (final label in [Numbering.either, Numbering.absolute]) {
        for (final season in [null, 2]) {
          for (var i = 1; i <= 10; i++) {
            final hit = graph.align(
              second,
              _input([28 + i], season: season, numbering: label),
              empty,
            );
            expect(hit.local, [i]);
            expect(hit.absoluteMapped, isTrue);
          }
        }
      }
      expect(
        graph
            .align(second, _input([39], numbering: Numbering.absolute), empty)
            .conflicts,
        isNotEmpty,
      );
    },
  );
  test('absent, split, stale, incomplete, untrusted, invalid and unrelated prefixes never bridge', () {
    for (final prefix in <List<Subject>>[
      [],
      [first, first],
      [_season(1, count: 28, cour: 1)],
      [_season(1, count: 28, kind: Kind.ova)],
      [_season(1, count: 28, stale: true)],
      [_season(1, count: 28, complete: false)],
      [_season(1, count: 28, trusted: false)],
      [_season(1, count: 28, series: 'b')],
      [
        _season(1, count: 28, chapters: [Chapter('x', 1)]),
      ],
      [
        _season(
          1,
          chapters: [
            for (var i = 1; i <= 28; i++) Chapter('c$i', i == 10 ? 11 : i),
          ],
        ),
      ],
      [
        _season(
          1,
          chapters: [
            for (var i = 1; i <= 28; i++) Chapter('c$i', i == 10 ? 29 : i),
          ],
        ),
      ],
    ]) {
      final result = SeasonGraph([...prefix, second])
          .align(second, either, empty);
      expect(result.local, isEmpty);
      expect(result.uncertain, isTrue);
    }
  });
  test('only exact verified manual pairs work without a prefix', () {
    final anchored = _season(2, count: 10, anchors: {29: 1});
    final one = SeasonGraph([anchored]);
    expect(one.align(anchored, either, empty).local, [1]);
    expect(
      one
          .align(anchored, _input([30], numbering: Numbering.absolute), empty)
          .local,
      isEmpty,
    );
    final wrong = _season(2, count: 10, anchors: {29: 2});
    expect(
      SeasonGraph([first, wrong]).align(wrong, either, empty).conflicts,
      isNotEmpty,
    );
  });
  test('overlapping schemes require disambiguation, never guess', () {
    final long = _season(2, count: 32);
    final overlap = SeasonGraph([first, long]);
    expect(overlap.align(long, either, empty).uncertain, isTrue);
    expect(overlap.align(long, _input([29]), empty).local, [29]);
    expect(
      overlap
          .align(long, _input([29], numbering: Numbering.absolute), empty)
          .local,
      [1],
    );
  });
  test('catalogue claims and filename must all identify one chapter', () {
    final target = _season(
      2,
      chapters: [
        for (var i = 1; i <= 3; i++)
          Chapter(
            'c$i',
            i,
            absolute: 28 + i,
            order: i,
            ids: {'p': 'p$i'},
            numbers: {'q': i + 100},
          ),
      ],
    );
    final g = SeasonGraph([target]);
    final query = Query(
      'A',
      chapterId: 'c1',
      chapterIds: {'p': 'p1'},
      numbers: {'q': 101},
      order: 1,
      absolute: 29,
    );
    expect(g.align(target, _input([]), query).local, [1]);
    expect(g.align(target, either, query).local, [1]);
    for (final q in [
      Query('A', sourceSeason: 1),
      Query('A', chapterId: 'c2'),
      Query('A', chapterId: 'c4'),
      Query('A', chapterIds: {'p': 'p2'}),
      Query('A', numbers: {'q': 102}),
      Query('A', order: 2),
      Query('A', absolute: 30),
      Query('A', chapterId: 'c1', order: 2),
    ]) {
      expect(g.align(target, _input([1]), q).conflicts, isNotEmpty);
    }
    expect(
      g.align(target, either, Query('A', numbers: {'unknown': 1})).uncertain,
      isTrue,
    );
  });
  test('title-only matching respects season, kind and cour', () {
    for (final p in [
      _input([], season: 1),
      _input([], kind: Kind.sp),
      _input([], cour: 2),
    ]) {
      expect(graph.align(second, p, empty).conflicts, isNotEmpty);
    }
  });
  test('explicit zero and half episodes are never interpolated', () {
    final sp = _season(
      1,
      kind: Kind.sp,
      chapters: [Chapter('z', 0), Chapter('h', 12.5)],
    );
    final explicit = SeasonGraph([sp]);
    for (final n in [0, 12.5]) {
      expect(explicit.align(sp, _input([n], kind: Kind.sp), empty).local, [n]);
      expect(graph.align(first, _input([n]), empty).conflicts, isNotEmpty);
    }
    expect(
      explicit.align(sp, _input([1.5], kind: Kind.sp), empty).conflicts,
      isNotEmpty,
    );
  });
  test(
    'lists do not admit missing rows, mixed numbering or reversed order',
    () {
      final gap = _season(1, chapters: [Chapter('c1', 1), Chapter('c3', 3)]);
      expect(
        SeasonGraph([gap]).align(gap, _input([1, 2, 3]), empty).conflicts,
        isNotEmpty,
      );
      expect(
        graph
            .align(second, _input([29, 30], numbering: Numbering.either), empty)
            .local,
        [1, 2],
      );
      for (final list in [
        [1, 30],
        [2, 1],
        [1, 1],
      ]) {
        expect(
          graph
              .align(second, _input(list, numbering: Numbering.either), empty)
              .local,
          isEmpty,
        );
      }
    },
  );
  test(
    'anchors never override explicit numbers, holes, order or stale data',
    () {
      for (final s in [
        _season(2, count: 10, anchors: {29: 2, 30: 1}),
        _season(2, count: 10, anchors: {29: 1, 30: 1}),
        _season(
          2,
          chapters: [Chapter('x', 1, absolute: 28), Chapter('y', 3)],
          anchors: {29: 1},
        ),
        _season(
          2,
          chapters: [Chapter('x', 1), Chapter('y', 3)],
          anchors: {29: 2},
        ),
        _season(2, count: 10, anchors: {29: 1}, stale: true),
        _season(2, count: 10, anchors: {29: 1}, complete: false),
      ]) {
        final result = SeasonGraph([s]).align(s, either, empty);
        expect(result.local, isEmpty);
        expect(result.absoluteMapped, isFalse);
      }
    },
  );
  test('unavailable or stale target blocks count-based fallback', () {
    for (final s in [
      _season(2, count: 10, trusted: false),
      _season(2, count: 10, complete: false),
      _season(2, count: 10, stale: true),
      _season(2),
    ]) {
      final result = SeasonGraph([first, s]).align(s, _input([1]), empty);
      expect(result.uncertain, isTrue);
      expect(result.local, isEmpty);
    }
  });

  test('manual and catalogue absolute pairs must be ordered together', () {
    final crossed = _season(
      2,
      chapters: [Chapter('a', 1, absolute: 31), Chapter('b', 2)],
      anchors: {30: 2},
    );
    final catalog = SeasonGraph([crossed]);
    expect(
      catalog.align(crossed, _input([2]), Query('A', absolute: 30)).conflicts,
      isNotEmpty,
    );
    expect(catalog.absoluteFor(crossed, 2), isNull);
  });
}
