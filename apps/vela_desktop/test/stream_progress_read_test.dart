import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));
final DateTime _t2 = _t0.add(const Duration(minutes: 2));
final DateTime _t3 = _t0.add(const Duration(minutes: 3));
final DateTime _t4 = _t0.add(const Duration(minutes: 4));

StreamIdentity _identity({
  String series = 'work:a',
  String episode = 's01e01',
  String endpoint = 'endpoint:local',
  String item = 'item:1',
  String? assetRevision = 'asset-r1',
  String? bindingRevision = 'bind-r1',
  String? part = 'part-main',
  bool trusted = false,
  String fingerprint = 'fp-1',
  bool conflicted = false,
  bool revoked = false,
}) =>
    StreamIdentity(
      episode: LogicalEpisodeKey(series, episode),
      sourceKey: (endpointId: endpoint, providerItemId: item),
      assetRevision: assetRevision,
      bindingRevision: bindingRevision,
      part: part,
      timeline: StreamTimelineEvidence(
        fingerprint: fingerprint,
        trackId: 'track-1',
        trusted: trusted,
      ),
      conflicted: conflicted,
      revoked: revoked,
    );

String _partKey(StreamIdentity identity) =>
    StreamProgressPartition.fromIdentity(identity).partKey;

String _fingerprint(StreamProgress progress) => <Object?>[
      progress.workId,
      progress.chapterKey,
      progress.timelineKind.dbValue,
      progress.timelineRef,
      progress.partKey,
      progress.bindingRevision,
      progress.positionMs,
      progress.durationMs,
      progress.watchedMs,
      progress.completed,
      progress.revision,
      progress.updatedAt.toUtc().toIso8601String(),
    ].join('|');

Iterable<String> _publicStrings(StreamProgress progress) sync* {
  yield progress.workId;
  yield progress.chapterKey;
  yield progress.timelineKind.dbValue;
  yield progress.timelineRef;
  yield progress.partKey;
  yield progress.bindingRevision ?? '';
  yield progress.timelineFingerprint ?? '';
  yield progress.sourceEndpointId ?? '';
  yield progress.sourceProviderItemId ?? '';
  yield progress.assetRevision ?? '';
}

final class _Fixture {
  _Fixture(this.root, this.data, this.repo);

