import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  final a = Subject(
    id: 'a',
    series: 'A',
    title: 'Comet',
    trusted: true,
    complete: true,
    count: 4,
  );
  final b = Subject(
    id: 'b',
    series: 'B',
    title: 'Comet',
    trusted: true,
    complete: true,
    count: 5,
  );
  final engine = IdentityEngine([a, b]);
  final first = Query('Comet E01', folder: 'Shows/Comet/');
  final next = Query('Comet E02', folder: 'shows\\comet');
  final scope = engine.scope(first);

  test('a single-use choice requires a session', () {
    expect(() => engine.resolve(first, once: a), throwsArgumentError);
  });

  test('same-version catalogue corrections retire old and buried choices', () {
    Subject make({
      bool trusted = true,
      bool complete = true,
      String alias = 'Star',
      String chapter = 'c',
      int? absolute,
      int count = 1,
    }) => Subject(
      id: 'a',
      title: 'Comet',
      series: 'A',
      trusted: trusted,
      complete: complete,
      count: count,
      aliases: [alias],
      chapters: [
        Chapter('x', 1, absolute: absolute, ids: {'p': chapter}),
      ],
    );
    final old = make();
    for (final edited in [
      make(trusted: false),
      make(complete: false),
      make(alias: 'Sky'),
      make(chapter: 'd'),
      make(absolute: 13),
      make(count: 2),
    ]) {
      final rows = [old, b];
      final m = SessionBindings()
        ..refresh(rows)
        ..bind(scope, old)
        ..bind(scope, b);
      final revision = m.revision;
      rows.first = make();
      m.refresh(rows);
      expect(m.revision, revision);
      rows.first = edited;
      m.refresh(rows);
      expect(m.revision, greaterThan(revision));
      expect(m.lookup(scope), b.id);
      m.undo(scope);
      expect(m.lookup(scope), isNull);
      expect(() => m.lookup(scope, once: old), throwsStateError);
      expect(() => m.bind(scope, old), throwsStateError);
    }
  });

  test('a mixed folder is never a scope without an identifying title', () {
    String scopeFor(String name, {String folder = 'mixed'}) =>
        engine.scope(Query(name, folder: folder));
    final memory = SessionBindings()..bind(scopeFor('E01'), a);
    expect(memory.lookup(scopeFor('E01')), 'a');
    expect(memory.lookup(scopeFor('E02')), isNull);
    expect(memory.lookup(scopeFor('E01', folder: 'other')), isNull);
    expect(() => memory.bind(scopeFor(''), a), throwsArgumentError);
  });

  test('retrieval and inheritance preserve significant title punctuation', () {
    String key(String title) =>
        engine.scope(Query(title, folder: first.folder));
    final memory = SessionBindings()..bind(key('C#'), a);
    expect(memory.lookup(key('c#')), 'a');
    for (final title in ['C', 'C++', 'C!', 'C?']) {
      expect(memory.lookup(key(title)), isNull);
    }
  });

  test('an inherited choice never overrides an exact different title', () {
    final other = Subject(
      id: 'other',
      series: 'C',
      title: 'Asteroid',
      trusted: true,
      complete: true,
      count: 4,
    );
    final catalog = IdentityEngine([a, other]);
    final memory = SessionBindings()..bind(scope, other);
    expect(catalog.resolve(next, memory: memory).verdict, Verdict.rejected);
    expect(
      catalog.resolve(Query(next.input, subjectId: other.id)).verdict,
      Verdict.rejected,
    );
    expect(catalog.resolve(next, memory: memory, once: other).subject, other);
  });

  test('manual correction inherits across episodes but not mixed folders or titles', () {
    final memory = SessionBindings();
    expect(scope, isNot(contains('Shows/')));
    expect(engine.resolve(first, memory: memory).subject, isNull);
    memory.bind(scope, a);
    final revision = memory.revision;
    final second = engine.resolve(next, memory: memory);
    expect(second.subject, a);
    expect(second.local, [2]);
    expect(memory.revision, revision);
    expect(
      engine
          .resolve(Query('Comet E02', folder: 'other'), memory: memory)
          .subject,
      isNull,
    );
    expect(engine.scope(Query('Other', folder: first.folder)), isNot(scope));
    expect(
      engine
          .resolve(Query('Comet E05', folder: first.folder), memory: memory)
          .subject,
      isNull,
    );
    expect(
      engine
          .resolve(
            Query(first.input, folder: first.folder, subjectId: 'b'),
            memory: memory,
          )
          .subject,
      isNull,
    );
  });

  test('one-shot choices neither replace corrections nor survive a failed resolution', () {
    final memory = SessionBindings()
      ..refresh([a, b])
      ..bind(scope, a);
    final revision = memory.revision;
    expect(engine.resolve(first, memory: memory, once: b).subject, b);
    expect(
      engine
          .resolve(
            Query('Comet E06', folder: first.folder),
            memory: memory,
            once: b,
          )
          .subject,
      isNull,
    );
    expect(engine.resolve(first, memory: memory).subject, a);
    expect(memory.revision, revision);
    memory.bind(scope, b);
    expect(memory.lookup(scope), 'b');
    memory.undo(scope);
    expect(memory.lookup(scope), 'a');
    memory.undo(scope);
    expect(memory.lookup(scope), isNull);
    expect(memory.revision, greaterThan(revision));
  });

  test(
    'removed rules, retired versions and deleted nodes cannot return via undo',
    () {
      final memory = SessionBindings()
        ..refresh([a, b])
        ..bind(scope, a, ruleId: 'old')
        ..bind(scope, b);
      final oldRevision = memory.revision;
      memory.removeRule('old');
      expect(memory.revision, greaterThan(oldRevision));
      expect(memory.lookup(scope), 'b');
      memory.undo(scope);
      expect(memory.lookup(scope), isNull);
      memory.bind(scope, a);
      memory.bind(scope, b);
      final v2 = Subject(id: 'a', series: 'A', title: 'Comet', version: 2);
      final revision = memory.revision;
      memory.refresh([v2, b]);
      expect(memory.revision, greaterThan(revision));
      expect(() => memory.lookup(scope, once: a), throwsStateError);
      expect(() => memory.bind(scope, a), throwsStateError);
      memory.undo(scope);
      expect(memory.lookup(scope), isNull);
      memory.bind(scope, v2);
      memory.refresh([b]);
      memory.refresh([v2, b]);
      expect(memory.lookup(scope), isNull);
      memory.bind(scope, b);
      memory.refresh([
        Subject(id: 'b', series: 'B', title: 'Comet', stale: true),
      ]);
      expect(memory.lookup(scope), isNull);
    },
  );
}
