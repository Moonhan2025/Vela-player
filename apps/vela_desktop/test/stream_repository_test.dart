import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 17, 12);
final DateTime _t1 = _t0.add(const Duration(minutes: 1));
final DateTime _t2 = _t0.add(const Duration(minutes: 2));
final DateTime _t3 = _t0.add(const Duration(minutes: 3));
final DateTime _t4 = _t0.add(const Duration(minutes: 4));

StreamIdentity _identity({
  String series = 'series:work',
  String episode = 's01e01',
  String endpoint = 'endpoint:local',
  String item = 'item:1',
  String? assetRevision = 'asset-r1',
  String? bindingRevision = 'bind-r1',
  String? part = 'part-main',
  bool trusted = false,
  String fingerprint = 'fp-1',
  String track = 'track-1',
  bool trackVerified = false,
  bool conflicted = false,
  bool revoked = false,
  bool includeTimeline = true,
}) =>
    StreamIdentity(
      episode: LogicalEpisodeKey(series, episode),
      sourceKey: (endpointId: endpoint, providerItemId: item),
      assetRevision: assetRevision,
      bindingRevision: bindingRevision,
      part: part,
      timeline: includeTimeline
          ? StreamTimelineEvidence(
              fingerprint: fingerprint,
              trackId: track,
              trusted: trusted,
              trackVerified: trackVerified,
            )
          : null,
      conflicted: conflicted,
      revoked: revoked,
    );

StreamBinding _binding({
  String id = 'binding:1',
  String resourceId = 'resource:1',
  String resourceRevision = 'res-r1',
  String workId = 'series:work',
  String chapterKey = 's01e01',
  String partKey = 'part:part-main',
  int? segmentStartMs,
  int? segmentEndMs,
  int bindingRevision = 1,
  String evidenceKind = 'hash',
  String evidenceRef = 'evidence:1',
  Map<String, Object?> evidence = const <String, Object?>{'digest': 'abc'},
  DateTime? createdAt,
  DateTime? updatedAt,
}) =>
    StreamBinding(
      bindingId: id,
      resourceId: resourceId,
      resourceRevision: resourceRevision,
      workId: workId,
      chapterKey: chapterKey,
      partKey: partKey,
      segmentStartMs: segmentStartMs,
      segmentEndMs: segmentEndMs,
      bindingRevision: bindingRevision,
      evidenceKind: evidenceKind,
      evidenceRef: evidenceRef,
      evidence: evidence,
      createdAt: createdAt ?? _t0,
      updatedAt: updatedAt ?? createdAt ?? _t0,
    );

StreamRuleSnapshot _ruleSnapshot({
  String snapshotId = 'snap:1',
  String scopeKey = 'scope:a',
  String ruleVersion = 'v1',
  String digest = 'digest:1',
  Map<String, Object?>? rules,
  String sourceLabel = 'fixture',
  DateTime? observedAt,
  DateTime? createdAt,
}) =>
    StreamRuleSnapshot(
      snapshotId: snapshotId,
      scopeKey: scopeKey,
      ruleVersion: ruleVersion,
      digest: digest,
      rules: rules ??
          <String, Object?>{
            'name': 'Fixture',
            'baseUrl': 'https://alpha.example.test',
            'search': <String, Object?>{
              'url': 'https://alpha.example.test/search?q={keyword}',
            },
          },
      sourceLabel: sourceLabel,
      observedAt: observedAt ?? createdAt ?? _t0,
      createdAt: createdAt ?? _t0,
    );

Map<String, Object?> _k1Rules({
  String version = '1.0.0',
  bool enabled = true,
  bool revoked = false,
  String author = 'local-fixture',
}) =>
    <String, Object?>{
      'format': 'vela.stream_rule_index.v1',
      'enabled': enabled,
      'revoked': revoked,
      'ruleRoot': 'fixture-rule.json',
      'index': <Object?>[
        for (var i = 0; i < 13; i++)
          <String, Object?>{
            'name': 'sample-${i + 1}',
            'version': i == 0 ? version : '1.0.$i',
            'useNativePlayer': i.isEven,
            'antiCrawlerEnabled': i.isOdd,
            'author': author,
            'lastUpdate': '2026-12-17T00:00:00Z',
          },
      ],
    };

Matcher _rejected(String code) => throwsA(
      isA<StreamStorageRejected>().having((error) => error.code, 'code', code),
    );

Future<void> _expectFailure<T>(
  Future<T> Function() action,
  Matcher matcher,
) async {
  await expectLater(
    Future<void>.sync(() async {
      await action();
    }),
    matcher,
  );
}

