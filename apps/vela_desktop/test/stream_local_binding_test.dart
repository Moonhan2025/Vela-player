import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

BangumiEpisodeEntry _entry(
  int id, {
  int type = 0,
  num sort = 1,
  String title = 'Episode',
  int order = 0,
}) =>
    BangumiEpisodeEntry(
      externalId: id,
      type: type,
      rawSort: sort,
      displayNumber: sort.toString(),
      order: order,
      title: title,
    );

BangumiSubjectCandidate _subject(int id, {String title = 'Show'}) =>
    BangumiSubjectCandidate(id: id, name: title, nameCn: title);

final class _Fixture {
  _Fixture(this.root, this.repo, this.binding);

  final Directory root;
  final SqliteLibraryRepository repo;
  final StreamLocalBinding binding;
  final DateTime now = DateTime.utc(2026, 12, 17, 10);
  int _sequence = 0;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('vela_stream_local_');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': p.join(root.path, 'data'),
    });
    final repo = await SqliteLibraryRepository.open(dataDir);
    final coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: repo,
      nowUtc: () => DateTime.utc(2026, 12, 17, 10),
    );
    final fixture = _Fixture(
      root,
      repo,
      StreamLocalBinding(workspaceLibrary: coordinator),
    );
    addTearDown(() async {
      await repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    return fixture;
  }

  Future<void> seedSeries(
    String id, {
    String title = 'Show',
    int? bangumiId,
    Map<String, String> externalIds = const <String, String>{},
  }) async {
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: id,
          displayTitle: title,
          externalIds: <String, String>{
            ...externalIds,
            if (bangumiId != null) 'bangumi': '$bangumiId',
          },
          createdAt: now,
          updatedAt: now,
        ),
      );
    });
  }

  Future<void> setBangumiId(String seriesId, int? bangumiId) async {
    await repo.catalogTransaction((tx) async {
      final existing = (await tx.series())
          .where((s) => s.canonicalId == seriesId)
          .single;
      final ids = Map<String, String>.of(existing.externalIds);
      if (bangumiId == null) {
        ids.remove('bangumi');
      } else {
        ids['bangumi'] = '$bangumiId';
      }
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: existing.canonicalId,
          displayTitle: existing.displayTitle,
          originalTitle: existing.originalTitle,
          coverUri: existing.coverUri,
          externalIds: ids,
          createdAt: existing.createdAt,
          updatedAt: now,
        ),
      );
    });
  }

  Future<void> setManualBinding(
    String seriesId,
    int? subjectId, {
    String? scope,
  }) async {
    final key = scope ?? 'series:$seriesId';
    await repo.catalogTransaction((tx) async {
      await tx.setManualBangumiBinding(
        key,
        subjectId == null
            ? null
            : ManualBangumiSeriesBinding(
                seriesScopeKey: key,
                bangumiSubjectId: subjectId,
                bangumiChineseTitle: 'Manual $subjectId',
                bangumiOriginalTitle: 'Manual $subjectId',
                updatedAtUtcIso: now.toIso8601String(),
              ),
      );
    });
  }

  Future<void> seedEndpoint(
    String id, {
    bool enabled = true,
    String? name,
  }) async {
    await repo.catalogTransaction((tx) async {
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: id,
          kind: MediaSourceKind.localFile,
          protocol: MediaSourceProtocol.localDirectory,
          displayName: name ?? id,
          baseUri: Uri.directory(p.join(root.path, 'media', id)),
          enabled: enabled,
        ),
      );
    });
  }

  Future<SourceItemRef> seedSource({
    required String seriesId,
    required String episodeKey,
    required String providerItemId,
    String endpointId = 'ep-local',
    int? seasonNumber,
    int? episodeNumber,
    String? title,
    int durationMs = 0,
    SourceItemAvailability availability = SourceItemAvailability.available,
    bool directPlay = true,
    String? resolutionHint,
    String? locator,
    bool registerMetadata = true,
  }) async {
    final ref = SourceItemRef(
      endpointId: endpointId,
      providerItemId: providerItemId,
      kind: MediaSourceKind.localFile,
      locator:
          locator ?? p.join(root.path, 'media', endpointId, '$providerItemId.mkv'),
      seriesCanonicalId: seriesId,
      episodeKey: episodeKey,
    );
    await repo.catalogTransaction((tx) async {
      await tx.applyScanBatch(
        LibraryScanBatch(
          endpointId: endpointId,
          scanSessionId: 'scan-${++_sequence}',
          items: <LibraryScanItem>[
            (
              item: ref,
              facts: SourceItemFacts(
                sourceKey: ref.key,
                availability: availability,
                container: 'mkv',
                resolutionHint: resolutionHint,
                directPlay: directPlay,
                seasonNumber: seasonNumber,
                episodeNumber: episodeNumber,
              ),
              metadata: registerMetadata
                  ? EpisodeMetadataPatch(
                      seriesCanonicalId: seriesId,
                      episodeKey: episodeKey,
                      title: title,
                      seasonNumber: seasonNumber,
                      episodeNumber: episodeNumber,
                      durationMs: durationMs,
                    )
                  : null,
            ),
          ],
        ),
      );
    });
    return ref;
  }

  Future<void> setProgress(
    String seriesId,
    String episodeKey, {
    required int durationMs,
    required int positionMs,
    bool completed = false,
  }) async {
    await repo.catalogTransaction((tx) async {
      await tx.commitProgress(
        ProgressCommit(
          episode: LogicalEpisodeKey(seriesId, episodeKey),
          positionMs: positionMs,
          durationMs: durationMs,
          watchedMs: 30000,
          revision: 1,
          updatedAt: now,
          eof: completed,
        ),
      );
    });
  }

  Future<IdentityOverride> mergeSeries(String fromId, String toId) async {
    final override = IdentityOverride(
      overrideId: 'merge-$fromId',
      sequence: 1,
      kind: IdentityOverrideKind.merge,
      fromSeriesId: fromId,
      toSeriesId: toId,
      createdAt: now,
    );
    await repo.catalogTransaction((tx) => tx.appendOverride(override));
    return override;
  }

  Future<void> revertOverride(String overrideId) async {
    await repo.catalogTransaction(
      (tx) => tx.revertOverride(overrideId, now.add(const Duration(minutes: 1))),
    );
  }

  Future<void> disableEndpoint(String endpointId) async {
    await repo.catalogTransaction((tx) async {
      final existing = (await tx.endpoints())
          .where((e) => e.endpointId == endpointId)
          .single;
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: existing.endpointId,
          kind: existing.kind,
          protocol: existing.protocol,
          displayName: existing.displayName,
          baseUri: existing.baseUri,
          enabled: false,
        ),
      );
    });
  }
}

