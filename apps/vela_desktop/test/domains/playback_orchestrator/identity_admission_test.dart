import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' as desktop;
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/resume_admission.dart';
import 'package:vela_desktop/src/app/stream_play/index.dart'
    show StreamOpenBusinessFailure;

import '../../control_center_ui_test.dart';

class _Backend extends ControlCenterFakePlayerBackend {
  final requests = <MediaOpenRequest>[];

  @override
  Future<void> open(MediaOpenRequest request) {
    requests.add(request);
    return super.open(request);
  }
}

class _Provider extends LocalFileMediaSourceProvider {
  _Provider(LocalWatchHistoryStore history) : super(historyStore: history);
  VoidCallback? duringResolve;

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    final request = await super.resolvePlayable(item);
    duringResolve?.call();
    return request;
  }
}

class _Probe extends StartupEnvironmentProbe {
  @override
  Future<StartupEnvironmentSnapshot> probe({Object? runtimeConfig}) async =>
      const StartupEnvironmentSnapshot(status: StartupStatus.ready);
}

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
  testWidgets(
    'root joins the real season graph, episode pages and local source history',
    (tester) async {
      StartupTimingRecorder.instance.startMain();
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('vela-admission-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final data = File.fromUri(dir.uri.resolve('catalog.json'));
      data.writeAsStringSync(
        jsonEncode({
          'items': [
            for (final s in [1, 2])
              {
                'title': s == 1 ? 'Helios' : 'Helios S2',
                'sites': [
                  {'site': 'bangumi', 'id': 10 + s},
                ],
              },
          ],
        }),
      );
      final fallback = BangumiDataFallbackClient(cache: data);
      var withdrawn = false;
      final client = HttpBangumiSearchClient(
        fallback: fallback,
        baseUrl: 'https://api.bgm.tv',
        client: MockClient((request) async {
          final uri = request.url;
          final id =
              int.tryParse(uri.queryParameters['subject_id'] ?? '') ??
              (uri.path.contains('/12/') ? 12 : 11);
          final body = switch (uri.path) {
            '/v0/subjects/11/subjects' => [
              {'id': 12, 'type': 2, 'name': 'Helios S2', 'relation': 'sequel'},
            ],
            '/v0/subjects/12/subjects' => const <Object>[],
            '/v0/search/subjects' => {'total': 0, 'data': const <Object>[]},
            _ => {
              'total': withdrawn ? 0 : 2,
              'data': [
                if (!withdrawn)
                  for (final n in [1, 2])
                    {
                      'id': id * 10 + n,
                      'subjectID': id,
                      'type': 0,
                      'sort': n,
                      'name': 'EP$n',
                    },
              ],
            },
          };
          return http.Response(
            jsonEncode(body),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.close);
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = _Provider(history);
      final backend = _Backend();
      final owner = VelaPlayerController.createSleepRecovery(
        kTestRuntimeConfig,
        create: () => VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: provider,
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: history,
          bangumiSearchClient: client,
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
        ),
      );
      await tester.pumpWidget(
        desktop.VelaDesktopRoot(
          owner: owner,
          probe: _Probe(),
          startupArgs: const [],
        ),
      );
      await tester.pump();
      final player = owner.value;
      final session = player.streamPlaybackSession;
      await tester.pump();
      BangumiDiscoveryStore.onFeed!(
        BangumiFetchStatus.failed,
        BangumiFetchIssue.offline,
        null,
      );
      Future<T> withIO<T>(Future<T> work) async {
        var done = false;
        final result = work.whenComplete(() => done = true);
        for (var i = 0; !done && i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(done, isTrue, reason: 'pending $T');
        return result;
      }

      Future<bool> advance(MediaItem target) async {
        await withIO(
          player.playNextLocalEpisode(
            silent: true,
            respectSkipNonMainFeature: true,
          ),
        );
        return identical(player.currentItem, target);
      }

      late PlaybackQueue prepared;
      Future<bool> resume(
        String name, {
        bool wrongId = false,
        int? season,
        int episode = 1,
        bool automatic = false,
      }) async {
        final file = File.fromUri(dir.uri.resolve('$name.mkv'))
          ..createSync(recursive: true)
          ..writeAsStringSync(name);
        final item = provider.createLocalPlaybackItem(file.path);
        Future<void> save(String? revision) => history.upsert(
          RecentWatchEntry(
            locator: item.locator,
            displayTitle: item.displayTitle,
            episodeKey: 'local-$name',
            lastPosition: Duration(
              seconds: revision == 'different-version' ? 99 : 64,
            ),
            duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.now(),
            bangumiSubjectId: name == 'show-02' ? 72 : 12,
            episodeNumber: episode,
            seriesKey: name == 'show-02' ? 'show' : 'Helios S2',
            localFileRevision: revision,
          ),
        );
        await save(item.metadata['localFileRevision']);
        if (name == 'show-02') {
          await save('different-version');
          expect(
            history.findByLocator(item.locator)?.localFileRevision,
            'different-version',
          );
        }
        final target = wrongId
            ? MediaItem(
                id: 'foreign-source',
                providerId: item.providerId,
                kind: item.kind,
                displayTitle: item.displayTitle,
                locator: item.locator,
                metadata: item.metadata,
              )
            : item;
        final queue = PlaybackQueue(
          entries: [
            if (automatic)
              PlaybackQueueEntry(
                item: provider.createLocalPlaybackItem(
                  File.fromUri(dir.uri.resolve('previous.mkv')).path,
                ),
              ),
            PlaybackQueueEntry(item: target, seasonNumber: season),
          ],
        );
        prepared = queue;
        session.playbackQueueCoordinator.setQueue(
          queue,
          queue.entries.first.item.locator,
        );
        player.offlineSession!.lostNetwork();
        if (automatic) {
          return advance(target);
        }
        return withIO(session.sourceChapters.resume());
      }

      {
        expect((await client.fetchEpisodeCatalog(11)).isComplete, isTrue);
        final graph = await client.fetchSeriesGraph(
          const BangumiSubjectCandidate(
            id: 11,
            name: 'Helios',
            nameCn: '',
            episodeCount: 2,
          ),
        );
        expect(graph?.complete, isTrue);
        expect((await client.fetchEpisodeCatalog(12)).isComplete, isTrue);
        final catalog = await withIO(fallback.offlineCatalog());
        expect(catalog.subjects.last.trusted, isTrue);
        expect(await resume('wrong/Helios S2E2', automatic: true), isFalse);
        final wrongQueue = prepared;
        final wrong = wrongQueue.entries.last.item;
        expect(backend.requests, isEmpty);
        expect(await resume('Helios S2E29', episode: 29), isFalse);
        expect(
          await resume('Helios S2E29', episode: 29, automatic: true),
          isFalse,
        );
        expect(await resume('Helios S2E2'), isFalse);
        expect(await resume('Helios S2E1', season: 1), isFalse);
        expect(await resume('Helios S2E1', wrongId: true), isFalse);
        expect(player.currentItem, isNull);
        expect(
          await resume('Helios S2E2', episode: 2, automatic: true),
          isTrue,
        );
        expect(await resume('Helios S2E1'), isTrue);
        expect(player.currentItem?.displayTitle, 'Helios S2E1.mkv');
        withdrawn = true;
        await client.fetchEpisodeCatalog(12);
        final next = await withIO(fallback.offlineCatalog());
        expect(next.identityVersion, greaterThan(catalog.identityVersion));
        expect(next.subjects.last.trusted, isFalse);
        expect(await session.sourceChapters.resume(), isFalse);
        expect(await withIO(session.sourceChapters.select(0)), isTrue);

        final opens = backend.requests.length;
        session.playbackQueueCoordinator.setQueue(
          wrongQueue,
          wrongQueue.entries.first.item.locator,
        );
        player.offlineSession!.lostNetwork();
        expect(await advance(wrong), isFalse, reason: 'withdrawn S2E2 vs E1');
        session.playbackQueueCoordinator.setQueue(
          PlaybackQueue(entries: wrongQueue.entries, currentIndex: 1),
          wrong.locator,
        );
        player.offlineSession!.lostNetwork();
        expect(await withIO(session.sourceChapters.resume()), isFalse);
        expect(backend.requests, hasLength(opens));
        expect(await withIO(session.sourceChapters.select(1)), isTrue);
        expect(backend.requests.last.uri, wrong.locator);
        expect(
          await resume('Helios S2E29', episode: 29, automatic: true),
          isFalse,
        );
        expect(
          await resume('Helios S2E1', season: 1, automatic: true),
          isFalse,
        );
        expect(await resume('Helios E2', automatic: true), isFalse);
        expect(await resume('Helios S1E1', automatic: true), isFalse);
        expect(await resume('valid/Helios S2E1', automatic: true), isTrue);
        expect(
          backend.requests.last.startPosition,
          const Duration(seconds: 64),
        );
        expect(await resume('show-02', episode: 2, automatic: true), isTrue);
        expect(
          backend.requests.last.startPosition,
          const Duration(seconds: 64),
        );

        final beforeChange = backend.requests.length;
        session.sourceChapters.replaceCatalog(catalog);
        var changed = false;
        provider.duringResolve = () {
          changed = true;
          session.sourceChapters.replaceCatalog(next);
        };
        expect(await resume('pending/Helios S2E1'), isFalse);
        expect(changed, isTrue);
        expect(backend.requests, hasLength(beforeChange));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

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
