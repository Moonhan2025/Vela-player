import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/resume_admission.dart';
import 'package:vela_desktop/src/app/stream_play/index.dart'
    show StreamOpenBusinessFailure;

const _row = PlaybackQueueEntry(
  item: MediaItem(
    id: 'actual-1',
    providerId: 'file',
    kind: MediaSourceKind.localFile,
    displayTitle: 'Original',
    locator: 'source.mkv',
    episodeIdentity: MediaEpisodeIdentity(
      series: MediaIdentity(canonicalId: 'existing', title: 'Original'),
      episodeKey: 'source-key',
      episodeIndex: 1,
      episodeNumber: 1,
    ),
  ),
  seasonNumber: 1,
  episodeNumber: 1,
);

StreamIdentity _version({
  String revision = 'a',
  String source = 'file',
  bool revoked = false,
}) => StreamIdentity(
  episode: LogicalEpisodeKey('existing', 'source-key'),
  sourceKey: (endpointId: source, providerItemId: 'actual-1'),
  assetRevision: revision,
  bindingRevision: '1',
  revoked: revoked,
);

ChapterProof _proof({
  String input = 'Aster S1E1',
  int season = 1,
  int external = 101,
  StreamIdentity? target,
  StreamIdentity? reference,
}) => (
  query: Query(input, sourceSeason: season, folder: 'folder'),
  target: target ?? _version(),
  reference: reference ?? _version(),
  alignment: EpisodeAlignment(
    catalog: [
      (externalEpisodeId: external, rawSort: 1, kind: 0),
      (externalEpisodeId: 102, rawSort: 2, kind: 0),
    ],
    isCatalogComplete: true,
    targetSeasonNumber: 1,
  ),
);

Subject _subject({
  String id = 'internal',
  String actual = 'actual-1',
  int version = 1,
}) => Subject(
  id: id,
  series: 'aster',
  title: 'Aster',
  ids: const {'bangumi': '72'},
  year: 2026,
  count: 2,
  trusted: true,
  complete: true,
  version: version,
  chapters: [
    Chapter('first', 1, ids: {'bangumi': '101', 'file': actual}),
    Chapter('second', 2, ids: const {'bangumi': '102', 'file': 'actual-2'}),
  ],
);

ChapterAdmission _admission({
  List<Subject>? rows,
  SessionBindings? memory,
  int id = 72,
}) => ChapterAdmission(
  IdentityEngine(rows ?? [_subject()]),
  OfflineIdentity(
    OfflineIndex([
      OfflineSubject(
        id: id,
        series: 'aster',
        title: 'Aster',
        year: 2026,
        count: 2,
      ),
    ]),
  ),
  memory ?? SessionBindings(),
);

void main() {
  test('verified identity still needs source season, actual chapter, alignment and partition', () {
    final admission = _admission();
    expect(admission.check(_row, _proof()), isNull);
    expect(
      admission.check(_row, _proof(season: 2)),
      StreamOpenBusinessFailure.wrongSeason,
    );
    for (final invalid in [
      _proof(input: 'Aster S1E2'),
      _proof(input: 'Aster S1E9'),
      _proof(input: 'Aster'),
      _proof(external: 202),
      _proof(target: _version(revoked: true)),
      _proof(reference: _version(revision: 'b')),
      _proof(target: _version(source: 'other')),
    ]) {
      expect(
        admission.check(_row, invalid),
        StreamOpenBusinessFailure.wrongEpisode,
      );
    }
    expect(
      _admission(rows: [_subject(actual: 'actual-9')]).check(_row, _proof()),
      StreamOpenBusinessFailure.wrongEpisode,
    );
    expect(_admission(id: 99).check(_row, _proof()), isNotNull);
    expect(
      _admission(
        rows: [
          _subject(),
          _subject(id: 'remake'),
        ],
      ).check(_row, _proof()),
      isNotNull,
    );
  });

  test('a stale rule or changed catalogue cannot reuse a session binding', () {
    final memory = SessionBindings();
    final row = _subject();
    final old = _admission(rows: [row], memory: memory);
    final proof = _proof();
    final scope = old.engine.scope(proof.query);
    expect(old.check(_row, proof), isNull);
    memory.bind(scope, row, ruleId: 'one');
    memory.removeRule('one');
    expect(memory.lookup(scope), isNull);
    memory.bind(scope, row);
    final next = _admission(
      rows: [_subject(version: 2, actual: 'new-id')],
      memory: memory,
    );
    expect(next.check(_row, proof), isNotNull);
    expect(memory.lookup(scope), isNull);
  });

  test(
    'rejected inference keeps manual direct play at zero with original keys',
    () async {
      final opened = <SourceChapterOpen>[];
      final source = SourceChapters(
        (request) async {
          opened.add(request);
          return true;
        },
        () => null,
        (_) {},
      );
      final queue = PlaybackQueue(entries: [_row], currentIndex: 0);
      final admission = _admission();
      var revoked = false;
      void bind(ChapterProof proof) {
        source.bind(
          key: 'existing',
          directory: () => queue,
          snapshot: (_) => (
            progress: const Duration(seconds: 31),
            manualTitle: 'Manual',
            cached: null,
          ),
          commit: (_) => fail('must not promote identity'),
          catalog: (
            engine: admission.engine,
            offline: admission.offline,
            memory: admission.memory,
          ),
          proof: (_) =>
              revoked ? _proof(target: _version(revoked: true)) : proof,
        );
      }

      bind(_proof(input: 'Aster S1E2'));
      expect(await source.resume(), isFalse);
      expect(opened, isEmpty);
      expect(await source.select(0), isTrue);
      expect(opened.single.position, Duration.zero);
      final prior = opened.single;
      bind(_proof());
      expect(prior.current(), isFalse);
      expect(await source.resume(), isTrue);
      expect(opened.last.position.inSeconds, 31);
      expect(opened.last.current(), isTrue);
      revoked = true;
      expect(opened.last.current(), isFalse);
      for (final request in opened) {
        final item = request.queue.current!.item;
        expect(item, same(_row.item));
        expect(item.episodeIdentity!.episodeKey, 'source-key');
        expect(item.episodeIdentity!.series.canonicalId, 'existing');
      }
      source.clear();
    },
  );
}