WorkChapterViewData? _chapter(List<WorkChapterViewData> chapters, String key) {
  for (final chapter in chapters) {
    if (chapter.chapterKey == key) return chapter;
  }
  return null;
}

Future<StreamLocalPlaybackTarget?> _resolve(
  _Fixture fixture,
  int subjectId,
  WorkChapterViewData chapter, {
  int sourceIndex = 0,
}) {
  final source = chapter.sources[sourceIndex];
  return fixture.binding.resolvePlaybackTarget(
    subjectId: subjectId,
    chapterKey: chapter.chapterKey,
    sourceId: source.sourceId,
    routeId: source.routes.first.routeId,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_Fixture> wolfLibrary() async {
    final f = await _Fixture.create();
    await f.seedEndpoint('ep-local');
    await f.seedSeries('wolf', title: '狼与香辛料', bangumiId: 282);
    for (final s in [1, 2]) {
      for (var n = 1; n <= (s == 1 ? 13 : 12); n++) {
        if (s == 1 && n == 7) continue;
        final key = 's0${s}e${n.toString().padLeft(2, '0')}';
        await f.seedSource(seriesId: 'wolf', episodeKey: key,
            providerItemId: key, seasonNumber: s, episodeNumber: n);
      }
    }
    return f;
  }

  BangumiDiscoveryStore episodes(int count, {int start = 1}) {
    final client = HttpBangumiSearchClient(client: MockClient((_) async =>
        http.Response(jsonEncode({'total': count, 'data': [
          for (var n = start; n < start + count; n++)
            {'id': 100 + n, 'sort': n, 'type': 0, 'name': 'Ep$n'},
        ]}), 200)));
    addTearDown(client.close);
    return BangumiDiscoveryStore(client: client);
  }

  test('wolf 282 infers S1, 13 cards and 12 local, never fills E07', () async {
    final f = await wolfLibrary();
    final model = await loadStreamWorkDetail(
      store: episodes(13), subject: _subject(282, title: '狼与香辛料'),
      subjectDetail: BangumiSubjectDetail(subjectId: 282, name: '狼と香辛料'),
      localChaptersLoader: f.binding.localChaptersLoader,
    );
    expect(model.allChapters, hasLength(13));
    for (final row in model.allChapters) {
      final n = row.episodeNumber!;
      expect(row.seasonNumber, 1);
      expect(row.chapterKey, streamWorkChapterKey(282, 100 + n));
      if (n == 7) {
        expect(row.sources, isEmpty);
      } else {
        expect((await _resolve(f, 282, row))!.source.providerItemId,
            's01e${n.toString().padLeft(2, '0')}');
      }
    }
  });

  test('wolf 1512 links only prequel 282 and reverses all twelve S2 files', () async {
    final f = await wolfLibrary();
    final store = episodes(12);
    final links = await loadStreamSeasonRelations(store.client, 1512,
        transport: MockClient((request) async {
          expect(request.url.path, '/v0/subjects/1512/subjects');
          return http.Response.bytes(utf8.encode(jsonEncode([
            {'type': 2, 'relation': '前传', 'id': 282},
            {'type': 2, 'relation': '不同演绎', 'id': 372010},
            {'type': 1, 'relation': '前传', 'id': 123},
          ])), 200);
        }));
    expect(links?.ids, {282});
    expect(streamSubjectSeason(_subject(1512), null, [_entry(1)], links), isNull);
    expect(streamSubjectSeason(_subject(282), null, [_entry(1)]), 1);
    expect(streamSubjectSeason(_subject(282), null, [_entry(1, sort: 29)]), isNull);
    for (final suffix in ['续篇', '续集', 'Final Season']) {
      final sequel = _subject(282, title: '狼与香辛料 $suffix');
      expect(streamSubjectSeason(sequel, null, [_entry(1)]), isNull);
    }
    final subject = _subject(1512, title: '狼与香辛料 第二季');
    Future<WorkDetailViewModel> load() => loadStreamWorkDetail(
      store: store, subject: subject, relations: links,
      localChaptersLoader: f.binding.localChaptersLoader,
    );
    final model = await load();
    expect(model.allChapters, hasLength(12));
    for (final row in model.allChapters) {
      final n = row.episodeNumber!;
      expect(row.sources, hasLength(1));
      expect((await _resolve(f, 1512, row))!.source.providerItemId,
          's02e${n.toString().padLeft(2, '0')}');
    }
    await f.seedSeries('other', bangumiId: 1512);
    await f.seedSource(seriesId: 'other', episodeKey: 's01e01',
        providerItemId: 'wrong', seasonNumber: 1, episodeNumber: 1);
    expect((await _resolve(f, 1512, model.allChapters.first))!.source.providerItemId, 's02e01');
    await f.seedSource(seriesId: 'other', episodeKey: 's02e01',
        providerItemId: 'direct', seasonNumber: 2, episodeNumber: 1);
    expect(await _resolve(f, 1512, model.allChapters.first), isNull);
    expect((await _resolve(f, 1512, (await load()).allChapters.first))!.source.providerItemId, 'direct');
    await f.setBangumiId('other', 282);
    expect(await f.binding.playbackTargets(1512), isEmpty);
  });

  test('unbound title fallback requires a unique compatible season and year', () async {
    final f = await _Fixture.create();
    await f.seedEndpoint('ep-local');
    Future<void> add(String root, {int? id, String? year}) async {
      await f.seedSeries(root, title: '狼与香辛料', bangumiId: id,
          externalIds: {'year': ?year});
      await f.seedSource(seriesId: root, episodeKey: 's02e01',
          providerItemId: root, seasonNumber: 2, episodeNumber: 1);
    }
    await add('remake', year: '2024');
    await add('conflict', id: 999);
    await add('right');
    final model = await loadStreamWorkDetail(
      store: episodes(12), subject: _subject(1512, title: '狼と香辛料Ⅱ'),
      subjectDetail: BangumiSubjectDetail(subjectId: 1512, date: '2009-07-08',
          aliases: const ['狼与香辛料 第二季']),
      localChaptersLoader: f.binding.localChaptersLoader,
    );
    final first = model.allChapters.first;
    expect(first.sources, hasLength(1));
    expect((await _resolve(f, 1512, first))!.source.providerItemId, 'right');
    await add('another');
    expect(await _resolve(f, 1512, first), isNull);
  });

  test('Frieren S2 E29 survives empty refresh and binding recreation', () async {
    final f = await _Fixture.create();
    await f.seedEndpoint('ep-local');
    await f.seedSeries('frieren', bangumiId: 42);
    await f.seedSource(seriesId: 'frieren', episodeKey: 's02e01',
        providerItemId: 'first', seasonNumber: 2, episodeNumber: 1);
    final subject = _subject(42, title: '葬送的芙莉莲 第二季');
    final binding = StreamLocalBinding.repository(f.repo);
    final model = await loadStreamWorkDetail(store: episodes(10, start: 29),
        subject: subject, localChaptersLoader: binding.localChaptersLoader);
    final row = model.allChapters.first;
    expect(row.episodeNumber, 29);
    Future<void> play(StreamLocalBinding b) async {
      final target = await b.resolvePlaybackTarget(subjectId: 42,
          chapterKey: row.chapterKey, sourceId: row.preferredSourceId,
          routeId: row.preferredRouteId);
      expect(target?.source.providerItemId, 'first');
    }
    await play(binding);
    await binding.localChaptersLoader(subject, const [], null);
    await play(binding);
    final rebuilt = StreamLocalBinding.repository(f.repo);
    await play(rebuilt);
    await f.disableEndpoint('ep-local');
    expect(await rebuilt.playbackTargets(42), isEmpty);
  });

  test('maps bound local episodes, multiple sources and specials with reverse lookup', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedEndpoint('ep-backup', name: '备份目录');
    await fixture.seedSeries('local-42', title: '作品', bangumiId: 42);
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      endpointId: 'ep-local',
      episodeNumber: 1,
      seasonNumber: 1,
      title: '本地第一话',
      durationMs: 1440000,
      resolutionHint: '1080p',
    );
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 's01e01',
      providerItemId: 'b-ep1',
      endpointId: 'ep-backup',
      episodeNumber: 1,
      seasonNumber: 1,
      resolutionHint: '4K',
      registerMetadata: false,
    );
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 's01e02',
      providerItemId: 'a-ep2',
      endpointId: 'ep-local',
      episodeNumber: 2,
      seasonNumber: 1,
      title: '本地第二话',
      durationMs: 1440000,
    );
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 'sp_abc',
      providerItemId: 'a-sp',
      endpointId: 'ep-local',
      title: '特典映像',
    );
    await fixture.setProgress(
      'local-42',
      's01e01',
      durationMs: 1440000,
      positionMs: 720000,
    );

    final catalog = <BangumiEpisodeEntry>[
      _entry(101, sort: 1, title: '第一话', order: 0),
      _entry(102, sort: 2, title: '第二话', order: 1),
      _entry(901, type: 1, sort: 1, title: '特典', order: 2),
    ];
    final subject = _subject(42, title: '作品');
    final StreamWorkLocalChaptersLoader loader = fixture.binding.localChaptersLoader;
    final chapters = await loader(subject, catalog, null);

    final first = _chapter(chapters, streamWorkChapterKey(42, 101));
    expect(first, isNotNull);
    expect(first!.title, '本地第一话');
    expect(first.kind, WorkChapterKind.main);
    expect(first.episodeNumber, 1);
    expect(first.durationLabel, '24:00');
    expect(first.progress, closeTo(0.5, 0.001));
    expect(first.completed, isFalse);
    expect(first.sources, hasLength(2));
    expect(first.sources.map((s) => s.sourceId).toSet(), hasLength(2));
    expect(first.sources.map((s) => s.displayName).toSet(), {'本地目录', '备份目录'});
    expect(first.sources.every((s) => s.isLocal), isTrue);
    expect(first.sources.every((s) => s.availability == SourceItemAvailability.available), isTrue);
    expect(first.preferredSourceId, isNotNull);
    expect(first.sources.map((s) => s.sourceId), contains(first.preferredSourceId));
    expect(first.preferredRouteId, isNotNull);

    final second = _chapter(chapters, streamWorkChapterKey(42, 102));
    expect(second, isNotNull);
    expect(second!.sources, hasLength(1));
    expect(second.progress, isNull);
    expect(second.completed, isFalse);

    expect(_chapter(chapters, streamWorkChapterKey(42, 901)), isNull);
    final special = chapters.where((c) => c.chapterKey.startsWith('local:42:')).singleOrNull;
    expect(special, isNotNull);
    expect(special!.kind, WorkChapterKind.special);
    expect(special.title, '特典映像');
    expect(special.episodeNumber, isNull);
    expect(special.sources, hasLength(1));

    final firstSourceIndex = first.sources.indexWhere(
      (s) => s.displayName == '备份目录',
    );
    final firstTarget = await _resolve(
      fixture,
      42,
      first,
      sourceIndex: firstSourceIndex,
    );
    expect(firstTarget, isNotNull);
    expect(firstTarget!.logicalEpisodeKey, LogicalEpisodeKey('local-42', 's01e01'));
    expect(firstTarget.source.providerItemId, 'b-ep1');
    expect(firstTarget.source.episodeKey, 's01e01');

    final specialTarget = await _resolve(fixture, 42, special);
    expect(specialTarget, isNotNull);
    expect(specialTarget!.logicalEpisodeKey, LogicalEpisodeKey('local-42', 'sp_abc'));
    expect(specialTarget.source.providerItemId, 'a-sp');
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 43,
        chapterKey: first.chapterKey,
        sourceId: first.sources.first.sourceId,
        routeId: first.sources.first.routes.first.routeId,
      ),
      isNull,
    );
  });

  test('same-name sequel series follow confirmed subject IDs, not titles', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-s1', title: 'Same Show', bangumiId: 100);
    await fixture.seedSeries('local-s2', title: 'Same Show', bangumiId: 200);
    await fixture.seedSeries('local-unbound', title: 'Same Show');
    await fixture.seedSource(
      seriesId: 'local-s1',
      episodeKey: 's01e01',
      providerItemId: 's1-e1',
      episodeNumber: 1,
      seasonNumber: 1,
    );
    await fixture.seedSource(
      seriesId: 'local-s2',
      episodeKey: 's02e01',
      providerItemId: 's2-e1',
      episodeNumber: 1,
      seasonNumber: 2,
    );
    await fixture.seedSource(
      seriesId: 'local-unbound',
      episodeKey: 's01e01',
      providerItemId: 'unbound-e1',
      episodeNumber: 1,
      seasonNumber: 1,
    );

    final s1Chapters = await fixture.binding.localChaptersLoader(
      _subject(100),
      <BangumiEpisodeEntry>[_entry(1100, sort: 1, title: 'S1E1')],
      null,
    );
    final s2Chapters = await fixture.binding.localChaptersLoader(
      _subject(200),
      <BangumiEpisodeEntry>[_entry(2200, sort: 1, title: 'S2E1')],
      null,
    );
    expect(s1Chapters, hasLength(1));
    expect(s2Chapters, hasLength(1));
    expect(s1Chapters.single.chapterKey, streamWorkChapterKey(100, 1100));
    expect(s1Chapters.single.sources.single.sourceId, isNotNull);
    expect(s2Chapters.single.chapterKey, streamWorkChapterKey(200, 2200));

    final s1Target = await _resolve(fixture, 100, s1Chapters.single);
    final s2Target = await _resolve(fixture, 200, s2Chapters.single);
    expect(s1Target!.logicalEpisodeKey, LogicalEpisodeKey('local-s1', 's01e01'));
    expect(s2Target!.logicalEpisodeKey, LogicalEpisodeKey('local-s2', 's02e01'));

    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 100,
        chapterKey: s2Chapters.single.chapterKey,
        sourceId: s2Chapters.single.sources.single.sourceId,
        routeId: s2Chapters.single.sources.single.routes.single.routeId,
      ),
      isNull,
    );
    expect(
      await fixture.binding.localChaptersLoader(
        _subject(999),
        <BangumiEpisodeEntry>[_entry(9900)],
        null,
      ),
      isEmpty,
    );
  });

  test('manual binding locks over stale confirmed id and undo restores confirmed id', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-manual', title: 'Manual Show', bangumiId: 100);
    await fixture.setManualBinding('local-manual', 200);
    await fixture.seedSource(
      seriesId: 'local-manual',
      episodeKey: 's01e01',
      providerItemId: 'manual-e1',
      episodeNumber: 1,
      seasonNumber: 1,
    );

    final oldBinding = await fixture.binding.localChaptersLoader(
      _subject(100),
      <BangumiEpisodeEntry>[_entry(1100)],
      null,
    );
    final manualBinding = await fixture.binding.localChaptersLoader(
      _subject(200),
      <BangumiEpisodeEntry>[_entry(2200)],
      null,
    );
    expect(oldBinding, isEmpty);
    expect(manualBinding, hasLength(1));
    expect(manualBinding.single.chapterKey, streamWorkChapterKey(200, 2200));
    final manualTarget = await _resolve(fixture, 200, manualBinding.single);
    expect(manualTarget!.logicalEpisodeKey,
        LogicalEpisodeKey('local-manual', 's01e01'));

    await fixture.setManualBinding('local-manual', null);
    final restoredAuto = await fixture.binding.localChaptersLoader(
      _subject(100),
      <BangumiEpisodeEntry>[_entry(1100)],
      null,
    );
    final revoked = await fixture.binding.localChaptersLoader(
      _subject(200),
      <BangumiEpisodeEntry>[_entry(2200)],
      null,
    );
    expect(restoredAuto, hasLength(1));
    expect(restoredAuto.single.chapterKey, streamWorkChapterKey(100, 1100));
    expect(revoked, isEmpty);
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 200,
        chapterKey: manualBinding.single.chapterKey,
        sourceId: manualBinding.single.sources.single.sourceId,
        routeId: manualBinding.single.sources.single.routes.single.routeId,
      ),
      isNull,
    );
  });

  test('movie feature maps structurally while specials stay local extras', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-movie', title: 'Same Film', bangumiId: 600);
    await fixture.seedSeries('local-tv', title: 'Same Film', bangumiId: 601);
    await fixture.seedSource(
      seriesId: 'local-movie',
      episodeKey: 'ep_moviehash',
      providerItemId: 'movie-src',
      title: '剧场版本篇',
    );
    await fixture.seedSource(
      seriesId: 'local-tv',
      episodeKey: 's01e01',
      providerItemId: 'tv-src',
      episodeNumber: 1,
      seasonNumber: 1,
      title: '电视第一话',
    );

    final movieChapters = await fixture.binding.localChaptersLoader(
      _subject(600),
      <BangumiEpisodeEntry>[_entry(6001, sort: 1, title: '剧场版')],
      null,
    );
    expect(movieChapters, hasLength(1));
    expect(movieChapters.single.chapterKey, streamWorkChapterKey(600, 6001));
    final movieTarget = await _resolve(fixture, 600, movieChapters.single);
    expect(movieTarget!.logicalEpisodeKey,
        LogicalEpisodeKey('local-movie', 'ep_moviehash'));
    expect(movieTarget.source.providerItemId, 'movie-src');

    final tvChapters = await fixture.binding.localChaptersLoader(
      _subject(601),
      <BangumiEpisodeEntry>[_entry(6011, sort: 1, title: '第一话')],
      null,
    );
    expect(tvChapters.single.chapterKey, streamWorkChapterKey(601, 6011));
    expect((await _resolve(fixture, 601, tvChapters.single))!.source.providerItemId,
        'tv-src');
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 600,
        chapterKey: tvChapters.single.chapterKey,
        sourceId: tvChapters.single.sources.single.sourceId,
        routeId: tvChapters.single.sources.single.routes.single.routeId,
      ),
      isNull,
    );
  });

  for (final numbers in [
    [2, 4, 9],
    [for (var i = 1; i <= 10; i++) i],
  ]) {
    test('S2 complete catalogue merges and reverses $numbers', () async {
      final fixture = await _Fixture.create();
      await fixture.seedEndpoint('ep-local');
      await fixture.seedSeries('root', bangumiId: 42);
      for (final n in numbers) {
        await fixture.seedSource(
          seriesId: 'root',
          episodeKey: 's02e$n',
          providerItemId: 'source$n',
          seasonNumber: 2,
          episodeNumber: n,
        );
      }
      final client = HttpBangumiSearchClient(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'total': 10,
              'data': [
                for (var n = 29; n <= 38; n++)
                  {'id': 100 + n, 'sort': n, 'type': 0, 'name': 'Ep$n'},
              ],
            }),
            200,
          ),
        ),
      );
      addTearDown(client.close);
      final model = await loadStreamWorkDetail(
        store: BangumiDiscoveryStore(client: client),
        subject: _subject(42, title: 'Show S2'),
        subjectDetail: BangumiSubjectDetail(
          subjectId: 42,
          date: '2026-01-10',
          name: 'Original',
        ),
        generation: 1,
        localChaptersLoader: fixture.binding.localChaptersLoader,
      );
      expect(model.allChapters, hasLength(10));
      for (final chapter in model.allChapters) {
        final n = chapter.episodeNumber! - 28;
        expect(chapter.catalogComplete, isTrue);
        expect(chapter.year, '2026');
        expect(chapter.originalTitle, 'Original');
        expect(chapter.seasonNumber, 2);
        expect(chapter.absoluteEpisodeNumber, 28 + n);
        expect(chapter.seasonEpisodeNumber, n);
        if (numbers.contains(n)) {
          final target = await _resolve(fixture, 42, chapter);
          expect(
            target!.logicalEpisodeKey,
            LogicalEpisodeKey('root', 's02e$n'),
          );
        } else {
          expect(chapter.sources, isEmpty);
        }
      }
    });
  }

  test('S1 excludes a lone S2E07 and combines verified roots', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    for (final root in ['one', 'two']) {
      await fixture.seedSeries(root, bangumiId: 42);
      await fixture.seedSource(
        seriesId: root,
        episodeKey: 's01e08',
        providerItemId: root,
        seasonNumber: 1,
        episodeNumber: 8,
        locator: '[$root] Show S01E08 1080p HEVC.mkv',
      );
    }
    await fixture.seedSource(
      seriesId: 'one',
      episodeKey: 's02e07',
      providerItemId: 'wrong',
      seasonNumber: 2,
      episodeNumber: 7,
    );
    final chapters = await fixture.binding.localChaptersLoader(
      _subject(42, title: 'Show S1'),
      [_entry(7, sort: 7), _entry(8, sort: 8)],
      null,
    );
    expect(chapters, hasLength(1));
    final row = chapters.single;
    expect(row.chapterKey, streamWorkChapterKey(42, 8));
    expect(row.sources, hasLength(2));
    expect(row.sources.map((s) => s.detailLabel).toSet(), hasLength(2));
    for (var i = 0; i < 2; i++) {
      final target = await _resolve(fixture, 42, row, sourceIndex: i);
      expect(
        target!.logicalEpisodeKey.resolvedSeriesId,
        target.source.providerItemId,
      );
    }
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 42,
        chapterKey: streamWorkChapterKey(42, 7),
        sourceId: row.sources.first.sourceId,
      ),
      isNull,
    );
  });

  test(
    'S2 binding accepts default S1 only until a second season appears',
    () async {
      final fixture = await _Fixture.create();
      await fixture.seedEndpoint('ep-local');
      await fixture.seedSeries('root', title: 'Show Season 2', bangumiId: 42);
      final subject = _subject(42, title: 'Show Season 2');
      for (final season in [1, 2]) {
        await fixture.seedSource(
          seriesId: 'root',
          episodeKey: 's0${season}e01',
          providerItemId: 'file$season',
          locator: 'disc$season/ep1.mkv',
          seasonNumber: season,
          episodeNumber: 1,
        );
        final chapters = await fixture.binding.localChaptersLoader(subject, [
          _entry(11),
        ], null);
        final row = chapters.single;
        expect(row.sources, hasLength(1));
        expect(
          (await _resolve(fixture, 42, row))!.logicalEpisodeKey,
          LogicalEpisodeKey('root', 's0${season}e01'),
        );
      }
    },
  );

  test('explicit S1 never appends a lone S2E07', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('one', bangumiId: 42);
    await fixture.seedSource(
      seriesId: 'one',
      episodeKey: 's02e07',
      providerItemId: 'wrong',
      seasonNumber: 2,
      episodeNumber: 7,
    );
    expect(
      await fixture.binding.localChaptersLoader(
        _subject(42, title: 'Show S1'),
        [_entry(7, sort: 7)],
        null,
      ),
      isEmpty,
    );
  });

  test('ambiguous duplicate episode numbers are not mapped to catalog chapters', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-mixed', title: 'Mixed', bangumiId: 300);
    await fixture.seedSource(
      seriesId: 'local-mixed',
      episodeKey: 's01e01',
      providerItemId: 'mixed-s1e1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: 'S1E1',
    );
    await fixture.seedSource(
      seriesId: 'local-mixed',
      episodeKey: 's02e01',
      providerItemId: 'mixed-s2e1',
      episodeNumber: 1,
      seasonNumber: 2,
      title: 'S2E1',
    );

    final chapters = await fixture.binding.localChaptersLoader(
      _subject(300),
      <BangumiEpisodeEntry>[_entry(3300, sort: 1, title: 'E1')],
      null,
    );
    expect(_chapter(chapters, streamWorkChapterKey(300, 3300)), isNull);
    expect(chapters.where((c) => c.chapterKey.startsWith('local:300:')), hasLength(2));
    expect(chapters.every((c) => c.chapterKey != streamWorkChapterKey(300, 3300)), isTrue);
  });

  test('merge projection is reversible and reverted override does not keep old playback', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-a', title: 'Base', bangumiId: 500);
    await fixture.seedSeries('local-b', title: 'Extra');
    await fixture.seedSource(
      seriesId: 'local-a',
      episodeKey: 's01e01',
      providerItemId: 'base-e1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: 'Base E1',
    );
    await fixture.seedSource(
      seriesId: 'local-b',
      episodeKey: 's01e02',
      providerItemId: 'extra-e2',
      episodeNumber: 2,
      seasonNumber: 1,
      title: 'Extra E2',
    );
    final override = await fixture.mergeSeries('local-b', 'local-a');

    final merged = await fixture.binding.localChaptersLoader(
      _subject(500),
      <BangumiEpisodeEntry>[
        _entry(5101, sort: 1, title: 'E1'),
        _entry(5102, sort: 2, title: 'E2'),
      ],
      null,
    );
    expect(merged, hasLength(2));
    final mergedSecond = _chapter(merged, streamWorkChapterKey(500, 5102))!;
    final mergedTarget = await _resolve(fixture, 500, mergedSecond);
    expect(mergedTarget!.logicalEpisodeKey,
        LogicalEpisodeKey('local-a', 's01e02'));
    expect(mergedTarget.source.providerItemId, 'extra-e2');

    await fixture.revertOverride(override.overrideId);
    final afterRevert = await fixture.binding.localChaptersLoader(
      _subject(500),
      <BangumiEpisodeEntry>[
        _entry(5101, sort: 1, title: 'E1'),
        _entry(5102, sort: 2, title: 'E2'),
      ],
      null,
    );
    expect(afterRevert, hasLength(1));
    expect(afterRevert.single.chapterKey, streamWorkChapterKey(500, 5101));
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 500,
        chapterKey: mergedSecond.chapterKey,
        sourceId: mergedSecond.sources.single.sourceId,
        routeId: mergedSecond.sources.single.routes.single.routeId,
      ),
      isNull,
    );
  });

  test('lost source, disabled endpoint and removed binding are not playable', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local');
    await fixture.seedSeries('local-lost', title: 'Lost', bangumiId: 700);
    final ref = await fixture.seedSource(
      seriesId: 'local-lost',
      episodeKey: 's01e01',
      providerItemId: 'lost-e1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: 'E1',
    );
    final catalog = <BangumiEpisodeEntry>[_entry(7100, sort: 1, title: 'E1')];
    final chapters = await fixture.binding.localChaptersLoader(
      _subject(700),
      catalog,
      null,
    );
    final chapter = chapters.single;
    expect(await _resolve(fixture, 700, chapter), isNotNull);

    await fixture.disableEndpoint('ep-local');
    final disabledChapters = await fixture.binding.localChaptersLoader(
      _subject(700),
      catalog,
      null,
    );
    expect(disabledChapters.single.sources.single.availability,
        SourceItemAvailability.disabled);
    expect(disabledChapters.single.preferredSourceId, isNull);
    expect(await _resolve(fixture, 700, disabledChapters.single), isNull);

    await fixture.repo.catalogTransaction((tx) => tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'ep-local',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'ep-local',
            baseUri: Uri.directory(p.join(fixture.root.path, 'media', 'ep-local')),
            enabled: true,
          ),
        ));
    await fixture.repo.catalogTransaction((tx) => tx.removeSourceItem(ref.key));
    final lostChapters = await fixture.binding.localChaptersLoader(
      _subject(700),
      catalog,
      null,
    );
    expect(lostChapters, hasLength(1));
    expect(lostChapters.single.sources, isEmpty);
    expect(
      await fixture.binding.resolvePlaybackTarget(
        subjectId: 700,
        chapterKey: chapter.chapterKey,
        sourceId: chapter.sources.single.sourceId,
        routeId: chapter.sources.single.routes.single.routeId,
      ),
      isNull,
    );

    await fixture.setBangumiId('local-lost', null);
    expect(
      await fixture.binding.localChaptersLoader(
        _subject(700),
        catalog,
        null,
      ),
      isEmpty,
    );
  });
}
