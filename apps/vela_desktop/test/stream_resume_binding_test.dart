import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_resume_binding.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

const String _secretLocator = 'secret-token/cdn.example.test/s01e01.mkv';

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

StreamIdentity _identity({
  required LogicalEpisodeKey episode,
  required SourceItemKey sourceKey,
  String? assetRevision = 'asset-r1',
  String? bindingRevision = 'bind-r1',
  String? part = 'part-main',
  bool trusted = false,
  String fingerprint = 'fp-r1',
}) =>
    StreamIdentity(
      episode: episode,
      sourceKey: sourceKey,
      assetRevision: assetRevision,
      bindingRevision: bindingRevision,
      part: part,
      timeline: trusted
          ? StreamTimelineEvidence(
              fingerprint: fingerprint,
              trackId: 'track-main',
              trusted: true,
            )
          : null,
    );

WorkPlaySourceViewData _ruleSource(
  String ruleId,
  String name, {
  bool available = true,
}) =>
    WorkPlaySourceViewData(
      sourceId: encodeStreamRuleSourceId(ruleId, '1'),
      displayName: name,
      availability: available
          ? SourceItemAvailability.available
          : SourceItemAvailability.offline,
      routes: <WorkPlayRouteViewData>[
        WorkPlayRouteViewData(
          routeId: 'stream-auto',
          label: '自动线路',
          available: available,
        ),
      ],
    );

WorkChapterViewData _chapter(
  String key, {
  String title = 'Episode',
  int? episodeNumber = 1,
  List<WorkPlaySourceViewData> sources = const <WorkPlaySourceViewData>[],
}) =>
    WorkChapterViewData(
      chapterKey: key,
      title: title,
      episodeNumber: episodeNumber,
      durationLabel: '24:00',
      sources: sources,
    );

Iterable<String?> _publicStrings(StreamWorkResumeProjection projection) sync* {
  yield projection.workId;
  yield projection.resume.chapterKey;
  yield projection.preferredSourceId;
  for (final chapter in projection.chapters) {
    yield chapter.chapterKey;
    yield chapter.title;
    yield chapter.durationLabel;
    yield chapter.preferredSourceId;
    yield chapter.preferredRouteId;
    for (final source in chapter.sources) {
      yield source.sourceId;
      yield source.displayName;
      yield source.detailLabel;
      for (final route in source.routes) {
        yield route.routeId;
        yield route.label;
        yield route.detailLabel;
      }
    }
  }
  for (final option in projection.options) {
    yield option.optionId;
    yield option.label;
    yield option.partKey;
    yield option.sourceId;
  }
}

Iterable<String?> _entryStrings(StreamResumeEntry entry) sync* {
  yield entry.workId;
  yield entry.chapterKey;
  yield entry.preferredSourceId;
  for (final option in entry.options) {
    yield option.optionId;
    yield option.label;
    yield option.partKey;
    yield option.sourceId;
  }
}

void _expectNoUrlLeak(Iterable<String?> values) {
  for (final value in values.whereType<String>()) {
    final lower = value.toLowerCase();
    expect(lower.contains('http://'), isFalse, reason: value);
    expect(lower.contains('https://'), isFalse, reason: value);
    expect(lower.contains('secret-token'), isFalse, reason: value);
    expect(lower.contains('cdn.example.test'), isFalse, reason: value);
    expect(lower.contains('s01e01.mkv'), isFalse, reason: value);
  }
}

final class _Fixture {
  _Fixture(this.root, this.dataDir, this.repo);

