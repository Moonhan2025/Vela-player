import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';

Map<String, Object> item(
  String title,
  List<Object> ids, {
  String type = 'tv',
}) => {
  'title': title,
  'type': type,
  'begin': '2025-01-01T00:00:00+09:00',
  'sites': [
    for (final id in ids) {'site': 'bangumi', 'id': id},
    {'site': 'mal', 'id': '100'},
  ],
};

BangumiSeriesGraph graph({
  Set<int> rejected = const {},
  bool linked = true,
  bool complete = true,
}) => (
  rootId: 11,
  nodes: [
    for (var i = 1; i <= 2; i++)
      (
        subject: BangumiSubjectCandidate(
          id: 10 + i,
          name: 'Helios S$i',
          nameCn: '',
          episodeCount: 2,
        ),
        depth: i - 1,
        parentId: i == 1 ? null : 11,
        relation: i == 1 || !linked ? null : BangumiSeriesRelation.sequel,
        airDate: DateTime.utc(2025),
        season: i,
        part: null,
      ),
  ],
  prequels: linked
      ? {
          12: {11},
        }
      : <int, Set<int>>{},
  rejectedIds: rejected,
  complete: complete,
  truncated: false,
  fetchedAt: DateTime.utc(2025),
);

BangumiEpisodeCatalog catalog(
  int id, {
  int offset = 0,
  int? firstId,
  bool partial = false,
}) => BangumiEpisodeCatalog(
  subjectId: id,
  episodes: [
    for (var n = 1; n <= 2; n++)
      BangumiEpisodeEntry(
        externalId: n == 1 && firstId != null ? firstId : id * 10 + n,
        type: 0,
        rawSort: offset + n,
        displayNumber: '$n',
        order: n - 1,
        title: '',
      ),
  ],
  status: partial ? BangumiFetchStatus.partial : BangumiFetchStatus.complete,
  expectedTotal: 2,
  issue: null,
);