void main() {
  late Directory dir;
  late VelaDataDir data;
  late SqliteLibraryRepository repo;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-stream-repo-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    repo = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await repo.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  group('stream progress', () {
    test('partitions by StreamIdentity and reads exact partition', () async {
      final base = _identity();
      final partition = StreamProgressPartition.fromIdentity(base);
      expect(partition.workId, 'series:work');
      expect(partition.chapterKey, 's01e01');
      expect(partition.timelineKind, StreamProgressTimelineKind.sourceRevision);
      expect(partition.timelineRef, contains('asset-r1'));
      expect(partition.partKey, 'part:"part-main"');
      expect(partition.bindingRevision, 'bind-r1');

      final trusted = _identity(trusted: true, fingerprint: 'fp-origin');
      final trustedPartition = StreamProgressPartition.fromIdentity(trusted);
      expect(trustedPartition.timelineKind, StreamProgressTimelineKind.timeline);
      expect(trustedPartition.timelineRef, contains('fp-origin'));
      expect(jsonDecode(trustedPartition.timelineRef), contains('bind-r1'));
      expect(
        StreamProgressPartition.fromIdentity(_identity(part: null)).partKey,
        'part:null',
      );

      expect(
        await repo.writeStreamProgress(
          identity: base,
          positionMs: 1000,
          durationMs: 240000,
          watchedMs: 800,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      final read = await repo.readStreamProgress(base);
      expect(read, isNotNull);
      expect(read!.positionMs, 1000);
      expect(read.durationMs, 240000);
      expect(read.watchedMs, 800);
      expect(read.completed, isFalse);
      expect(read.revision, 1);
      expect(read.updatedAt, _t0);
      expect(read.timelineKind, StreamProgressTimelineKind.sourceRevision);

      expect(await repo.readStreamProgress(_identity(part: 'part-other')), isNull);
      expect(await repo.readStreamProgress(_identity(bindingRevision: 'bind-r2')), isNull);
      expect(await repo.readStreamProgress(_identity(assetRevision: 'asset-r2')), isNull);
      expect(await repo.readStreamProgress(_identity(item: 'item:2')), isNull);
      expect(await repo.readStreamProgress(_identity(endpoint: 'endpoint:other')), isNull);
      expect(await repo.readStreamProgress(_identity(fingerprint: 'fp-2')), isNull);

      final sameTimeline = _identity(
        endpoint: 'endpoint:other',
        item: 'item:9',
        assetRevision: 'asset-r9',
        trusted: true,
        fingerprint: 'fp-shared',
      );
      final sameTimelineAlias = _identity(
        endpoint: 'endpoint:local',
        item: 'item:1',
        assetRevision: 'asset-r1',
        trusted: true,
        fingerprint: 'fp-shared',
      );
      expect(
        await repo.writeStreamProgress(
          identity: sameTimeline,
          positionMs: 2000,
          durationMs: 240000,
          watchedMs: 1500,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      final inherited = await repo.readStreamProgress(sameTimelineAlias);
      expect(inherited, isNotNull);
      expect(inherited!.positionMs, 2000);
    });

    test('CAS prevents late and stale overwrites', () async {
      final id = _identity();
      expect(
        await repo.writeStreamProgress(
          identity: id,
          positionMs: 1000,
          durationMs: 240000,
          watchedMs: 800,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect(
        await repo.writeStreamProgress(
          identity: id,
          positionMs: 5,
          durationMs: 240000,
          watchedMs: 5,
          completed: false,
          revision: 2,
          expectedRevision: 0,
          updatedAt: _t1,
        ),
        isFalse,
      );
      expect(
        await repo.writeStreamProgress(
          identity: id,
          positionMs: 2000,
          durationMs: 240000,
          watchedMs: 1800,
          completed: false,
          revision: 2,
          expectedRevision: 1,
          updatedAt: _t1,
        ),
        isTrue,
      );
      expect(
        await repo.writeStreamProgress(
          identity: id,
          positionMs: 999,
          durationMs: 240000,
          watchedMs: 999,
          completed: false,
          revision: 3,
          expectedRevision: 1,
          updatedAt: _t0,
        ),
        isFalse,
      );
      final afterStale = await repo.readStreamProgress(id);
      expect(afterStale!.revision, 2);
      expect(afterStale.positionMs, 2000);
      expect(afterStale.updatedAt, _t1);

      expect(
        await repo.writeStreamProgress(
          identity: id,
          positionMs: 3000,
          durationMs: 240000,
          watchedMs: 2500,
          completed: true,
          revision: 3,
          expectedRevision: 2,
          updatedAt: _t2,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(id))!.completed, isTrue);

      final missing = _identity(part: 'part-missing');
      expect(
        await repo.writeStreamProgress(
          identity: missing,
          positionMs: 1,
          durationMs: 1,
          watchedMs: 1,
          completed: false,
          revision: 2,
          expectedRevision: 1,
          updatedAt: _t2,
        ),
        isFalse,
      );
      expect(await repo.readStreamProgress(missing), isNull);

      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: id,
          positionMs: 1,
          durationMs: 1,
          watchedMs: 1,
          completed: false,
          revision: 3,
          expectedRevision: 3,
          updatedAt: _t3,
        ),
        throwsArgumentError,
      );
      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: id,
          positionMs: -1,
          durationMs: 1,
          watchedMs: 1,
          completed: false,
          revision: 4,
          expectedRevision: 3,
          updatedAt: _t3,
        ),
        throwsArgumentError,
      );
    });

    test('isolated identity is rejected on write and invisible on read', () async {
      final conflicted = _identity(conflicted: true);
      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: conflicted,
          positionMs: 1,
          durationMs: 1,
          watchedMs: 1,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        _rejected('isolated_identity'),
      );
      final revoked = _identity(revoked: true);
      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: revoked,
          positionMs: 1,
          durationMs: 1,
          watchedMs: 1,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        _rejected('isolated_identity'),
      );
      expect(await repo.readStreamProgress(conflicted), isNull);
      expect(await repo.readStreamProgress(revoked), isNull);
    });

    test('work resume prefers original trusted timeline and falls back to latest', () async {
      final original = _identity(
        episode: 's01e02',
        trusted: true,
        fingerprint: 'fp-original',
        part: 'part-a',
      );
      final sourceOnly = _identity(
        episode: 's01e02',
        trusted: false,
        fingerprint: 'fp-source',
        part: 'part-a',
      );
      await repo.writeStreamProgress(
        identity: original,
        positionMs: 111,
        durationMs: 1000,
        watchedMs: 111,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t0,
      );
      await repo.writeStreamProgress(
        identity: sourceOnly,
        positionMs: 222,
        durationMs: 1000,
        watchedMs: 222,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t3,
      );
      final resumed = await repo.resumeStreamProgressForWork('series:work');
      expect(resumed, isNotNull);
      expect(resumed!.timelineKind, StreamProgressTimelineKind.timeline);
      expect(resumed.positionMs, 111);
      expect(
        await repo.resumeStreamProgressForWork('series:work', chapterKey: 's01e99'),
        isNull,
      );

      await repo.writeStreamProgress(
        identity: _identity(episode: 's01e03', part: 'part-a'),
        positionMs: 300,
        durationMs: 1000,
        watchedMs: 300,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t1,
      );
      await repo.writeStreamProgress(
        identity: _identity(episode: 's01e03', part: 'part-a'),
        positionMs: 420,
        durationMs: 1000,
        watchedMs: 420,
        completed: false,
        revision: 2,
        expectedRevision: 1,
        updatedAt: _t2,
      );
      await repo.writeStreamProgress(
        identity: _identity(episode: 's01e03', part: 'part-b'),
        positionMs: 900,
        durationMs: 1000,
        watchedMs: 900,
        completed: false,
        revision: 1,
        expectedRevision: 0,
        updatedAt: _t4,
      );
      final latest = await repo.resumeStreamProgressForWork(
        'series:work',
        chapterKey: 's01e03',
        partKey: StreamProgressPartition.fromIdentity(
          _identity(episode: 's01e03', part: 'part-a'),
        ).partKey,
      );
      expect(latest, isNotNull);
      expect(latest!.positionMs, 420);
      expect(latest.revision, 2);
    });

    test('bindingRevision partition is lossless for 01, 1, null, 0 and raw tokens', () async {
      final rev01 = _identity(bindingRevision: '01', part: 'part-lossless');
      final rev1 = _identity(bindingRevision: '1', part: 'part-lossless');
      final revNull = _identity(bindingRevision: null, part: 'part-lossless');
      final rev0 = _identity(bindingRevision: '0', part: 'part-lossless');
      final rawA = _identity(bindingRevision: 'bind-r1', part: 'part-lossless');
      final rawB = _identity(bindingRevision: 'bind-r02', part: 'part-lossless');

      expect(
        StreamProgressPartition.fromIdentity(rev01).timelineRef,
        isNot(StreamProgressPartition.fromIdentity(rev1).timelineRef),
      );
      expect(
        StreamProgressPartition.fromIdentity(revNull).timelineRef,
        isNot(StreamProgressPartition.fromIdentity(rev0).timelineRef),
      );
      expect(
        StreamProgressPartition.fromIdentity(rawA).timelineRef,
        isNot(StreamProgressPartition.fromIdentity(rawB).timelineRef),
      );

      expect(
        await repo.writeStreamProgress(
          identity: rev01,
          positionMs: 101,
          durationMs: 1000,
          watchedMs: 101,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect(await repo.readStreamProgress(rev1), isNull);
      final stored01 = await repo.readStreamProgress(rev01);
      expect(stored01, isNotNull);
      expect(stored01!.positionMs, 101);
      expect(stored01.bindingRevision, '01');
      final tuple01 = jsonDecode(stored01.timelineRef) as List<Object?>;
      expect(tuple01, contains('01'));
      expect(tuple01, contains('endpoint:local'));
      expect(tuple01, contains('asset-r1'));

      expect(
        await repo.writeStreamProgress(
          identity: revNull,
          positionMs: 202,
          durationMs: 1000,
          watchedMs: 202,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t1,
        ),
        isTrue,
      );
      expect(await repo.readStreamProgress(rev0), isNull);
      final storedNull = await repo.readStreamProgress(revNull);
      expect(storedNull, isNotNull);
      expect(storedNull!.positionMs, 202);
      expect(storedNull.bindingRevision, isNull);
      final tupleNull = jsonDecode(storedNull.timelineRef) as List<Object?>;
      expect(tupleNull, contains(null));
      expect(
        await repo.writeStreamProgress(
          identity: rawA,
          positionMs: 303,
          durationMs: 1000,
          watchedMs: 303,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t2,
        ),
        isTrue,
      );
      expect(
        await repo.writeStreamProgress(
          identity: rawB,
          positionMs: 304,
          durationMs: 1000,
          watchedMs: 304,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t3,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(rawA))!.positionMs, 303);
      expect((await repo.readStreamProgress(rawB))!.positionMs, 304);
      expect((await repo.readStreamProgress(rawA))!.bindingRevision, 'bind-r1');
    });

    test('trusted timeline shares cross-source same revision but separates revisions and isolated identities', () async {
      final sharedA = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:01',
        part: 'part-x',
      );
      final sharedB = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:b',
        item: 'item:b',
        assetRevision: 'asset-b',
        bindingRevision: 'rev:01',
        part: 'part-x',
      );
      final sharedRef = StreamProgressPartition.fromIdentity(sharedA).timelineRef;
      expect(sharedRef, StreamProgressPartition.fromIdentity(sharedB).timelineRef);
      final sharedTuple = jsonDecode(sharedRef) as List<Object?>;
      expect(sharedTuple, contains('fp-shared'));
      expect(sharedTuple, contains('rev:01'));

      expect(
        await repo.writeStreamProgress(
          identity: sharedA,
          positionMs: 777,
          durationMs: 1000,
          watchedMs: 777,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(sharedB))!.positionMs, 777);

      final otherRevision = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:1',
        part: 'part-x',
      );
      expect(
        StreamProgressPartition.fromIdentity(otherRevision).timelineRef,
        isNot(sharedRef),
      );
      expect(await repo.readStreamProgress(otherRevision), isNull);

      final numeric01 = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: '01',
        part: 'part-x',
      );
      final numeric1 = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: '1',
        part: 'part-x',
      );
      expect(
        await repo.writeStreamProgress(
          identity: numeric01,
          positionMs: 888,
          durationMs: 1000,
          watchedMs: 888,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t1,
        ),
        isTrue,
      );
      expect(await repo.readStreamProgress(numeric1), isNull);
      expect((await repo.readStreamProgress(numeric01))!.positionMs, 888);

      final conflicted = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:01',
        part: 'part-x',
        conflicted: true,
      );
      final revoked = _identity(
        trusted: true,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:01',
        part: 'part-x',
        revoked: true,
      );
      expect(await repo.readStreamProgress(conflicted), isNull);
      expect(await repo.readStreamProgress(revoked), isNull);
      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: conflicted,
          positionMs: 1,
          durationMs: 1000,
          watchedMs: 1,
          completed: false,
          revision: 1,
          expectedRevision: 1,
          updatedAt: _t2,
        ),
        _rejected('isolated_identity'),
      );
      await _expectFailure(
        () => repo.writeStreamProgress(
          identity: revoked,
          positionMs: 1,
          durationMs: 1000,
          watchedMs: 1,
          completed: false,
          revision: 1,
          expectedRevision: 1,
          updatedAt: _t2,
        ),
        _rejected('isolated_identity'),
      );
      expect((await repo.readStreamProgress(sharedA))!.positionMs, 777);

      final otherFingerprint = _identity(
        trusted: true,
        fingerprint: 'fp-other',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:01',
        part: 'part-x',
      );
      expect(await repo.readStreamProgress(otherFingerprint), isNull);
      expect(
        await repo.writeStreamProgress(
          identity: otherFingerprint,
          positionMs: 999,
          durationMs: 1000,
          watchedMs: 999,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t3,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(sharedA))!.positionMs, 777);
      expect((await repo.readStreamProgress(sharedB))!.positionMs, 777);

      final untrustedSameFingerprint = _identity(
        trusted: false,
        fingerprint: 'fp-shared',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-a',
        bindingRevision: 'rev:01',
        part: 'part-x',
      );
      expect(await repo.readStreamProgress(untrustedSameFingerprint), isNull);
      expect(
        await repo.writeStreamProgress(
          identity: untrustedSameFingerprint,
          positionMs: 333,
          durationMs: 1000,
          watchedMs: 333,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t4,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(sharedA))!.positionMs, 777);
      expect(
        (await repo.readStreamProgress(untrustedSameFingerprint))!.positionMs,
        333,
      );
    });

    test('untrusted sources missing asset or binding never auto-continue or share', () async {
      final missingAsset = _identity(
        episode: 's01e04',
        assetRevision: null,
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      final withAsset = _identity(
        episode: 's01e04',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      expect(
        await repo.writeStreamProgress(
          identity: missingAsset,
          positionMs: 50,
          durationMs: 1000,
          watchedMs: 50,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(missingAsset))!.positionMs, 50);
      expect(await repo.readStreamProgress(withAsset), isNull);
      expect(
        await repo.resumeStreamProgressForWork('series:work', chapterKey: 's01e04'),
        isNull,
      );

      final missingBinding = _identity(
        episode: 's01e05',
        assetRevision: 'asset-r1',
        bindingRevision: null,
        part: 'part-u',
      );
      final withBinding = _identity(
        episode: 's01e05',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      expect(
        await repo.writeStreamProgress(
          identity: missingBinding,
          positionMs: 60,
          durationMs: 1000,
          watchedMs: 60,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect((await repo.readStreamProgress(missingBinding))!.positionMs, 60);
      expect(await repo.readStreamProgress(withBinding), isNull);
      expect(
        await repo.resumeStreamProgressForWork('series:work', chapterKey: 's01e05'),
        isNull,
      );

      final sourceA = _identity(
        episode: 's01e07',
        endpoint: 'endpoint:a',
        item: 'item:a',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      final sourceB = _identity(
        episode: 's01e07',
        endpoint: 'endpoint:b',
        item: 'item:b',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      expect(
        await repo.writeStreamProgress(
          identity: sourceA,
          positionMs: 80,
          durationMs: 1000,
          watchedMs: 80,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      expect(await repo.readStreamProgress(sourceB), isNull);

      final continuableSource = _identity(
        episode: 's01e06',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      expect(
        await repo.writeStreamProgress(
          identity: continuableSource,
          positionMs: 70,
          durationMs: 1000,
          watchedMs: 70,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t1,
        ),
        isTrue,
      );
      expect(
        (await repo.resumeStreamProgressForWork('series:work', chapterKey: 's01e06'))!.positionMs,
        70,
      );

      final trustedOriginal = _identity(
        episode: 's01e06',
        trusted: true,
        fingerprint: 'fp-original-06',
        assetRevision: 'asset-r1',
        bindingRevision: 'bind-1',
        part: 'part-u',
      );
      expect(
        await repo.writeStreamProgress(
          identity: trustedOriginal,
          positionMs: 111,
          durationMs: 1000,
          watchedMs: 111,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      final incompleteNewest = _identity(
        episode: 's01e06',
        assetRevision: null,
        bindingRevision: 'bind-2',
        part: 'part-incomplete',
      );
      expect(
        await repo.writeStreamProgress(
          identity: incompleteNewest,
          positionMs: 999,
          durationMs: 1000,
          watchedMs: 999,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t4,
        ),
        isTrue,
      );
      expect(
        (await repo.resumeStreamProgressForWork('series:work', chapterKey: 's01e06'))!.positionMs,
        111,
      );
    });

    test('continue query keeps original source and protects partition', () async {
      const episode = ('series:work', 's01e08');
      final ep = LogicalEpisodeKey(episode.$1, episode.$2);
      const sourceA = (endpointId: 'endpoint:a', providerItemId: 'item:a');
      const sourceB = (endpointId: 'endpoint:b', providerItemId: 'item:b');
      const sourceC = (endpointId: 'endpoint:c', providerItemId: 'item:c');
      final identityA = _identity(
        episode: episode.$2,
        endpoint: sourceA.endpointId,
        item: sourceA.providerItemId,
        assetRevision: 'asset-a',
        bindingRevision: 'bind-a',
        part: 'part-c',
      );
      final identityB = _identity(
        episode: episode.$2,
        endpoint: sourceB.endpointId,
        item: sourceB.providerItemId,
        assetRevision: 'asset-b',
        bindingRevision: 'bind-b',
        part: 'part-c',
      );
      expect(
        await repo.writeStreamProgress(
          identity: identityA,
          positionMs: 5000,
          durationMs: 1000,
          watchedMs: 5000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t1,
        ),
        isTrue,
      );
      expect(
        await repo.writeStreamProgress(
          identity: identityB,
          positionMs: 9000,
          durationMs: 1000,
          watchedMs: 9000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t2,
        ),
        isTrue,
      );
      final partKey =
          StreamProgressPartition.fromIdentity(identityA).partKey;
      final forA = await repo.readStreamContinueProgress(
        ep,
        originalSource: sourceA,
        partKey: partKey,
      );
      expect(forA, isNotNull);
      expect(forA!.positionMs, 5000);
      expect(forA.sourceKey, sourceA);
      final forB = await repo.readStreamContinueProgress(
        ep,
        originalSource: sourceB,
      );
      expect(forB!.positionMs, 9000);
      expect(forB.sourceKey, sourceB);
      expect(
        await repo.readStreamContinueProgress(ep, originalSource: sourceC),
        isNull,
      );
      expect((await repo.readStreamContinueProgress(ep))!.positionMs, 9000);
      expect(
        await repo.readStreamContinueProgress(
          ep,
          originalSource: sourceA,
          partKey: StreamProgressPartition.fromIdentity(
            _identity(episode: episode.$2, part: 'part-other'),
          ).partKey,
        ),
        isNull,
      );

      final canonical = _identity(
        episode: episode.$2,
        endpoint: sourceA.endpointId,
        item: sourceA.providerItemId,
        assetRevision: 'asset-a',
        bindingRevision: 'bind-a',
        part: 'part-c',
        trusted: true,
        fingerprint: 'fp-continue-original',
      );
      expect(
        await repo.writeStreamProgress(
          identity: canonical,
          positionMs: 7000,
          durationMs: 1000,
          watchedMs: 7000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t0,
        ),
        isTrue,
      );
      final crossSource = await repo.readStreamContinueProgress(
        ep,
        originalSource: sourceC,
      );
      expect(crossSource, isNotNull);
      expect(crossSource!.positionMs, 7000);
      expect(crossSource.sourceKey, isNull);
      expect(crossSource.timelineFingerprint, 'fp-continue-original');

      final incompleteEpisode = LogicalEpisodeKey('series:work', 's01e09');
      final incomplete = _identity(
        episode: incompleteEpisode.episodeKey,
        assetRevision: null,
        bindingRevision: 'bind-1',
      );
      expect(
        await repo.writeStreamProgress(
          identity: incomplete,
          positionMs: 8000,
          durationMs: 1000,
          watchedMs: 8000,
          completed: false,
          revision: 1,
          expectedRevision: 0,
          updatedAt: _t4,
        ),
        isTrue,
      );
      expect(
        await repo.readStreamContinueProgress(incompleteEpisode),
        isNull,
      );
    });
  });

  group('stream bindings', () {
    test('accepts both-null and bounded segment endpoints', () async {
      final noSegment = await repo.appendStreamBinding(_binding());
      expect(noSegment.outcome, StreamBindingAppendOutcome.inserted);
      expect(noSegment.binding!.segmentStartMs, isNull);
      expect(noSegment.binding!.segmentEndMs, isNull);
      expect(noSegment.binding!.hasSegment, isFalse);

      final read = await repo.readStreamBinding('binding:1');
      expect(read, isNotNull);
      expect(read!.segmentStartMs, isNull);
      expect(read.segmentEndMs, isNull);
      expect(read.active, isTrue);
      expect(read.evidence, {'digest': 'abc'});

      final segment = await repo.appendStreamBinding(
        _binding(
          id: 'binding:2',
          resourceId: 'resource:2',
          resourceRevision: 'res-r2',
          workId: 'series:work',
          chapterKey: 's01e02',
          partKey: 'part:part-main',
          segmentStartMs: 1000,
          segmentEndMs: 5000,
        ),
      );
      expect(segment.outcome, StreamBindingAppendOutcome.inserted);
      final chapter = await repo.readStreamBindingsForChapter('series:work', 's01e02');
      expect(chapter, hasLength(1));
      expect(chapter.single.segmentStartMs, 1000);
      expect(chapter.single.segmentEndMs, 5000);

      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(id: 'binding:bad-start', resourceId: 'r', segmentStartMs: 1),
        ),
        throwsArgumentError,
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(id: 'binding:bad-end', resourceId: 'r', segmentEndMs: 1),
        ),
        throwsArgumentError,
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:reversed',
            resourceId: 'r',
            segmentStartMs: 500,
            segmentEndMs: 499,
          ),
        ),
        throwsArgumentError,
      );
    });

    test('duplicate and conflict isolation never overwrite active bindings', () async {
      final first = _binding();
      expect(
        (await repo.appendStreamBinding(first)).outcome,
        StreamBindingAppendOutcome.inserted,
      );
      final duplicate = await repo.appendStreamBinding(
        _binding(evidence: <String, Object?>{'digest': 'abc'}),
      );
      expect(duplicate.outcome, StreamBindingAppendOutcome.duplicate);
      expect(duplicate.binding!.bindingId, 'binding:1');

      final changedSameId = await repo.appendStreamBinding(
        _binding(id: 'binding:1', resourceRevision: 'res-other'),
      );
      expect(changedSameId.outcome, StreamBindingAppendOutcome.conflict);

      final crossTarget = await repo.appendStreamBinding(
        _binding(id: 'binding:2', workId: 'series:other'),
      );
      expect(crossTarget.outcome, StreamBindingAppendOutcome.conflict);

      final otherRevision = await repo.appendStreamBinding(
        _binding(id: 'binding:3', bindingRevision: 2),
      );
      expect(otherRevision.outcome, StreamBindingAppendOutcome.conflict);

      final stillOne = await repo.readStreamBindingsForResource('resource:1', 'res-r1');
      expect(stillOne, hasLength(1));
      expect(stillOne.single.bindingId, 'binding:1');

      expect(await repo.revokeStreamBinding('binding:1', at: _t1), isTrue);
      final nextRevision = await repo.appendStreamBinding(
        _binding(
          id: 'binding:4',
          bindingRevision: 2,
          evidenceKind: 'verified-hash',
          createdAt: _t2,
        ),
      );
      expect(nextRevision.outcome, StreamBindingAppendOutcome.inserted);
      final active = await repo.readStreamBindingsForResource('resource:1', 'res-r1');
      expect(active, hasLength(1));
      expect(active.single.bindingId, 'binding:4');
      final all = await repo.readStreamBindingsForResource(
        'resource:1',
        'res-r1',
        includeRetired: true,
      );
      expect(all, hasLength(2));
      expect(all.map((item) => item.bindingId), ['binding:1', 'binding:4']);
    });

    test('revoke and evidence revision preserve history and validation', () async {
      await repo.appendStreamBinding(_binding());
      final revised = await repo.reviseStreamBindingEvidence(
        'binding:1',
        evidenceKind: 'verified-hash',
        evidenceRef: 'evidence:1:v2',
        evidence: <String, Object?>{'digest': 'def', 'verified': true},
        updatedAt: _t1,
      );
      expect(revised, isNotNull);
      expect(revised!.evidenceKind, 'verified-hash');
      expect(revised.evidenceRef, 'evidence:1:v2');
      expect(revised.evidence, {'digest': 'def', 'verified': true});
      expect(revised.createdAt, _t0);
      expect(revised.updatedAt, _t1);

      await _expectFailure(
        () => repo.reviseStreamBindingEvidence(
          'binding:1',
          evidenceKind: 'hash',
          updatedAt: _t0,
        ),
        throwsArgumentError,
      );
      expect(
        await repo.reviseStreamBindingEvidence(
          'missing',
          evidenceKind: 'hash',
          updatedAt: _t2,
        ),
        isNull,
      );

      await _expectFailure(
        () => repo.revokeStreamBinding(
          'binding:1',
          at: _t0.subtract(const Duration(seconds: 1)),
        ),
        throwsArgumentError,
      );
      expect(await repo.revokeStreamBinding('binding:1', at: _t2), isTrue);
      expect(await repo.revokeStreamBinding('binding:1', at: _t3), isFalse);
      expect(
        await repo.reviseStreamBindingEvidence(
          'binding:1',
          evidenceKind: 'late',
          updatedAt: _t3,
        ),
        isNull,
      );
      expect(await repo.readStreamBindingsForResource('resource:1', 'res-r1'), isEmpty);
      expect(
        await repo.readStreamBindingsForResource(
          'resource:1',
          'res-r1',
          includeRetired: true,
        ),
        hasLength(1),
      );
    });

    test('rejects credentials, request headers and temporary URLs', () async {
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:header',
            resourceId: 'r',
            evidence: <String, Object?>{
              'headers': <String, Object?>{'X-Api-Key': 'abc'},
            },
          ),
        ),
        _rejected('header_not_allowed'),
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:auth',
            resourceId: 'r',
            evidence: <String, Object?>{'authorization': 'Bearer token-value'},
          ),
        ),
        _rejected('secret_field'),
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:url',
            resourceId: 'r',
            evidence: <String, Object?>{
              'url': 'https://cdn.example.test/master.m3u8?token=abc&expires=1',
            },
          ),
        ),
        _rejected('sensitive_url'),
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:jwt',
            resourceId: 'r',
            evidence: <String, Object?>{
              'note': 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefgh',
            },
          ),
        ),
        _rejected('secret_field'),
      );
      await _expectFailure(
        () => repo.appendStreamBinding(
          _binding(
            id: 'binding:ref',
            resourceId: 'r',
            evidenceRef: 'https://cdn.example.test/a?signature=abc',
          ),
        ),
        _rejected('sensitive_url'),
      );
      expect(await repo.readStreamBindingsForResource('r', 'res-r1'), isEmpty);

      await repo.appendStreamBinding(_binding());
      await _expectFailure(
        () => repo.reviseStreamBindingEvidence(
          'binding:1',
          evidenceKind: 'hash',
          evidence: <String, Object?>{'cookie': 'session=1'},
          updatedAt: _t1,
        ),
        _rejected('secret_field'),
      );
      final unchanged = await repo.readStreamBinding('binding:1');
      expect(unchanged!.evidence, {'digest': 'abc'});
    });
  });

  group('stream rule snapshots', () {
    test('saves per scope idempotently and reads latest', () async {
      final first = await repo.saveStreamRuleSnapshot(_ruleSnapshot());
      expect(first.outcome, StreamRuleSnapshotSaveOutcome.added);
      expect(first.snapshot!.rules, containsPair('name', 'Fixture'));

      final duplicate = await repo.saveStreamRuleSnapshot(_ruleSnapshot());
      expect(duplicate.outcome, StreamRuleSnapshotSaveOutcome.duplicate);
      expect(duplicate.snapshot!.snapshotId, 'snap:1');

      final second = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v2',
          digest: 'digest:2',
          createdAt: _t1,
        ),
      );
      expect(second.outcome, StreamRuleSnapshotSaveOutcome.added);
      final otherScope = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:3',
          scopeKey: 'scope:b',
          ruleVersion: 'v1',
          digest: 'digest:3',
          createdAt: _t2,
        ),
      );
      expect(otherScope.outcome, StreamRuleSnapshotSaveOutcome.added);

      final latest = await repo.latestStreamRuleSnapshot('scope:a');
      expect(latest!.snapshotId, 'snap:2');
      final list = await repo.listStreamRuleSnapshots('scope:a');
      expect(list.map((item) => item.snapshotId), ['snap:2', 'snap:1']);
      final one = await repo.readStreamRuleSnapshot('scope:a', 'snap:1');
      expect(one!.ruleVersion, 'v1');
      expect(await repo.readStreamRuleSnapshot('scope:b', 'snap:1'), isNull);

      final versionConflict = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(snapshotId: 'snap:4', digest: 'digest:changed'),
      );
      expect(versionConflict.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      final idConflict = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(scopeKey: 'scope:b', ruleVersion: 'v9', digest: 'digest:9'),
      );
      expect(idConflict.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(2));
    });

    test('rejects sensitive parameters, headers and temporary URLs', () async {
      final rejected = <Map<String, Object?>>[
        <String, Object?>{'token': 'abc'},
        <String, Object?>{
          'headers': <String, Object?>{'X-Test': '1'},
        },
        <String, Object?>{'baseUrl': 'https://alpha.example.test/?api_key=abc'},
        <String, Object?>{
          'url': 'https://cdn.example.test/a.m3u8?expires=1&signature=xyz',
        },
        <String, Object?>{
          'nested': <String, Object?>{'cookie': 'a=b'},
        },
        <String, Object?>{
          'description': 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefgh',
        },
        <String, Object?>{'description': 'javascript:alert(1)'},
        <String, Object?>{'note': 'Bearer abcdef'},
      ];
      var index = 0;
      for (final rules in rejected) {
        index += 1;
        await _expectFailure(
          () => repo.saveStreamRuleSnapshot(
            _ruleSnapshot(
              snapshotId: 'snap:bad-$index',
              ruleVersion: 'v$index',
              digest: 'digest:bad-$index',
              rules: rules,
            ),
          ),
          throwsA(isA<StreamStorageRejected>()),
        );
      }
      expect(await repo.listStreamRuleSnapshots('scope:a'), isEmpty);
      await _expectFailure(
        () => repo.saveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: 'snap:label',
            sourceLabel: 'cookie=session-value',
          ),
        ),
        throwsA(isA<StreamStorageRejected>()),
      );
    });

    test('allows declarative antiCrawlerConfig and safe request headers in templates', () async {
      final safe = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:declarative',
          ruleVersion: 'v-declarative',
          digest: 'digest:declarative',
          rules: <String, Object?>{
            'name': 'Declarative Fixture',
            'baseURL': 'https://alpha.example.test/',
            'antiCrawlerConfig': <String, Object?>{
              'enabled': true,
              'captchaType': 2,
              'captchaScript': '',
              'captchaButton': "//button[@type='submit']",
            },
            'searchApiConfig': <String, Object?>{
              'request': <String, Object?>{
                'method': 'POST',
                'url': 'https://alpha.example.test/api/search',
                'headers': <String, Object?>{
                  'Accept': 'application/json',
                  'Content-Type': 'application/json',
                },
              },
            },
          },
        ),
      );
      expect(safe.outcome, StreamRuleSnapshotSaveOutcome.added);
      final stored = safe.snapshot!.rules;
      expect(stored['antiCrawlerConfig'], isA<Map<String, Object?>>());
      expect(stored['searchApiConfig'], isA<Map<String, Object?>>());

      for (final rules in <Map<String, Object?>>[
        <String, Object?>{
          'antiCrawlerConfig': <String, Object?>{'customScript': 'x'},
        },
        <String, Object?>{
          'antiCrawlerConfig': <String, Object?>{'captchaScript': 'eval(1)'},
        },
        <String, Object?>{
          'headers': <String, Object?>{'X-Test': '1'},
        },
        <String, Object?>{
          'headers': <String, Object?>{'Authorization': 'Bearer abc'},
        },
      ]) {
        await _expectFailure(
          () => repo.saveStreamRuleSnapshot(
            _ruleSnapshot(
              snapshotId:
                  'snap:declarative-bad:${rules.hashCode}',
              ruleVersion: 'v-bad-${rules.hashCode}',
              digest: 'digest:bad:${rules.hashCode}',
              rules: rules,
            ),
          ),
          throwsA(isA<StreamStorageRejected>()),
        );
      }
    });

    test('rollback is scoped and atomic', () async {
      for (final (index, id) in ['snap:1', 'snap:2', 'snap:3'].indexed) {
        final result = await repo.saveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: id,
            ruleVersion: 'v${index + 1}',
            digest: 'digest:${index + 1}',
            createdAt: _t0.add(Duration(minutes: index)),
          ),
        );
        expect(result.outcome, StreamRuleSnapshotSaveOutcome.added);
      }
      await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'scope-b:1',
          scopeKey: 'scope:b',
          ruleVersion: 'v1',
          digest: 'digest:b1',
          createdAt: _t0,
        ),
      );

      final removed = await repo.rollbackStreamRuleSnapshots(
        'scope:a',
        toSnapshotId: 'snap:1',
      );
      expect(removed, 2);
      final remaining = await repo.listStreamRuleSnapshots('scope:a');
      expect(remaining.map((item) => item.snapshotId), ['snap:1']);
      expect(await repo.listStreamRuleSnapshots('scope:b'), hasLength(1));

      await _expectFailure(
        () => repo.rollbackStreamRuleSnapshots('scope:a', toSnapshotId: 'missing'),
        throwsStateError,
      );
      await _expectFailure(
        () => repo.rollbackStreamRuleSnapshots('scope:b', toSnapshotId: 'snap:1'),
        throwsStateError,
      );
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(1));
      expect(await repo.listStreamRuleSnapshots('scope:b'), hasLength(1));

      expect(
        await repo.rollbackStreamRuleSnapshots('scope:a', toSnapshotId: 'snap:1'),
        0,
      );
    });

    test('compareAndSave enforces expectedSnapshotId and creates revisions', () async {
      final first = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(),
        expectedSnapshotId: null,
      );
      expect(first.outcome, StreamRuleSnapshotSaveOutcome.added);
      expect(first.snapshot!.snapshotId, 'snap:1');
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');

      final occupied = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v2',
          digest: 'digest:2',
          createdAt: _t1,
        ),
        expectedSnapshotId: null,
      );
      expect(occupied.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(1));

      final stale = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:stale',
          ruleVersion: 'v-stale',
          digest: 'digest:stale',
          createdAt: _t1,
        ),
        expectedSnapshotId: 'missing',
      );
      expect(stale.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');
      expect(await repo.readStreamRuleSnapshot('scope:a', 'snap:stale'), isNull);

      final second = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v2',
          digest: 'digest:2',
          createdAt: _t1,
        ),
        expectedSnapshotId: 'snap:1',
      );
      expect(second.outcome, StreamRuleSnapshotSaveOutcome.added);
      expect(second.snapshot!.snapshotId, 'snap:2');
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:2');
      expect(
        (await repo.listStreamRuleSnapshots('scope:a')).map((item) => item.snapshotId),
        ['snap:2', 'snap:1'],
      );

      final late = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:3',
          ruleVersion: 'v3',
          digest: 'digest:3',
          createdAt: _t2,
        ),
        expectedSnapshotId: 'snap:1',
      );
      expect(late.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:2');
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(2));

      final otherScope = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          scopeKey: 'scope:b',
          ruleVersion: 'v1',
          digest: 'digest:b1',
          createdAt: _t2,
        ),
        expectedSnapshotId: null,
      );
      expect(otherScope.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect(await repo.latestStreamRuleSnapshot('scope:b'), isNull);
      expect(await repo.latestStreamRuleSnapshot('scope:a'), isNotNull);
    });

    test('compareAndSave rejects old time, same-id rewrites and stale rollback ABA', () async {
      final first = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(),
        expectedSnapshotId: null,
      );
      expect(first.outcome, StreamRuleSnapshotSaveOutcome.added);
      final second = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v2',
          digest: 'digest:2',
          createdAt: _t1,
        ),
        expectedSnapshotId: 'snap:1',
      );
      expect(second.outcome, StreamRuleSnapshotSaveOutcome.added);

      final oldTime = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:old-time',
          ruleVersion: 'v-old',
          digest: 'digest:old',
          createdAt: _t0,
        ),
        expectedSnapshotId: 'snap:2',
      );
      expect(oldTime.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:2');

      final sameIdDiff = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v-different',
          digest: 'digest:different',
          rules: <String, Object?>{'name': 'Changed'},
          createdAt: _t2,
        ),
        expectedSnapshotId: 'snap:2',
      );
      expect(sameIdDiff.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      final storedSecond = await repo.readStreamRuleSnapshot('scope:a', 'snap:2');
      expect(storedSecond!.ruleVersion, 'v2');
      expect(storedSecond.digest, 'digest:2');
      expect(storedSecond.rules, containsPair('name', 'Fixture'));

      final sameIdSame = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:2',
          ruleVersion: 'v2',
          digest: 'digest:2',
          createdAt: _t1,
        ),
        expectedSnapshotId: 'snap:2',
      );
      expect(sameIdSame.outcome, StreamRuleSnapshotSaveOutcome.duplicate);
      expect((await repo.listStreamRuleSnapshots('scope:a')), hasLength(2));

      final reusedOldId = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(),
        expectedSnapshotId: 'snap:2',
      );
      expect(reusedOldId.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:2');

      final removed = await repo.rollbackStreamRuleSnapshots(
        'scope:a',
        toSnapshotId: 'snap:1',
      );
      expect(removed, 1);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');
      final staleAfterRollback = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'snap:after-rollback',
          ruleVersion: 'v-after',
          digest: 'digest:after',
          createdAt: _t2,
        ),
        expectedSnapshotId: 'snap:2',
      );
      expect(staleAfterRollback.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(1));
    });

    test('concurrent disable or revoke wins over stale updates and connections serialize', () async {
      const scope = 'scope:policy';
      final on = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'policy:on',
          scopeKey: scope,
          ruleVersion: 'index:1',
          digest: 'digest:on',
          rules: _k1Rules(),
          createdAt: _t0,
        ),
        expectedSnapshotId: null,
      );
      expect(on.outcome, StreamRuleSnapshotSaveOutcome.added);
      final off = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'policy:off',
          scopeKey: scope,
          ruleVersion: 'index:2',
          digest: 'digest:off',
          rules: _k1Rules(enabled: false, revoked: true),
          createdAt: _t1,
        ),
        expectedSnapshotId: 'policy:on',
      );
      expect(off.outcome, StreamRuleSnapshotSaveOutcome.added);
      final latestOff = await repo.latestStreamRuleSnapshot(scope);
      expect(latestOff!.snapshotId, 'policy:off');
      expect(latestOff.rules['enabled'], isFalse);
      expect(latestOff.rules['revoked'], isTrue);

      final staleReenable = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'policy:reenable',
          scopeKey: scope,
          ruleVersion: 'index:3',
          digest: 'digest:reenable',
          rules: _k1Rules(enabled: true, revoked: false),
          createdAt: _t2,
        ),
        expectedSnapshotId: 'policy:on',
      );
      expect(staleReenable.outcome, StreamRuleSnapshotSaveOutcome.conflict);
      final stillOff = await repo.latestStreamRuleSnapshot(scope);
      expect(stillOff!.snapshotId, 'policy:off');
      expect(stillOff.rules['enabled'], isFalse);
      expect(stillOff.rules['revoked'], isTrue);
      expect(await repo.listStreamRuleSnapshots(scope), hasLength(2));

      const raceScope = 'scope:race';
      final base = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'race:base',
          scopeKey: raceScope,
          ruleVersion: 'index:0',
          digest: 'digest:race-base',
          rules: _k1Rules(),
          createdAt: _t0,
        ),
        expectedSnapshotId: null,
      );
      expect(base.outcome, StreamRuleSnapshotSaveOutcome.added);
      final race = await Future.wait(<Future<StreamRuleSnapshotSaveResult>>[
        repo.compareAndSaveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: 'race:disable',
            scopeKey: raceScope,
            ruleVersion: 'index:1',
            digest: 'digest:race-disable',
            rules: _k1Rules(enabled: false, revoked: true),
            createdAt: _t1,
          ),
          expectedSnapshotId: 'race:base',
        ),
        repo.compareAndSaveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: 'race:update',
            scopeKey: raceScope,
            ruleVersion: 'index:2',
            digest: 'digest:race-update',
            rules: _k1Rules(version: '1.2.0'),
            createdAt: _t1,
          ),
          expectedSnapshotId: 'race:base',
        ),
      ]);
      expect(
        race.where((result) => result.outcome == StreamRuleSnapshotSaveOutcome.added),
        hasLength(1),
      );
      expect(
        race.where((result) => result.outcome == StreamRuleSnapshotSaveOutcome.conflict),
        hasLength(1),
      );
      final winner = race.firstWhere(
        (result) => result.outcome == StreamRuleSnapshotSaveOutcome.added,
      );
      final raceLatest = await repo.latestStreamRuleSnapshot(raceScope);
      expect(raceLatest!.snapshotId, winner.snapshot!.snapshotId);
      expect(await repo.listStreamRuleSnapshots(raceScope), hasLength(2));

      final secondRepo = await SqliteLibraryRepository.open(data);
      try {
        final cross = await Future.wait(<Future<StreamRuleSnapshotSaveResult>>[
          repo.compareAndSaveStreamRuleSnapshot(
            _ruleSnapshot(
              snapshotId: 'race:conn-a',
              scopeKey: raceScope,
              ruleVersion: 'index:3',
              digest: 'digest:conn-a',
              rules: _k1Rules(version: '1.3.0'),
              createdAt: _t2,
            ),
            expectedSnapshotId: raceLatest.snapshotId,
          ),
          secondRepo.compareAndSaveStreamRuleSnapshot(
            _ruleSnapshot(
              snapshotId: 'race:conn-b',
              scopeKey: raceScope,
              ruleVersion: 'index:4',
              digest: 'digest:conn-b',
              rules: _k1Rules(version: '1.4.0'),
              createdAt: _t2,
            ),
            expectedSnapshotId: raceLatest.snapshotId,
          ),
        ]);
        expect(
          cross.where((result) => result.outcome == StreamRuleSnapshotSaveOutcome.added),
          hasLength(1),
        );
        expect(
          cross.where((result) => result.outcome == StreamRuleSnapshotSaveOutcome.conflict),
          hasLength(1),
        );
        final crossWinner = cross.firstWhere(
          (result) => result.outcome == StreamRuleSnapshotSaveOutcome.added,
        );
        expect(
          (await repo.latestStreamRuleSnapshot(raceScope))!.snapshotId,
          crossWinner.snapshot!.snapshotId,
        );
        expect(await repo.listStreamRuleSnapshots(raceScope), hasLength(3));
      } finally {
        await secondRepo.close();
      }
    });

    test('compareAndSave persists K1 flat index changes across restart', () async {
      const scope = 'scope:index';
      final initial = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'index:1',
          scopeKey: scope,
          ruleVersion: 'index:v1',
          digest: 'digest:index1',
          rules: _k1Rules(),
          createdAt: _t0,
        ),
        expectedSnapshotId: null,
      );
      expect(initial.outcome, StreamRuleSnapshotSaveOutcome.added);
      final latestInitial = await repo.latestStreamRuleSnapshot(scope);
      final initialIndex = latestInitial!.rules['index'] as List<Object?>;
      expect(initialIndex, hasLength(13));
      final firstEntry = initialIndex.first as Map<String, Object?>;
      expect(
        firstEntry.keys.toSet(),
        <String>{
          'name',
          'version',
          'useNativePlayer',
          'antiCrawlerEnabled',
          'author',
          'lastUpdate',
        },
      );
      expect(firstEntry['name'], 'sample-1');
      expect(firstEntry['version'], '1.0.0');
      expect(firstEntry['useNativePlayer'], isTrue);
      expect(firstEntry['antiCrawlerEnabled'], isFalse);
      expect(firstEntry['author'], 'local-fixture');
      expect(firstEntry['lastUpdate'], '2026-12-17T00:00:00Z');
      expect(latestInitial.rules['ruleRoot'], 'fixture-rule.json');

      final updated = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'index:2',
          scopeKey: scope,
          ruleVersion: 'index:v2',
          digest: 'digest:index2',
          rules: _k1Rules(version: '1.1.0', author: 'updated-fixture'),
          createdAt: _t1,
        ),
        expectedSnapshotId: 'index:1',
      );
      expect(updated.outcome, StreamRuleSnapshotSaveOutcome.added);
      final stale = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'index:stale',
          scopeKey: scope,
          ruleVersion: 'index:v3',
          digest: 'digest:index3',
          rules: _k1Rules(version: '1.2.0'),
          createdAt: _t2,
        ),
        expectedSnapshotId: 'index:1',
      );
      expect(stale.outcome, StreamRuleSnapshotSaveOutcome.conflict);

      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      expect(repo.schemaVersion, 4);
      final afterRestart = await repo.latestStreamRuleSnapshot(scope);
      expect(afterRestart!.snapshotId, 'index:2');
      final updatedIndex = afterRestart.rules['index'] as List<Object?>;
      expect(updatedIndex, hasLength(13));
      final updatedFirst = updatedIndex.first as Map<String, Object?>;
      expect(updatedFirst['version'], '1.1.0');
      expect(updatedFirst['author'], 'updated-fixture');
      expect(updatedFirst['antiCrawlerEnabled'], isFalse);
      expect(updatedFirst['useNativePlayer'], isTrue);
    });

    test('compareAndSave keeps sensitive field rejection and current snapshot', () async {
      final seeded = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(),
        expectedSnapshotId: null,
      );
      expect(seeded.outcome, StreamRuleSnapshotSaveOutcome.added);
      final rejectedRules = <Map<String, Object?>>[
        <String, Object?>{
          'headers': <String, Object?>{'X-Test': '1'},
        },
        <String, Object?>{'token': 'secret'},
        <String, Object?>{
          'baseUrl': 'https://alpha.example.test/?api_key=abc',
        },
        <String, Object?>{
          'url': 'https://cdn.example.test/a.m3u8?expires=1&signature=xyz',
        },
      ];
      var index = 0;
      for (final rules in rejectedRules) {
        index += 1;
        await _expectFailure(
          () => repo.compareAndSaveStreamRuleSnapshot(
            _ruleSnapshot(
              snapshotId: 'snap:reject-$index',
              ruleVersion: 'reject:$index',
              digest: 'digest:reject-$index',
              rules: rules,
              createdAt: _t1,
            ),
            expectedSnapshotId: 'snap:1',
          ),
          throwsA(isA<StreamStorageRejected>()),
        );
      }
      await _expectFailure(
        () => repo.compareAndSaveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: 'snap:reject-label',
            ruleVersion: 'reject:label',
            digest: 'digest:reject-label',
            sourceLabel: 'cookie=session-value',
            createdAt: _t1,
          ),
          expectedSnapshotId: 'snap:1',
        ),
        throwsA(isA<StreamStorageRejected>()),
      );
      final latest = await repo.latestStreamRuleSnapshot('scope:a');
      expect(latest!.snapshotId, 'snap:1');
      expect(await repo.listStreamRuleSnapshots('scope:a'), hasLength(1));
    });

    test('compareAndSave failure is atomic, survives restart and keeps legacy v4 readable', () async {
      expect(repo.schemaVersion, 4);
      final legacy = await repo.saveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'legacy:1',
          scopeKey: 'scope:v4',
          ruleVersion: 'legacy:v1',
          digest: 'legacy:digest1',
          createdAt: _t0,
        ),
      );
      expect(legacy.outcome, StreamRuleSnapshotSaveOutcome.added);

      await repo.close();
      final dbPath = data.child(p.join('library', 'vela.db'));
      final raw = sqlite3.open(dbPath);
      try {
        expect(raw.select('PRAGMA user_version').single.values.single, 4);
        expect(
          raw
              .select('PRAGMA table_info(stream_rule_snapshots)')
              .map((row) => row['name'])
              .toList(),
          <String>[
            'snapshot_id',
            'scope_key',
            'rule_version',
            'digest',
            'rules_json',
            'source_label',
            'observed_at',
            'created_at',
          ],
        );
        expect(
          raw.select('SELECT count(*) AS n FROM stream_rule_snapshots').single['n'],
          1,
        );
      } finally {
        raw.close();
      }
      repo = await SqliteLibraryRepository.open(data);
      expect(repo.schemaVersion, 4);
      expect(
        (await repo.latestStreamRuleSnapshot('scope:v4'))!.snapshotId,
        'legacy:1',
      );
      expect(
        (await repo.listStreamRuleSnapshots('scope:v4')).map((item) => item.snapshotId),
        ['legacy:1'],
      );

      await _expectFailure(
        () => repo.compareAndSaveStreamRuleSnapshot(
          _ruleSnapshot(
            snapshotId: 'v4:new',
            scopeKey: 'scope:v4',
            ruleVersion: 'legacy:v2',
            digest: 'legacy:digest2',
            createdAt: _t1,
          ),
          expectedSnapshotId: 'legacy:1',
          fault: StreamRuleSnapshotFault.afterComparisonBeforeInsert,
        ),
        throwsStateError,
      );
      expect(
        (await repo.latestStreamRuleSnapshot('scope:v4'))!.snapshotId,
        'legacy:1',
      );
      expect(await repo.listStreamRuleSnapshots('scope:v4'), hasLength(1));

      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      expect(
        (await repo.latestStreamRuleSnapshot('scope:v4'))!.snapshotId,
        'legacy:1',
      );
      final retried = await repo.compareAndSaveStreamRuleSnapshot(
        _ruleSnapshot(
          snapshotId: 'v4:new',
          scopeKey: 'scope:v4',
          ruleVersion: 'legacy:v2',
          digest: 'legacy:digest2',
          createdAt: _t1,
        ),
        expectedSnapshotId: 'legacy:1',
      );
      expect(retried.outcome, StreamRuleSnapshotSaveOutcome.added);
      expect(retried.snapshot!.snapshotId, 'v4:new');

      await repo.close();
      repo = await SqliteLibraryRepository.open(data);
      expect(
        (await repo.latestStreamRuleSnapshot('scope:v4'))!.snapshotId,
        'v4:new',
      );
      expect(
        (await repo.listStreamRuleSnapshots('scope:v4')).map((item) => item.snapshotId),
        ['v4:new', 'legacy:1'],
      );
    });
  });

  group('stream favorites', () {
    test('adds, updates, reads and removes work and chapter favorites', () async {
      final added = await repo.addStreamFavorite(
        workId: 'series:work',
        label: '追番',
        payload: <String, Object?>{'bangumiId': 12},
        now: _t0,
      );
      expect(added.favoriteId, startsWith('fav_'));
      expect(added.chapterKey, '');
      expect(added.label, '追番');
      expect(added.payload, {'bangumiId': 12});
      expect(added.createdAt, _t0);
      expect(added.updatedAt, _t0);

      final read = await repo.readStreamFavorite('series:work');
      expect(read!.favoriteId, added.favoriteId);
      expect(await repo.readStreamFavorite('series:work', chapterKey: 's01e01'), isNull);

      final chapter = await repo.addStreamFavorite(
        workId: 'series:work',
        chapterKey: 's01e01',
        favoriteId: 'fav:explicit',
        label: '第1话',
        now: _t1,
      );
      expect(chapter.favoriteId, 'fav:explicit');
      expect(chapter.chapterKey, 's01e01');

      final updated = await repo.addStreamFavorite(
        workId: 'series:work',
        label: '追番更新',
        payload: <String, Object?>{'bangumiId': 12, 'pinned': true},
        now: _t2,
      );
      expect(updated.favoriteId, added.favoriteId);
      expect(updated.createdAt, _t0);
      expect(updated.updatedAt, _t2);
      expect(updated.label, '追番更新');
      expect(updated.payload, {'bangumiId': 12, 'pinned': true});

      await _expectFailure(
        () => repo.addStreamFavorite(
          workId: 'series:work',
          favoriteId: 'fav:other',
          now: _t3,
        ),
        _rejected('favorite_conflict'),
      );

      final all = await repo.listStreamFavorites();
      expect(all.map((item) => item.favoriteId), [added.favoriteId, 'fav:explicit']);

      expect(await repo.removeStreamFavorite('series:work', chapterKey: 's01e01'), isTrue);
      expect(await repo.readStreamFavorite('series:work', chapterKey: 's01e01'), isNull);
      expect(await repo.readStreamFavorite('series:work'), isNotNull);
      expect(await repo.removeStreamFavorite('series:work', chapterKey: 's01e01'), isFalse);
    });

    test('rejects credentials, headers and temporary URLs in favorites', () async {
      await _expectFailure(
        () => repo.addStreamFavorite(
          workId: 'series:work',
          payload: <String, Object?>{'token': 'secret'},
        ),
        _rejected('secret_field'),
      );
      await _expectFailure(
        () => repo.addStreamFavorite(
          workId: 'series:work',
          payload: <String, Object?>{
            'headers': <String, Object?>{'Authorization': 'x'},
          },
        ),
        _rejected('header_not_allowed'),
      );
      await _expectFailure(
        () => repo.addStreamFavorite(
          workId: 'series:work',
          payload: <String, Object?>{
            'url': 'https://cdn.example.test/a.m3u8?token=abc',
          },
        ),
        _rejected('sensitive_url'),
      );
      await _expectFailure(
        () => repo.addStreamFavorite(
          workId: 'series:work',
          label: 'Bearer abcdef',
        ),
        _rejected('secret_field'),
      );
      expect(await repo.listStreamFavorites(), isEmpty);
    });
  });

  test('independent restart preserves data and isolates separate libraries', () async {
    final id = _identity();
    await repo.writeStreamProgress(
      identity: id,
      positionMs: 4321,
      durationMs: 240000,
      watchedMs: 4000,
      completed: false,
      revision: 2,
      expectedRevision: 0,
      updatedAt: _t0,
    );
    await repo.appendStreamBinding(_binding());
    await repo.saveStreamRuleSnapshot(_ruleSnapshot());
    await repo.addStreamFavorite(
      workId: 'series:work',
      label: '追番',
      now: _t0,
    );
    await repo.flush();
    await repo.close();

    final dbPath = data.child(p.join('library', 'vela.db'));
    final libraryDir = Directory(p.dirname(dbPath));
    final dbFiles = libraryDir
        .listSync()
        .whereType<File>()
        .map((file) => p.basename(file.path))
        .where((name) => name.endsWith('.db'))
        .toList();
    expect(dbFiles, ['vela.db']);

    final raw = sqlite3.open(dbPath);
    try {
      expect(raw.select('PRAGMA user_version').single.values.single, 4);
      expect(raw.select('SELECT count(*) AS n FROM stream_progress').single['n'], 1);
      expect(raw.select('SELECT count(*) AS n FROM stream_bindings').single['n'], 1);
      expect(raw.select('SELECT count(*) AS n FROM stream_rule_snapshots').single['n'], 1);
      expect(raw.select('SELECT count(*) AS n FROM stream_favorites').single['n'], 1);
    } finally {
      raw.close();
    }

    repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 4);
    final progress = await repo.readStreamProgress(id);
    expect(progress!.positionMs, 4321);
    expect(progress.revision, 2);
    expect((await repo.readStreamBinding('binding:1'))!.evidence, {'digest': 'abc'});
    expect((await repo.latestStreamRuleSnapshot('scope:a'))!.snapshotId, 'snap:1');
    expect((await repo.readStreamFavorite('series:work'))!.label, '追番');

    final otherDir = await Directory.systemTemp.createTemp('vela-stream-other-');
    final otherData = VelaDataDir.resolve({'LOCALAPPDATA': otherDir.path});
    final otherRepo = await SqliteLibraryRepository.open(otherData);
    try {
      expect(await otherRepo.readStreamProgress(id), isNull);
      expect(await otherRepo.readStreamBinding('binding:1'), isNull);
      expect(await otherRepo.readStreamBindingsForResource('resource:1', 'res-r1'), isEmpty);
      expect(await otherRepo.latestStreamRuleSnapshot('scope:a'), isNull);
      expect(await otherRepo.listStreamFavorites(), isEmpty);
    } finally {
      await otherRepo.close();
      if (await otherDir.exists()) await otherDir.delete(recursive: true);
    }
  });
}