  final Directory root;
  final VelaDataDir data;
  SqliteLibraryRepository repo;
  int _sequence = 0;

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('vela-stream-progress-');
    final data = VelaDataDir.resolve(<String, String>{
      'LOCALAPPDATA': p.join(root.path, 'data'),
    });
    final repo = await SqliteLibraryRepository.open(data);
    final fixture = _Fixture(root, data, repo);
    addTearDown(() async {
      await fixture.repo.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    return fixture;
  }

  Future<void> reopen() async {
    await repo.close();
    repo = await SqliteLibraryRepository.open(data);
  }

  Future<void> write(
    StreamIdentity identity, {
    required int positionMs,
    int durationMs = 1000000,
    bool completed = false,
    int revision = 1,
    int expectedRevision = 0,
    DateTime? at,
  }) async {
    final ok = await repo.writeStreamProgress(
      identity: identity,
      positionMs: positionMs,
      durationMs: durationMs,
      watchedMs: positionMs,
      completed: completed,
      revision: revision,
      expectedRevision: expectedRevision,
      updatedAt: at ?? _t0,
    );
    expect(ok, isTrue);
  }

  Future<SourceItemRef> seedSourceWithLocator({
    required String seriesId,
    required String episodeKey,
    required String providerItemId,
    required String locator,
  }) async {
    const endpointId = 'ep-local';
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(
        LibrarySeriesRecord(
          canonicalId: seriesId,
          displayTitle: 'Privacy',
          createdAt: _t0,
          updatedAt: _t0,
        ),
      );
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: endpointId,
          kind: MediaSourceKind.localFile,
          protocol: MediaSourceProtocol.localDirectory,
          displayName: '本地目录',
          baseUri: Uri.directory(p.join(root.path, 'media')),
          enabled: true,
        ),
      );
      final ref = SourceItemRef(
        endpointId: endpointId,
        providerItemId: providerItemId,
        kind: MediaSourceKind.localFile,
        locator: locator,
        seriesCanonicalId: seriesId,
        episodeKey: episodeKey,
      );
      await tx.applyScanBatch(
        LibraryScanBatch(
          endpointId: endpointId,
          scanSessionId: 'scan-${++_sequence}',
          items: <LibraryScanItem>[
            (
              item: ref,
              facts: SourceItemFacts(
                sourceKey: ref.key,
                availability: SourceItemAvailability.available,
                container: 'mkv',
                directPlay: true,
                seasonNumber: 1,
                episodeNumber: 1,
              ),
              metadata: EpisodeMetadataPatch(
                seriesCanonicalId: seriesId,
                episodeKey: episodeKey,
                title: 'Episode',
                seasonNumber: 1,
                episodeNumber: 1,
                durationMs: 1000000,
              ),
            ),
          ],
        ),
      );
    });
    return (await repo.readCatalogSnapshot((view) => view.sourceItems()))
        .singleWhere((item) => item.providerItemId == providerItemId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('recent read preserves mixed cuts, parts, and recency pagination', () async {
    final fixture = await _Fixture.create();
    final oldTimeline = _identity(
      part: 'part-old-timeline',
      trusted: true,
      fingerprint: 'fp-old-timeline',
    );
    final sourceA = _identity(part: 'part-a', assetRevision: 'asset-a');
    final sourceB = _identity(part: 'part-b', assetRevision: 'asset-b');
    final otherWork = _identity(
      series: 'work:b',
      episode: 's02e01',
      item: 'item:2',
      part: 'part-other',
    );
    await fixture.write(oldTimeline, positionMs: 100000, at: _t0);
    await fixture.write(sourceA, positionMs: 110000, at: _t1);
    await fixture.write(otherWork, positionMs: 120000, at: _t2);
    await fixture.write(sourceB, positionMs: 130000, at: _t3);

    final firstPage = await fixture.repo.listRecentStreamProgress(
      limit: 2,
      offset: 0,
    );
    final secondPage = await fixture.repo.listRecentStreamProgress(
      limit: 2,
      offset: 2,
    );
    final thirdPage = await fixture.repo.listRecentStreamProgress(
      limit: 2,
      offset: 4,
    );
    expect(firstPage, hasLength(2));
    expect(secondPage, hasLength(2));
    expect(thirdPage, isEmpty);
    expect(
      <StreamProgress>[
        ...firstPage,
        ...secondPage,
      ].map((progress) => progress.positionMs).toList(),
      <int>[130000, 120000, 110000, 100000],
    );
    expect(
      <StreamProgress>[
        ...firstPage,
        ...secondPage,
      ].map((progress) => progress.partKey).toList(),
      <String>[
        _partKey(sourceB),
        _partKey(otherWork),
        _partKey(sourceA),
        _partKey(oldTimeline),
      ],
    );
    expect(secondPage.last.timelineKind, StreamProgressTimelineKind.timeline);
    expect(
      firstPage.first.timelineKind,
      StreamProgressTimelineKind.sourceRevision,
    );
  });

  test('per-work read preserves all cuts and parts and isolates chapters', () async {
    final fixture = await _Fixture.create();
    final timeline = _identity(
      part: 'part-timeline',
      trusted: true,
      fingerprint: 'fp-work',
    );
    final sourceA = _identity(part: 'part-a', item: 'item:a', assetRevision: 'asset:a');
    final sourceB = _identity(part: 'part-b', item: 'item:b', assetRevision: 'asset:b');
    final secondChapter = _identity(
      episode: 's01e02',
      part: 'part-second',
      item: 'item:second',
    );
    final otherWork = _identity(
      series: 'work:c',
      episode: 's01e01',
      part: 'part-c',
      item: 'item:c',
    );
    await fixture.write(timeline, positionMs: 100000, at: _t0);
    await fixture.write(sourceA, positionMs: 110000, at: _t1);
    await fixture.write(sourceB, positionMs: 120000, at: _t2);
    await fixture.write(secondChapter, positionMs: 130000, at: _t3);
    await fixture.write(otherWork, positionMs: 140000, at: _t4);

    final all = await fixture.repo.listStreamProgressForWork('work:a');
    expect(all, hasLength(4));
    expect(
      all.map((progress) => progress.positionMs).toList(),
      <int>[130000, 120000, 110000, 100000],
    );
    expect(
      all.take(3).map((progress) => progress.partKey).toList(),
      <String>[
        _partKey(secondChapter),
        _partKey(sourceB),
        _partKey(sourceA),
      ],
    );
    expect(all.last.chapterKey, 's01e01');

    final firstChapter = await fixture.repo.listStreamProgressForWork(
      'work:a',
      chapterKey: 's01e01',
    );
    expect(firstChapter, hasLength(3));
    expect(firstChapter.every((progress) => progress.chapterKey == 's01e01'),
        isTrue);
    expect(
      (await fixture.repo.listStreamProgressForWork(
        'work:a',
        chapterKey: 's99e99',
      )),
      isEmpty,
    );
    expect(await fixture.repo.listStreamProgressForWork('work:c'), hasLength(1));

    final page1 = await fixture.repo.listStreamProgressForWork(
      'work:a',
      limit: 2,
      offset: 0,
    );
    final page2 = await fixture.repo.listStreamProgressForWork(
      'work:a',
      limit: 2,
      offset: 2,
    );
    expect(
      <StreamProgress>[...page1, ...page2].map(_fingerprint).toList(),
      all.map(_fingerprint).toList(),
    );
  });

  test('same timestamp orders trusted timeline then revision then stable keys', () async {
    final fixture = await _Fixture.create();
    final timeline = _identity(
      part: 'part-timeline',
      trusted: true,
      fingerprint: 'fp-tie',
    );
    final sourceRev5A = _identity(
      part: 'part-a',
      item: 'item:a',
      assetRevision: 'asset:a',
    );
    final sourceRev5C = _identity(
      part: 'part-c',
      item: 'item:c',
      assetRevision: 'asset:c',
    );
    final sourceRev2D = _identity(
      part: 'part-d',
      item: 'item:d',
      assetRevision: 'asset:d',
    );
    await fixture.write(timeline, positionMs: 100000, revision: 1, at: _t0);
    await fixture.write(sourceRev5A, positionMs: 110000, revision: 5, at: _t0);
    await fixture.write(sourceRev5C, positionMs: 120000, revision: 5, at: _t0);
    await fixture.write(sourceRev2D, positionMs: 130000, revision: 2, at: _t0);

    final expected = <String>[
      _partKey(timeline),
      _partKey(sourceRev5A),
      _partKey(sourceRev5C),
      _partKey(sourceRev2D),
    ];
    final all = await fixture.repo.listRecentStreamProgress(limit: 10);
    expect(all.map((progress) => progress.partKey).toList(), expected);
    for (var offset = 0; offset < expected.length; offset++) {
      final page = await fixture.repo.listRecentStreamProgress(
        limit: 1,
        offset: offset,
      );
      expect(page, hasLength(1));
      expect(page.single.partKey, expected[offset]);
    }
    expect(
      (await fixture.repo.listRecentStreamProgress(limit: 1, offset: 4)),
      isEmpty,
    );
  });

  test('continuable filter is applied before pagination and partial rows stay optional', () async {
    final fixture = await _Fixture.create();
    final continuable = _identity(
      part: 'part-ok',
      assetRevision: 'asset-ok',
      bindingRevision: 'bind-ok',
    );
    final nonContinuable = _identity(
      part: 'part-partial',
      assetRevision: null,
      bindingRevision: 'bind-partial',
    );
    await fixture.write(continuable, positionMs: 210000, at: _t1);
    await fixture.write(nonContinuable, positionMs: 220000, at: _t2);

    final recent = await fixture.repo.listRecentStreamProgress(limit: 10);
    expect(recent, hasLength(1));
    expect(recent.single.partKey, _partKey(continuable));
    final recentPage = await fixture.repo.listRecentStreamProgress(
      limit: 1,
      offset: 0,
    );
    expect(recentPage.single.partKey, _partKey(continuable));
    expect(
      (await fixture.repo.listRecentStreamProgress(limit: 1, offset: 1)),
      isEmpty,
    );

    final work = await fixture.repo.listStreamProgressForWork('work:a');
    expect(work, hasLength(1));
    expect(work.single.partKey, _partKey(continuable));

    final allRecent = await fixture.repo.listRecentStreamProgress(
      limit: 10,
      continuableOnly: false,
    );
    expect(allRecent, hasLength(2));
    expect(allRecent.map((progress) => progress.positionMs).toList(),
        <int>[220000, 210000]);
    final allWork = await fixture.repo.listStreamProgressForWork(
      'work:a',
      continuableOnly: false,
    );
    expect(allWork.map((progress) => progress.partKey).toList(), <String>[
      _partKey(nonContinuable),
      _partKey(continuable),
    ]);
  });

  test('read windows are bounded and isolated identities are rejected', () async {
    final fixture = await _Fixture.create();
    final normal = _identity(part: 'part-normal');
    await fixture.write(normal, positionMs: 1000);

    for (final action in <Future<List<StreamProgress>> Function()>[
      () => fixture.repo.listRecentStreamProgress(limit: 0),
      () => fixture.repo.listRecentStreamProgress(limit: -1),
      () => fixture.repo.listRecentStreamProgress(limit: 201),
      () => fixture.repo.listRecentStreamProgress(offset: -1),
      () => fixture.repo.listStreamProgressForWork('work:a', limit: 0),
      () => fixture.repo.listStreamProgressForWork('work:a', limit: 201),
      () => fixture.repo.listStreamProgressForWork('work:a', offset: -1),
      () => fixture.repo.listStreamProgressForWork(''),
      () => fixture.repo.listStreamProgressForWork('work:a', chapterKey: 'bad\nkey'),
    ]) {
      await expectLater(action(), throwsArgumentError);
    }

    final revoked = _identity(part: 'part-normal', revoked: true);
    final conflicted = _identity(part: 'part-conflict', conflicted: true);
    await expectLater(
      fixture.repo.writeStreamProgress(
        identity: revoked,
        positionMs: 2000,
        durationMs: 1000000,
        watchedMs: 2000,
        completed: false,
        revision: 2,
        expectedRevision: 1,
        updatedAt: _t2,
      ),
      throwsA(
        isA<StreamStorageRejected>()
            .having((error) => error.code, 'code', 'isolated_identity'),
      ),
    );
    await expectLater(
      fixture.repo.writeStreamProgress(
        identity: conflicted,
        positionMs: 3000,
        durationMs: 1000000,
        watchedMs: 3000,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t3,
      ),
      throwsA(
        isA<StreamStorageRejected>()
            .having((error) => error.code, 'code', 'isolated_identity'),
      ),
    );
    final rows = await fixture.repo.listRecentStreamProgress(limit: 10);
    expect(rows, hasLength(1));
    expect(rows.single.positionMs, 1000);
    expect(rows.single.revision, 1);
  });

  test('cold restart preserves ordered rows and page boundaries', () async {
    final fixture = await _Fixture.create();
    final rows = <StreamIdentity>[
      _identity(part: 'part-a', item: 'item:a'),
      _identity(part: 'part-b', item: 'item:b'),
      _identity(
        series: 'work:b',
        episode: 's02e01',
        item: 'item:c',
        part: 'part-c',
      ),
    ];
    await fixture.write(rows[0], positionMs: 310000, at: _t1);
    await fixture.write(rows[1], positionMs: 320000, at: _t3);
    await fixture.write(rows[2], positionMs: 330000, at: _t2);
    final before = await fixture.repo.listRecentStreamProgress(limit: 10);
    final beforeWork =
        await fixture.repo.listStreamProgressForWork('work:a', limit: 10);
    final beforePage = await fixture.repo.listRecentStreamProgress(
      limit: 2,
      offset: 1,
    );

    await fixture.reopen();
    final after = await fixture.repo.listRecentStreamProgress(limit: 10);
    final afterWork =
        await fixture.repo.listStreamProgressForWork('work:a', limit: 10);
    final afterPage = await fixture.repo.listRecentStreamProgress(
      limit: 2,
      offset: 1,
    );
    expect(after.map(_fingerprint).toList(), before.map(_fingerprint).toList());
    expect(
      afterWork.map(_fingerprint).toList(),
      beforeWork.map(_fingerprint).toList(),
    );
    expect(
      afterPage.map(_fingerprint).toList(),
      beforePage.map(_fingerprint).toList(),
    );
    expect(after.map((progress) => progress.positionMs).toList(),
        <int>[320000, 330000, 310000]);
  });

  test('read results expose no locator or URL from library metadata', () async {
    final fixture = await _Fixture.create();
    final secretLocator =
        p.join(fixture.root.path, 'secret-token', 'cdn.example.test', 's01e01.mkv');
    final source = await fixture.seedSourceWithLocator(
      seriesId: 'work:privacy',
      episodeKey: 's01e01',
      providerItemId: 'item-secret',
      locator: secretLocator,
    );
    final identity = _identity(
      series: 'work:privacy',
      endpoint: source.endpointId,
      item: source.providerItemId,
      part: 'part-privacy',
      assetRevision: 'asset-privacy',
      bindingRevision: 'bind-privacy',
    );
    await fixture.write(identity, positionMs: 410000, at: _t4);

    final recent = await fixture.repo.listRecentStreamProgress(limit: 10);
    final work = await fixture.repo.listStreamProgressForWork('work:privacy');
    expect(recent, hasLength(1));
    expect(work, hasLength(1));
    for (final progress in <StreamProgress>[...recent, ...work]) {
      for (final value in _publicStrings(progress)) {
        final lower = value.toLowerCase();
        expect(lower.contains('secret-token'), isFalse, reason: value);
        expect(lower.contains('cdn.example.test'), isFalse, reason: value);
        expect(lower.contains('s01e01.mkv'), isFalse, reason: value);
        expect(lower.contains('http://'), isFalse, reason: value);
        expect(lower.contains('https://'), isFalse, reason: value);
        expect(lower.contains(fixture.root.path.toLowerCase()), isFalse,
            reason: value);
      }
    }
  });
}