void main() {
  late File file;
  late BangumiDataFallbackClient client;
  void write(List<Object> items) =>
      file.writeAsStringSync(jsonEncode({'items': items}));

  setUp(() {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    file = File.fromUri(dir.uri.resolve('data.json'));
    client = BangumiDataFallbackClient(
      cache: file,
      download: () => fail('offline reads must not update the schedule'),
    );
  });

  test(
    'ambiguous and malformed mappings cannot supply titles or IDs',
    () async {
      write([
        item('Wrong', [1, 2]),
        item('Mixed', [3, '03']),
        item('Bad', [0]),
        item('Other', ['04']),
        item('Good', ['5']),
      ]);
      expect((await client.offlineSubjects()).keys, [5]);
      for (var id = 1; id < 5; id++) {
        expect(await client.offlineExternalIds(id), isNull);
      }
      expect((await client.offlineExternalIds(5))?.malId, 100);
    },
  );

  test('oversize files and error envelopes retire both projections', () async {
    write([
      item('Valid', [11]),
    ]);
    final original = await client.offlineCatalog();
    expect(original.subjects.single.title, 'Valid');
    file.writeAsStringSync(
      jsonEncode({
        'success': false,
        'items': [
          item('Poison', [11]),
        ],
      }),
    );
    expect((await client.offlineCatalog()).subjects, isEmpty);
    expect(await client.offlineSubjects(), isEmpty);
    final bytes = jsonEncode({
      'items': [
        item('Oversize', [12]),
      ],
    });
    file.writeAsStringSync(bytes.padRight(16 * 1024 * 1024 + 1));
    expect((await client.offlineCatalog()).subjects, isEmpty);
    expect(await client.offlineExternalIds(12), isNull);
  });

  test('display-only rows retain aliases, type and isolated series', () async {
    write([
      {
        ...item('Helios', [11]),
        'aliases': ['Sun'],
      },
      item('Helios S2', [12]),
      item('Helios PV', [13], type: 'pv'),
      item('Conflict', [14]),
      item('Other', [14]),
    ]);
    final c = await client.offlineCatalog();
    expect(c.subjects, hasLength(3));
    expect(c.subjects.map((s) => s.series).toSet(), hasLength(3));
    expect(c.index.lookup('Sun', year: 2025).single.id, 11);
    expect(c.subjects.last.kind, Kind.extra);
    expect(
      c.engine.resolve(Query('Helios S2E1')).verdict,
      isNot(Verdict.confirmed),
    );
    expect(c.subjects.clear, throwsUnsupportedError);
    expect((await client.offlineSubjects()).clear, throwsUnsupportedError);
  });

  void seed() => write([
    item('Helios', [11]),
    item('Helios S2', [12]),
  ]);

  test(
    'one directed chain, true chapter IDs, reversible continuous numbering',
    () async {
      seed();
      client.replaceOfflineEvidence(
        identityVersion: 7,
        graph: graph(),
        catalogs: [catalog(11), catalog(12, offset: 2)],
      );
      final c = await client.offlineCatalog();
      final proof = OfflineIdentity(c.index).resolve('Helios S2E1');
      expect(proof.status, ResolutionStatus.matched);
      expect(proof.absoluteEpisode, 3);
      expect(proof.subject?.id, 12);
      Resolution resolve(String episode) => c.engine.resolve(
        Query(
          'Helios S2E1',
          subjectIds: const {'bangumi': '12'},
          chapterIds: {'bangumi': episode},
        ),
        offline: proof,
      );
      final result = resolve('121');
      expect(
        result.verdict,
        Verdict.confirmed,
        reason: result.reasons.toString(),
      );
      expect(result.subject!.id, isNot('12'));
      expect(result.subject!.version, 7);
      expect(result.subject!.chapters.first.ids['bangumi'], '121');
      expect(resolve('122').subject, isNull);
      expect(resolve('111').episodeKeys, isEmpty);
      expect((await client.offlineCatalog()).engine, same(c.engine));
      expect((await client.offlineCatalog()).index, same(c.index));
    },
  );

  test(
    'rejected, disconnected, incomplete, conflicting proof stays display-only',
    () async {
      seed();
      for (final (g, second) in [
        (graph(rejected: {12}), catalog(12)),
        (graph(linked: false), catalog(12)),
        (graph(complete: false), catalog(12)),
        (graph(), catalog(12, partial: true)),
        (graph(), catalog(12, firstId: 111)),
        (graph(), catalog(12, offset: 3)),
      ]) {
        client.replaceOfflineEvidence(
          identityVersion: 2,
          graph: g,
          catalogs: [catalog(11), second],
        );
        final c = await client.offlineCatalog();
        expect(c.subjects.last.chapters, isEmpty);
        expect(c.subjects.last.series, isNot(c.subjects.first.series));
        expect(OfflineIdentity(c.index).resolve('Helios S2E1').subject, isNull);
        expect(c.engine.resolve(Query('Helios S2E1')).episodeKeys, isEmpty);
      }
    },
  );

  test('same IDs in a replaced file cannot revive a prior proof', () async {
    seed();
    client.replaceOfflineEvidence(
      identityVersion: 7,
      graph: graph(),
      catalogs: [catalog(11), catalog(12)],
    );
    final old = await client.offlineCatalog();
    expect(old.subjects.last.trusted, isTrue);
    write([
      item('New title', [11]),
      item('New title S2', [12]),
    ]);
    final current = await client.offlineCatalog();
    expect(current.subjects.last.chapters, isEmpty);
    expect(current.index.lookup('New title').last.count, isNull);
    expect(current.index.lookup('Helios'), isEmpty);
    // Even an explicit reinstall of a delayed old graph cannot bind an
    // unrelated replacement just because it happens to reuse both IDs.
    client.replaceOfflineEvidence(
      identityVersion: 8,
      graph: graph(),
      catalogs: [catalog(11), catalog(12)],
    );
    final stale = await client.offlineCatalog();
    expect(stale.subjects.where((s) => s.trusted), isEmpty);
  });

  test(
    'version, stamp, withdrawal and invalid files retire both projections',
    () async {
      seed();
      client.replaceOfflineEvidence(
        identityVersion: 3,
        graph: graph(),
        catalogs: [catalog(11), catalog(12)],
      );
      final before = await client.offlineCatalog();
      final memory = SessionBindings()
        ..refresh(before.subjects)
        ..bind('scope', before.subjects.last);
      final late = client.offlineCatalog();
      client.replaceOfflineEvidence(identityVersion: 4);
      expect((await late).subjects, isEmpty);
      final after = await client.offlineCatalog();
      memory.refresh(after.subjects);
      expect(memory.lookup('scope'), isNull);
      expect(after.identityVersion, 4);
      expect(after.index, isNot(same(before.index)));
      expect(after.engine, isNot(same(before.engine)));
      expect(after.subjects.last.chapters, isEmpty);
      write([
        item('Dawn', [23]),
      ]);
      final changed = await client.offlineCatalog();
      expect(changed.index.lookup('Helios'), isEmpty);
      expect(changed.engine.resolve(Query('Helios S2E1')).titleRecall, isEmpty);
      expect(changed.index.lookup('Dawn').single.id, 23);
      expect(await client.offlineExternalIds(11), isNull);
      file.writeAsStringSync('{');
      expect((await client.offlineCatalog()).subjects, isEmpty);
      file.deleteSync();
      expect(await client.offlineSubjects(), isEmpty);
      seed();
      expect((await client.offlineCatalog()).subjects, hasLength(2));
    },
  );
}