  final Directory root;
  final VelaDataDir dataDir;
  SqliteLibraryRepository repo;
  final DateTime now = DateTime.utc(2026, 12, 17, 10);
  int _sequence = 0;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('vela_stream_resume_');
    final dataDir = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': p.join(root.path, 'data'),
    });
    final repo = await SqliteLibraryRepository.open(dataDir);
    final fixture = _Fixture(root, dataDir, repo);
    addTearDown(() async {
      await fixture.repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    return fixture;
  }

  StreamLocalBinding localBinding() => StreamLocalBinding.repository(repo);

  StreamResumeBinding resumeBinding({
    StreamLocalBinding? local,
    BangumiDiscoveryStore? metadataStore,
    Future<SqliteLibraryRepository?> Function()? repositoryResolver,
  }) =>
      StreamResumeBinding(
        repositoryResolver: repositoryResolver ?? (() async => repo),
        localBinding: local ?? localBinding(),
        metadataStore: metadataStore,
      );

  Future<void> reopen() async {
    await repo.close();
    repo = await SqliteLibraryRepository.open(dataDir);
  }

  Future<void> seedSeries(
    String id, {
    String title = 'Show',
    int? bangumiId,
  }) async {
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: id,
          displayTitle: title,
          externalIds: <String, String>{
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
      final existing =
          (await tx.series()).where((s) => s.canonicalId == seriesId).single;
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
    String? locator,
  }) async {
    final ref = SourceItemRef(
      endpointId: endpointId,
      providerItemId: providerItemId,
      kind: MediaSourceKind.localFile,
      locator: locator ??
          p.join(root.path, 'media', endpointId, '$providerItemId.mkv'),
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
                directPlay: directPlay,
                seasonNumber: seasonNumber,
                episodeNumber: episodeNumber,
              ),
              metadata: EpisodeMetadataPatch(
                seriesCanonicalId: seriesId,
                episodeKey: episodeKey,
                title: title,
                seasonNumber: seasonNumber,
                episodeNumber: episodeNumber,
                durationMs: durationMs,
              ),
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

  Future<void> writeStreamProgress(
    StreamIdentity identity, {
    required int positionMs,
    int durationMs = 1440000,
    bool completed = false,
    DateTime? at,
    int revision = 1,
  }) async {
    final ok = await repo.writeStreamProgress(
      identity: identity,
      positionMs: positionMs,
      durationMs: durationMs,
      watchedMs: 30000,
      completed: completed,
      revision: revision,
      expectedRevision: 0,
      updatedAt: at ?? now,
    );
    expect(ok, isTrue);
  }
}

BangumiDiscoveryStore _catalogStore(Map<int, List<BangumiEpisodeEntry>> data) {
  final client = HttpBangumiSearchClient(
    client: MockClient((request) async {
      final subjectId = int.parse(request.url.queryParameters['subject_id']!);
      final episodes = data[subjectId] ?? const <BangumiEpisodeEntry>[];
      return http.Response.bytes(
        utf8.encode(jsonEncode(<String, Object?>{
          'total': episodes.length,
          'data': <Object?>[
            for (final episode in episodes)
              <String, Object?>{
                'id': episode.externalId,
                'type': episode.type,
                'sort': episode.rawSort,
                'name': episode.title,
                'name_cn': episode.title,
              },
          ],
        })),
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      );
    }),
  );
  return BangumiDiscoveryStore(client: client, clock: () => DateTime.utc(2026, 12, 17, 10));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('1200 chapters use one SQLite read with or without progress', () async {
    final fixture = await _Fixture.create();
    final binding = fixture.resumeBinding();
    final chapters = [
      for (var i = 1; i <= 1200; i++)
        _chapter('ep$i', episodeNumber: i, sources: [_ruleSource('r', 'R')]),
    ];
    for (final populated in [false, true]) {
      if (populated) {
        for (var i = 1; i <= 1200; i++) {
          await fixture.writeStreamProgress(
            _identity(
              episode: LogicalEpisodeKey('long', 'ep$i'),
              sourceKey: (endpointId: 'stream-rule:r', providerItemId: 'r'),
            ),
            positionMs: 75000,
            at: fixture.now.add(Duration(seconds: i == 1199 ? 1201 : i)),
          );
        }
      }
      final before = fixture.repo.streamProgressWorkReadCount;
      final result = await binding.resolveWorkDetail(workId: 'long', chapters: chapters);
      expect(fixture.repo.streamProgressWorkReadCount - before, 1);
      expect(result.chapters, hasLength(1200));
      expect(result.resume.chapterKey, populated ? 'ep1199' : null);
      expect(result.chapters.where((c) => c.progress != null), hasLength(populated ? 1200 : 0));
    }
  });

  test('persists v4 progress across restart and fixes detail selection', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('local-42', title: '作品', bangumiId: 42);
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: '本地第一话',
      durationMs: 1440000,
      locator: _secretLocator,
    );
    await fixture.seedSource(
      seriesId: 'local-42',
      episodeKey: 's01e02',
      providerItemId: 'a-ep2',
      episodeNumber: 2,
      seasonNumber: 1,
      title: '本地第二话',
      durationMs: 1440000,
    );
    final local = fixture.localBinding();
    final catalog = <BangumiEpisodeEntry>[
      _entry(101, sort: 1, title: '第一话', order: 0),
      _entry(102, sort: 2, title: '第二话', order: 1),
    ];
    final localChapters = await local.localChaptersLoader(
      _subject(42),
      catalog,
      null,
    );
    final first = localChapters
        .firstWhere((c) => c.chapterKey == streamWorkChapterKey(42, 101));
    final target = await local.resolvePlaybackTarget(
      subjectId: 42,
      chapterKey: first.chapterKey,
      sourceId: first.sources.single.sourceId,
      routeId: first.sources.single.routes.single.routeId,
    );
    expect(target, isNotNull);
    await fixture.writeStreamProgress(
      _identity(
        episode: target!.logicalEpisodeKey,
        sourceKey: target.source.key,
        assetRevision: 'asset-1',
        bindingRevision: 'bind-1',
      ),
      positionMs: 600000,
    );

    final metadataStore = _catalogStore(<int, List<BangumiEpisodeEntry>>{
      42: catalog,
    });
    final model = await loadStreamWorkDetail(
      store: metadataStore,
      subject: _subject(42),
      localChaptersLoader: local.localChaptersLoader,
      resumeLoader: fixture.resumeBinding(
        local: local,
        metadataStore: metadataStore,
      ).workResumeLoader,
    );
    expect(model.failureMessage, isNull);
    expect(model.selectedChapterKey, streamWorkChapterKey(42, 101));
    expect(model.resume.chapterKey, streamWorkChapterKey(42, 101));
    expect(model.resume.positionMs, 600000);
    expect(model.resume.durationMs, 1440000);
    expect(model.resume.knownCut, isTrue);
    expect(model.resume.nearbyPositionMs, isNull);
    final projectedFirst = model.chapterByKey(model.resume.chapterKey)!;
    expect(projectedFirst.isCurrent, isTrue);
    expect(projectedFirst.completed, isFalse);
    expect(projectedFirst.progress, closeTo(600000 / 1440000, 0.0001));
    expect(projectedFirst.preferredSourceId, first.sources.single.sourceId);
    final projectedSecond =
        model.chapterByKey(streamWorkChapterKey(42, 102))!;
    expect(projectedSecond.isCurrent, isFalse);
    expect(projectedSecond.progress, isNull);

    final detail = await fixture
        .resumeBinding(local: local)
        .resolveWorkDetail(
          subjectId: 42,
          workId: 'bangumi:42',
          chapters: localChapters,
        );
    _expectNoUrlLeak(<String?>[..._publicStrings(detail), model.workId]);
    expect(detail.state, StreamResumeState.ready);
    expect(detail.continueAttempt()?.startPositionMs, 600000);
    expect(detail.continueAttempt()?.explicitNearbyAttempt, isFalse);
    expect(detail.startFromBeginning().startPositionMs, 0);
    expect(detail.startFromBeginning().fromBeginning, isTrue);
    expect(detail.explicitNearbyAttempt().startPositionMs, 600000);
    expect(detail.explicitNearbyAttempt().explicitNearbyAttempt, isTrue);

    final cachedLocalEntry = await fixture
        .resumeBinding(local: local, metadataStore: metadataStore)
        .recentForWork(workId: 'local-42', subjectId: 42);
    expect(cachedLocalEntry, isNotNull);
    expect(cachedLocalEntry!.chapterKey, streamWorkChapterKey(42, 101));
    expect(cachedLocalEntry.positionMs, 600000);
    expect(cachedLocalEntry.state, StreamResumeState.ready);
    expect(cachedLocalEntry.continueAttempt()?.startPositionMs, 600000);

    await fixture.reopen();
    final reopenedLocal = fixture.localBinding();
    final reopenedChapters = await reopenedLocal.localChaptersLoader(
      _subject(42),
      catalog,
      null,
    );
    final reopened = await fixture
        .resumeBinding(local: reopenedLocal)
        .resolveWorkDetail(
          subjectId: 42,
          workId: 'bangumi:42',
          chapters: reopenedChapters,
        );
    expect(reopened.state, StreamResumeState.ready);
    expect(reopened.resume.chapterKey, streamWorkChapterKey(42, 101));
    expect(reopened.resume.positionMs, 600000);
    expect(reopened.resume.knownCut, isTrue);
    final reopenedFirst =
        reopened.chapters.firstWhere((c) => c.isCurrent);
    expect(reopenedFirst.progress, closeTo(600000 / 1440000, 0.0001));
  });

  test('multiple cuts require explicit safe option choice', () async {
    final fixture = await _Fixture.create();
    final workId = 'bangumi:42';
    final chapterKey = streamWorkChapterKey(42, 101);
    final chapters = <WorkChapterViewData>[
      _chapter(
        chapterKey,
        title: '第一话',
        sources: <WorkPlaySourceViewData>[
          _ruleSource('rule-a', '规则A'),
          _ruleSource('rule-b', '规则B'),
        ],
      ),
    ];
    final episode = LogicalEpisodeKey(workId, chapterKey);
    await fixture.writeStreamProgress(
      _identity(
        episode: episode,
        sourceKey: (endpointId: 'stream-rule:rule-a', providerItemId: 'rule-a'),
        assetRevision: 'asset-a',
        bindingRevision: 'bind-a',
        part: 'cut-a',
      ),
      positionMs: 100000,
      at: fixture.now.add(const Duration(minutes: 1)),
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: episode,
        sourceKey: (endpointId: 'stream-rule:rule-b', providerItemId: 'rule-b'),
        assetRevision: 'asset-b',
        bindingRevision: 'bind-b',
        part: 'cut-b',
      ),
      positionMs: 200000,
      at: fixture.now.add(const Duration(minutes: 2)),
    );
    final binding = fixture.resumeBinding();
    final projection = await binding.resolveWorkDetail(
      subjectId: 42,
      workId: workId,
      chapters: chapters,
    );
    _expectNoUrlLeak(_publicStrings(projection));
    expect(projection.state, StreamResumeState.requiresSelection);
    expect(projection.originalUnavailable, isFalse);
    expect(projection.options, hasLength(2));
    expect(projection.options.where((o) => o.preferred), hasLength(1));
    expect(projection.options.first.preferred, isTrue);
    expect(projection.options.first.positionMs, 200000);
    expect(projection.options.map((o) => o.label), containsAll(<String>['规则A', '规则B']));
    expect(projection.resume.chapterKey, chapterKey);
    expect(projection.resume.positionMs, 200000);
    expect(projection.resume.knownCut, isFalse);
    expect(projection.resume.nearbyPositionMs, 200000);
    expect(projection.continueAttempt(), isNull);

    final explicit = projection.chooseOption(
      projection.options
          .firstWhere((o) => o.label == '规则A')
          .optionId,
    );
    expect(explicit, isNotNull);
    expect(explicit!.startPositionMs, 100000);
    expect(explicit.knownCut, isTrue);
    expect(explicit.explicitNearbyAttempt, isFalse);
    expect(explicit.sourceId, encodeStreamRuleSourceId('rule-a', '1'));
    expect(projection.startFromBeginning().startPositionMs, 0);
    expect(projection.explicitNearbyAttempt().startPositionMs, 200000);
    expect(projection.explicitNearbyAttempt().explicitNearbyAttempt, isTrue);
  });

  test('old trusted timeline does not cover a newer source revision original', () async {
    final fixture = await _Fixture.create();
    final workId = 'bangumi:80';
    final chapterKey = streamWorkChapterKey(80, 801);
    final chapters = <WorkChapterViewData>[
      _chapter(
        chapterKey,
        title: '第一话',
        sources: <WorkPlaySourceViewData>[
          _ruleSource('rule-new', '新原版'),
        ],
      ),
    ];
    final episode = LogicalEpisodeKey(workId, chapterKey);
    final oldTimeline = _identity(
      episode: episode,
      sourceKey: (endpointId: 'stream-rule:rule-new', providerItemId: 'rule-new'),
      assetRevision: 'asset-old',
      bindingRevision: 'bind-old',
      part: 'cut-old',
      trusted: true,
      fingerprint: 'fp-old',
    );
    final newOriginal = _identity(
      episode: episode,
      sourceKey: (endpointId: 'stream-rule:rule-new', providerItemId: 'rule-new'),
      assetRevision: 'asset-new',
      bindingRevision: 'bind-new',
      part: 'cut-new',
    );
    await fixture.writeStreamProgress(
      oldTimeline,
      positionMs: 100000,
      at: fixture.now,
    );
    await fixture.writeStreamProgress(
      newOriginal,
      positionMs: 250000,
      at: fixture.now.add(const Duration(minutes: 2)),
    );

    final binding = fixture.resumeBinding();
    final projection = await binding.resolveWorkDetail(
      subjectId: 80,
      workId: workId,
      chapters: chapters,
    );
    _expectNoUrlLeak(_publicStrings(projection));
    expect(projection.state, StreamResumeState.requiresSelection);
    expect(projection.options, hasLength(2));
    expect(projection.options.first.preferred, isTrue);
    expect(projection.options.first.trustedTimeline, isFalse);
    expect(projection.options.first.positionMs, 250000);
    expect(projection.options.first.partKey, contains('cut-new'));
    expect(projection.options.first.sourceId, encodeStreamRuleSourceId('rule-new', '1'));
    final oldOption = projection.options.firstWhere((option) => option.trustedTimeline);
    expect(oldOption.preferred, isFalse);
    expect(oldOption.positionMs, 100000);
    expect(oldOption.partKey, contains('cut-old'));
    expect(projection.resume.positionMs, 250000);
    expect(projection.resume.knownCut, isFalse);
    expect(projection.continueAttempt(), isNull);
    final chosenNew = projection.chooseOption(projection.options.first.optionId);
    expect(chosenNew, isNotNull);
    expect(chosenNew!.startPositionMs, 250000);
    expect(chosenNew.knownCut, isTrue);
    final chosenOld = projection.chooseOption(oldOption.optionId);
    expect(chosenOld, isNotNull);
    expect(chosenOld!.startPositionMs, 100000);
    expect(chosenOld.knownCut, isTrue);

    final direct = await binding.recentForWork(workId: workId);
    expect(direct, isNotNull);
    expect(direct!.state, StreamResumeState.requiresSelection);
    expect(direct.options, hasLength(2));
    expect(direct.options.first.preferred, isTrue);
    expect(direct.options.first.trustedTimeline, isFalse);
    expect(direct.options.first.positionMs, 250000);
    expect(direct.options.any((option) => option.trustedTimeline), isTrue);
    expect(direct.continueAttempt(), isNull);
    _expectNoUrlLeak(_entryStrings(direct));
  });

  test('global recent uses bounded progress read without scanning library catalog', () async {
    final fixture = await _Fixture.create();
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('ghost-work', 's01e01'),
        sourceKey: (
          endpointId: 'stream-rule:ghost',
          providerItemId: 'ghost'
        ),
        assetRevision: 'asset-ghost',
        bindingRevision: 'bind-ghost',
        part: 'ghost-part',
        trusted: true,
        fingerprint: 'fp-ghost',
      ),
      positionMs: 444000,
      at: fixture.now,
    );
    final entries = await fixture.resumeBinding().recentContinueWatching(
      limit: 5,
    );
    expect(entries, hasLength(1));
    expect(entries.single.workId, 'ghost-work');
    expect(entries.single.chapterKey, 's01e01');
    expect(entries.single.positionMs, 444000);
    expect(entries.single.state, StreamResumeState.ready);
    expect(entries.single.options.single.trustedTimeline, isTrue);
    expect(entries.single.continueAttempt()?.startPositionMs, 444000);
    _expectNoUrlLeak(_entryStrings(entries.single));
  });

  test('trusted timeline is preferred and exposes ready resume parameters', () async {
    final fixture = await _Fixture.create();
    final workId = 'bangumi:43';
    final chapterKey = streamWorkChapterKey(43, 201);
    final chapters = <WorkChapterViewData>[
      _chapter(
        chapterKey,
        title: '第一话',
        sources: <WorkPlaySourceViewData>[
          _ruleSource('rule-a', '规则A'),
        ],
      ),
    ];
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey(workId, chapterKey),
        sourceKey: (endpointId: 'stream-rule:rule-a', providerItemId: 'rule-a'),
        assetRevision: 'asset-t',
        bindingRevision: 'bind-t',
        part: 'timeline-part',
        trusted: true,
        fingerprint: 'timeline-fp',
      ),
      positionMs: 400000,
    );
    final projection = await fixture.resumeBinding().resolveWorkDetail(
      subjectId: 43,
      workId: workId,
      chapters: chapters,
    );
    expect(projection.state, StreamResumeState.ready);
    expect(projection.options.single.trustedTimeline, isTrue);
    expect(projection.options.single.label, '可信时间线');
    expect(projection.resume.knownCut, isTrue);
    expect(projection.resume.positionMs, 400000);
    expect(projection.continueAttempt()?.startPositionMs, 400000);
    expect(projection.continueAttempt()?.knownCut, isTrue);
    expect(projection.options.single.sourceId, isNull);
    expect(projection.preferredSourceId, isNull);
    expect(projection.chapters.single.preferredSourceId, isNull);
  });

  test('revoked local identity progress does not project onto the work', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('local-revoke', title: '作品', bangumiId: 42);
    final source = await fixture.seedSource(
      seriesId: 'local-revoke',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    final local = fixture.localBinding();
    final catalog = <BangumiEpisodeEntry>[
      _entry(101, sort: 1, title: '第一话'),
    ];
    final before = await local.localChaptersLoader(_subject(42), catalog, null);
    expect(before, hasLength(1));
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('local-revoke', 's01e01'),
        sourceKey: source.key,
      ),
      positionMs: 720000,
    );

    await fixture.setBangumiId('local-revoke', null);
    final after = await local.localChaptersLoader(_subject(42), catalog, null);
    expect(after, isEmpty);
    final projection = await fixture
        .resumeBinding(local: local)
        .resolveWorkDetail(
          subjectId: 42,
          workId: 'bangumi:42',
          chapters: <WorkChapterViewData>[
            _chapter(streamWorkChapterKey(42, 101), title: '第一话'),
          ],
        );
    expect(projection.state, StreamResumeState.none);
    expect(projection.resume.hasProgress, isFalse);
    expect(projection.chapters.single.progress, isNull);
    expect(projection.chapters.single.completed, isFalse);
  });

  test('unavailable original requires explicit nearby or restart and never cross-plays', () async {
    final fixture = await _Fixture.create();
    final workId = 'bangumi:52';
    final chapterKey = streamWorkChapterKey(52, 301);
    final chapters = <WorkChapterViewData>[
      _chapter(
        chapterKey,
        title: '第一话',
        sources: <WorkPlaySourceViewData>[
          _ruleSource('rule-a', '规则A'),
        ],
      ),
    ];
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey(workId, chapterKey),
        sourceKey: (
          endpointId: 'stream-rule:rule-removed',
          providerItemId: 'rule-removed'
        ),
        assetRevision: 'asset-removed',
        bindingRevision: 'bind-removed',
      ),
      positionMs: 510000,
    );
    final binding = fixture.resumeBinding();
    final projection = await binding.resolveWorkDetail(
      subjectId: 52,
      workId: workId,
      chapters: chapters,
    );
    expect(projection.state, StreamResumeState.requiresSelection);
    expect(projection.originalUnavailable, isTrue);
    expect(projection.resume.knownCut, isFalse);
    expect(projection.resume.positionMs, 510000);
    expect(projection.resume.nearbyPositionMs, 510000);
    expect(projection.continueAttempt(), isNull);
    expect(projection.options, hasLength(1));
    expect(projection.options.single.available, isFalse);
    expect(projection.chooseOption(projection.options.single.optionId), isNull);
    expect(projection.startFromBeginning().startPositionMs, 0);
    expect(projection.startFromBeginning().explicitNearbyAttempt, isFalse);
    expect(projection.explicitNearbyAttempt().startPositionMs, 510000);
    expect(projection.explicitNearbyAttempt().explicitNearbyAttempt, isTrue);
    expect(projection.chapters.single.isCurrent, isTrue);
  });

  test('offline source and offline repository still keep pure local resume', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('local-54', title: '作品', bangumiId: 54);
    await fixture.seedSource(
      seriesId: 'local-54',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: '离线第一话',
      durationMs: 1440000,
    );
    await fixture.setProgress(
      'local-54',
      's01e01',
      durationMs: 1440000,
      positionMs: 500000,
    );
    final local = fixture.localBinding();
    final catalog = <BangumiEpisodeEntry>[
      _entry(541, sort: 1, title: '第一话'),
    ];
    final chapters = await local.localChaptersLoader(_subject(54), catalog, null);
    final offlineBinding = fixture.resumeBinding(
      local: local,
      repositoryResolver: () async => null,
    );
    final projection = await offlineBinding.resolveWorkDetail(
      subjectId: 54,
      workId: 'bangumi:54',
      chapters: chapters,
    );
    expect(projection.state, StreamResumeState.ready);
    expect(projection.resume.positionMs, 500000);
    expect(projection.resume.knownCut, isTrue);
    expect(projection.chapters.single.completed, isFalse);
    expect(projection.continueAttempt()?.startPositionMs, 500000);
    expect(projection.options.single.available, isTrue);

    await fixture.repo.catalogTransaction((tx) async {
      final endpoint = (await tx.endpoints())
          .where((e) => e.endpointId == 'ep-local')
          .single;
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: endpoint.endpointId,
          kind: endpoint.kind,
          protocol: endpoint.protocol,
          displayName: endpoint.displayName,
          baseUri: endpoint.baseUri,
          enabled: false,
        ),
      );
    });
    final disabledChapters =
        await local.localChaptersLoader(_subject(54), catalog, null);
    final disabledProjection =
        await fixture.resumeBinding(local: local).resolveWorkDetail(
              subjectId: 54,
              workId: 'bangumi:54',
              chapters: disabledChapters,
            );
    expect(disabledProjection.state, StreamResumeState.requiresSelection);
    expect(disabledProjection.originalUnavailable, isTrue);
    expect(disabledProjection.continueAttempt(), isNull);
    expect(disabledProjection.resume.knownCut, isFalse);
    expect(disabledProjection.resume.nearbyPositionMs, 500000);
    expect(disabledProjection.explicitNearbyAttempt().explicitNearbyAttempt,
        isTrue);
    expect(disabledProjection.startFromBeginning().startPositionMs, 0);
  });

  test('pure local progress projects chapter completion and resume without online sources',
      () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('local-50', title: '作品', bangumiId: 50);
    await fixture.seedSource(
      seriesId: 'local-50',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      title: '本地第一话',
      durationMs: 1440000,
      locator: _secretLocator,
    );
    await fixture.seedSource(
      seriesId: 'local-50',
      episodeKey: 's01e02',
      providerItemId: 'a-ep2',
      episodeNumber: 2,
      seasonNumber: 1,
      title: '本地第二话',
      durationMs: 1440000,
    );
    await fixture.seedSource(
      seriesId: 'local-50',
      episodeKey: 's01e03',
      providerItemId: 'a-ep3',
      episodeNumber: 3,
      seasonNumber: 1,
      title: '本地第三话',
      durationMs: 1440000,
    );
    await fixture.setProgress(
      'local-50',
      's01e01',
      durationMs: 1440000,
      positionMs: 500000,
    );
    await fixture.setProgress(
      'local-50',
      's01e02',
      durationMs: 1440000,
      positionMs: 1440000,
      completed: true,
    );
    final local = fixture.localBinding();
    final catalog = <BangumiEpisodeEntry>[
      _entry(501, sort: 1, title: '第一话', order: 0),
      _entry(502, sort: 2, title: '第二话', order: 1),
      _entry(503, sort: 3, title: '第三话', order: 2),
    ];
    final metadataStore = _catalogStore(<int, List<BangumiEpisodeEntry>>{
      50: catalog,
    });
    final model = await loadStreamWorkDetail(
      store: metadataStore,
      subject: _subject(50),
      localChaptersLoader: local.localChaptersLoader,
      resumeLoader: fixture.resumeBinding(
        local: local,
        metadataStore: metadataStore,
      ).workResumeLoader,
    );
    expect(model.failureMessage, isNull);
    expect(model.resume.chapterKey, streamWorkChapterKey(50, 501));
    expect(model.resume.positionMs, 500000);
    expect(model.resume.knownCut, isTrue);
    expect(model.selectedChapterKey, streamWorkChapterKey(50, 501));
    final first = model.chapterByKey(streamWorkChapterKey(50, 501))!;
    final second = model.chapterByKey(streamWorkChapterKey(50, 502))!;
    final third = model.chapterByKey(streamWorkChapterKey(50, 503))!;
    expect(first.progress, closeTo(500000 / 1440000, 0.0001));
    expect(first.completed, isFalse);
    expect(first.isCurrent, isTrue);
    expect(second.completed, isTrue);
    expect(second.isCurrent, isFalse);
    expect(third.progress, isNull);
    expect(third.completed, isFalse);
    expect(third.isCurrent, isFalse);
    expect(model.allChapters.every((c) => c.sources.every((s) => s.isLocal)),
        isTrue);
    final detail = await fixture.resumeBinding(local: local).resolveWorkDetail(
      subjectId: 50,
      workId: 'bangumi:50',
      chapters: model.allChapters.toList(),
    );
    _expectNoUrlLeak(_publicStrings(detail));
    expect(detail.state, StreamResumeState.ready);
    final entry = await fixture.resumeBinding(local: local).recentForWork(
      workId: 'bangumi:50',
      subjectId: 50,
      chapters: model.allChapters.toList(),
    );
    expect(entry, isNotNull);
    _expectNoUrlLeak(_entryStrings(entry!));
    expect(entry.toWorkResumeViewData().knownCut, isTrue);
    expect(entry.toWorkResumeViewData().positionMs, 500000);
    expect(entry.continueAttempt()?.startPositionMs, 500000);
    final globalEntries =
        await fixture.resumeBinding(local: local).recentContinueWatching(
      works: <StreamResumeWorkContext>[
        StreamResumeWorkContext(
          workId: 'bangumi:50',
          subjectId: 50,
          chapters: model.allChapters.toList(),
        ),
      ],
    );
    expect(globalEntries, hasLength(1));
    expect(globalEntries.single.workId, 'bangumi:50');
    expect(globalEntries.single.chapterKey, streamWorkChapterKey(50, 501));
    expect(globalEntries.single.positionMs, 500000);
    _expectNoUrlLeak(_entryStrings(globalEntries.single));
  });

  test('wrong season and mismatched work id never inherit progress', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('local-60', title: '同名作品', bangumiId: 60);
    await fixture.seedSeries('local-61', title: '同名作品', bangumiId: 61);
    final source61 = await fixture.seedSource(
      seriesId: 'local-61',
      episodeKey: 's01e01',
      providerItemId: 'a-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    await fixture.seedSource(
      seriesId: 'local-60',
      episodeKey: 's01e01',
      providerItemId: 'b-ep1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('local-61', 's01e01'),
        sourceKey: source61.key,
      ),
      positionMs: 730000,
    );
    final local = fixture.localBinding();
    final catalog = <BangumiEpisodeEntry>[
      _entry(601, sort: 1, title: '第一话'),
    ];
    final chapters60 = await local.localChaptersLoader(_subject(60), catalog, null);
    final chapters61 = await local.localChaptersLoader(_subject(61), catalog, null);
    final binding = fixture.resumeBinding(local: local);
    final wrongSeason = await binding.resolveWorkDetail(
      subjectId: 60,
      workId: 'bangumi:60',
      chapters: chapters60,
    );
    expect(wrongSeason.state, StreamResumeState.none);
    expect(wrongSeason.resume.hasProgress, isFalse);
    expect(wrongSeason.chapters.single.progress, isNull);
    final mismatch = await binding.resolveWorkDetail(
      subjectId: 60,
      workId: 'bangumi:61',
      chapters: chapters60,
    );
    expect(mismatch.state, StreamResumeState.none);
    expect(mismatch.resume.hasProgress, isFalse);
    final rightSeason = await binding.resolveWorkDetail(
      subjectId: 61,
      workId: 'bangumi:61',
      chapters: chapters61,
    );
    expect(rightSeason.state, StreamResumeState.ready);
    expect(rightSeason.resume.positionMs, 730000);
    expect(rightSeason.resume.chapterKey, streamWorkChapterKey(61, 601));
  });

  test('different chapters sharing the same source address stay isolated', () async {
    final fixture = await _Fixture.create();
    final workId = 'bangumi:70';
    final key101 = streamWorkChapterKey(70, 701);
    final key102 = streamWorkChapterKey(70, 702);
    final sharedSource = _ruleSource('same-address', '同地址来源');
    final chapters = <WorkChapterViewData>[
      _chapter(key101, title: '第一话', sources: [sharedSource]),
      _chapter(key102, title: '第二话', episodeNumber: 2, sources: [sharedSource]),
    ];
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey(workId, key101),
        sourceKey: (
          endpointId: 'stream-rule:same-address',
          providerItemId: 'same-address'
        ),
        assetRevision: 'same-asset',
        bindingRevision: 'same-bind',
        part: 'same-part',
      ),
      positionMs: 111000,
      at: fixture.now.add(const Duration(minutes: 1)),
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey(workId, key102),
        sourceKey: (
          endpointId: 'stream-rule:same-address',
          providerItemId: 'same-address'
        ),
        assetRevision: 'same-asset',
        bindingRevision: 'same-bind',
        part: 'same-part',
      ),
      positionMs: 222000,
      at: fixture.now.add(const Duration(minutes: 2)),
    );
    final projection = await fixture.resumeBinding().resolveWorkDetail(
      subjectId: 70,
      workId: workId,
      chapters: chapters,
    );
    final first = projection.chapters.firstWhere((c) => c.chapterKey == key101);
    final second = projection.chapters.firstWhere((c) => c.chapterKey == key102);
    expect(first.progress, closeTo(111000 / 1440000, 0.0001));
    expect(second.progress, closeTo(222000 / 1440000, 0.0001));
    expect(projection.resume.chapterKey, key102);
    expect(projection.resume.positionMs, 222000);
    expect(second.isCurrent, isTrue);
    expect(first.isCurrent, isFalse);
  });

  test('global recent continue watching uses repository queries safely', () async {
    final fixture = await _Fixture.create();
    await fixture.seedEndpoint('ep-local', name: '本地目录');
    await fixture.seedSeries('work-a', title: 'A');
    await fixture.seedSeries('work-b', title: 'B');
    await fixture.seedSeries('work-done', title: 'Done');
    final sourceA = await fixture.seedSource(
      seriesId: 'work-a',
      episodeKey: 's01e01',
      providerItemId: 'a-1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    final sourceB = await fixture.seedSource(
      seriesId: 'work-b',
      episodeKey: 's01e01',
      providerItemId: 'b-1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    final sourceDone = await fixture.seedSource(
      seriesId: 'work-done',
      episodeKey: 's01e01',
      providerItemId: 'd-1',
      episodeNumber: 1,
      seasonNumber: 1,
      durationMs: 1440000,
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('work-a', 's01e01'),
        sourceKey: sourceA.key,
      ),
      positionMs: 300000,
      at: fixture.now.add(const Duration(minutes: 1)),
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('work-b', 's01e01'),
        sourceKey: sourceB.key,
      ),
      positionMs: 400000,
      at: fixture.now.add(const Duration(minutes: 2)),
    );
    await fixture.writeStreamProgress(
      _identity(
        episode: LogicalEpisodeKey('work-done', 's01e01'),
        sourceKey: sourceDone.key,
      ),
      positionMs: 1440000,
      durationMs: 1440000,
      completed: true,
      at: fixture.now.add(const Duration(minutes: 3)),
    );
    final binding = fixture.resumeBinding();
    final entries = await binding.recentContinueWatching();
    expect(entries.map((e) => e.workId).toList(), <String>['work-b', 'work-a']);
    expect(entries.every((e) => e.state == StreamResumeState.ready), isTrue);
    expect(entries.every((e) => e.options.single.available), isTrue);
    expect(entries.first.positionMs, 400000);
    expect(entries.first.toWorkResumeViewData().positionMs, 400000);
    expect(entries.first.continueAttempt()?.startPositionMs, 400000);
    for (final entry in entries) {
      _expectNoUrlLeak(_entryStrings(entry));
    }
    final perWork = await binding.recentForWork(workId: 'work-a');
    expect(perWork, isNotNull);
    expect(perWork!.positionMs, 300000);
    final contextEntry = await binding.recentForWork(
      workId: 'work-b',
      subjectId: 70,
      chapters: const <WorkChapterViewData>[],
    );
    expect(contextEntry, isNotNull);
    expect(contextEntry!.positionMs, 400000);
  });

  test(
    'stream play request provider keys resolve the enabled stream rule by endpoint',
    () async {
      final fixture = await _Fixture.create();
      final workId = 'bangumi:90';
      final chapterKey = streamWorkChapterKey(90, 901);
      final chapter = WorkChapterViewData(
        chapterKey: chapterKey,
        title: '第一话',
        stillUrl: 'https://example.test/still.jpg',
        thumbnailFile: File('thumb.jpg'),
        catalogComplete: true,
        absoluteEpisodeNumber: 49,
        seasonEpisodeNumber: 1,
        sources: <WorkPlaySourceViewData>[
          _ruleSource('xpath-miss', 'xpath-miss'),
        ],
      );
      final episode = LogicalEpisodeKey(workId, chapterKey);
      await fixture.writeStreamProgress(
        _identity(
          episode: episode,
          sourceKey: (
            endpointId: 'stream-rule:xpath-miss',
            providerItemId: 'stream:aba4e410a3c8a4bf21620b9d',
          ),
          assetRevision: 'asset-xpath',
          bindingRevision: 'bind-xpath',
          part: 'part-xpath',
        ),
        positionMs: 23300,
      );
      final binding = fixture.resumeBinding();
      final projection = await binding.resolveWorkDetail(
        subjectId: 90,
        workId: workId,
        chapters: <WorkChapterViewData>[chapter],
      );
      expect(projection.state, StreamResumeState.ready);
      expect(projection.resume.knownCut, isTrue);
      expect(projection.toEntry().toWorkResumeViewData().knownCut, isTrue);
      expect(projection.resume.positionMs, 23300);
      final projected = projection.chapters.single;
      expect(projected.resumePreferredRuleId, 'xpath-miss');
      expect(projected.stillUrl, chapter.stillUrl);
      expect(projected.thumbnailFile, same(chapter.thumbnailFile));
      expect(projected.catalogComplete, isTrue);
      expect(projected.absoluteEpisodeNumber, 49);
      expect(projected.seasonEpisodeNumber, 1);
      expect(
        projection.preferredSourceId,
        encodeStreamRuleSourceId('xpath-miss', '1'),
      );
      expect(projection.options, hasLength(1));
      expect(projection.options.single.available, isTrue);
      expect(projection.options.single.label, 'xpath-miss');
      expect(projection.continueAttempt()?.startPositionMs, 23300);
      expect(projection.continueAttempt()!.sourceId, isNull);
      expect(projection.continueAttempt()!.resumePreferredRuleId, 'xpath-miss');

      final disabled = await binding.resolveWorkDetail(
        subjectId: 90,
        workId: workId,
        chapters: <WorkChapterViewData>[
          _chapter(
            chapterKey,
            title: '第一话',
            sources: <WorkPlaySourceViewData>[
              _ruleSource('xpath-miss', 'xpath-miss', available: false),
            ],
          ),
        ],
      );
      expect(disabled.state, StreamResumeState.requiresSelection);
      expect(disabled.resume.knownCut, isFalse);
      expect(disabled.toEntry().toWorkResumeViewData().knownCut, isFalse);
      expect(disabled.originalUnavailable, isTrue);
      expect(disabled.options.single.available, isFalse);
      expect(disabled.continueAttempt(), isNull);
      expect(disabled.explicitNearbyAttempt().startPositionMs, 23300);

      final pendingWorkId = 'bangumi:91';
      final pendingChapterKey = streamWorkChapterKey(91, 911);
      await fixture.writeStreamProgress(
        _identity(
          episode: LogicalEpisodeKey(pendingWorkId, pendingChapterKey),
          sourceKey: (
            endpointId: 'stream-rule:xpath-miss',
            providerItemId: 'pending:aba4e410a3c8a4bf21620b9d',
          ),
          assetRevision: 'asset-pending',
          bindingRevision: 'bind-pending',
          part: 'part-pending',
        ),
        positionMs: 18000,
      );
      final pending = await binding.resolveWorkDetail(
        subjectId: 91,
        workId: pendingWorkId,
        chapters: <WorkChapterViewData>[
          _chapter(
            pendingChapterKey,
            title: '第一话',
            sources: <WorkPlaySourceViewData>[
              _ruleSource('xpath-miss', 'xpath-miss'),
            ],
          ),
        ],
      );
      expect(pending.state, StreamResumeState.ready);
      expect(pending.resume.knownCut, isTrue);
      expect(pending.resume.positionMs, 18000);

      await fixture.writeStreamProgress(
        _identity(
          episode: episode,
          sourceKey: (
            endpointId: 'stream-rule:xpath-miss',
            providerItemId: 'stream:second-cut-digest',
          ),
          assetRevision: 'asset-xpath-2',
          bindingRevision: 'bind-xpath-2',
          part: 'part-xpath-2',
        ),
        positionMs: 30000,
        at: fixture.now.add(const Duration(minutes: 2)),
      );
      final multi = await binding.resolveWorkDetail(
        subjectId: 90,
        workId: workId,
        chapters: <WorkChapterViewData>[chapter],
      );
      expect(multi.state, StreamResumeState.requiresSelection);
      expect(multi.resume.knownCut, isFalse);
      expect(multi.options, hasLength(2));
      expect(multi.options.every((option) => option.available), isTrue);
      expect(multi.continueAttempt(), isNull);
    },
  );
}
