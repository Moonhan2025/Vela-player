// Stage 1 v0.10.0 W2 — lossless watch-history migration and exact episode
// identity inheritance for local watch progress and danmaku bindings.
//
// Red lines under test:
//  * `vela_state.json` stays readable from every v0.9.6 (envelope-less) file,
//    upgrades to the versioned envelope on the next write, and only a truly
//    corrupt document is archived as `.corrupt.bak`.
//  * Inheritance runs through the frozen `matchExactMediaEpisode` tiers and
//    never guesses across seasons, SP/OVA records or conflicting Bangumi IDs.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

const _hashA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _hashB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _hashC = 'cccccccccccccccccccccccccccccccc';
const _hashD = 'dddddddddddddddddddddddddddddddd';

final _openedAt = DateTime.now().subtract(const Duration(days: 1));

MediaEpisodeIdentity _identity({
  String? hash,
  int? bangumiId,
  String? seriesKey,
  int? episodeNumber,
  String episodeKey = 'episode',
}) {
  return MediaEpisodeIdentity(
    episodeKey: episodeKey,
    series: MediaIdentity(
      canonicalId: (seriesKey ?? 'series').toLowerCase(),
      title: seriesKey ?? 'Series',
      bangumiId: bangumiId,
      seriesKey: seriesKey,
    ),
    episodeIndex: episodeNumber ?? 1,
    episodeNumber: episodeNumber,
    partialFileHash16Mb: hash,
  );
}

RecentWatchEntry _watchEntry({
  required String locator,
  String? hash,
  int? bangumiId,
  String? seriesKey,
  int? episodeNumber,
  Duration position = const Duration(minutes: 12),
  Duration duration = const Duration(minutes: 24),
  DateTime? openedAt,
  int slot = 0,
}) {
  return RecentWatchEntry(
    locator: locator,
    displayTitle: p.basename(locator),
    episodeKey: hash == null ? 'local-${locator.toLowerCase()}' : 'md5-$hash',
    lastPosition: position,
    duration: duration,
    lastOpenedAt: openedAt ?? _openedAt,
    lastSlot: slot,
    partialHash16Mb: hash,
    bangumiSubjectId: bangumiId,
    seriesKey: seriesKey,
    episodeNumber: episodeNumber,
  );
}

DanmakuEpisodeBinding _binding({
  required String canonicalId,
  required String episodeKey,
  required int episodeId,
  DateTime? updatedAt,
  bool isManual = false,
}) {
  return DanmakuEpisodeBinding(
    mediaCanonicalId: canonicalId,
    episodeKey: episodeKey,
    episodeId: episodeId,
    label: 'label-$episodeId',
    serverUrl: 'http://127.0.0.1:9321',
    serverLabel: 'danmu_api',
    updatedAt: updatedAt ?? _openedAt,
    isManual: isManual,
  );
}

/// A byte-accurate v0.9.6 `vela_state.json`: plain JSON, no envelope.
Map<String, Object?> _legacyDocument() => <String, Object?>{
  'version': 1,
  'recent': <Object?>[
    <String, Object?>{
      'locator': 'D:/WEB/[Group] Frieren - 05 [1080p].mkv',
      'displayTitle': '[Group] Frieren - 05 [1080p].mkv',
      'episodeKey': 'md5-$_hashA',
      'lastPositionMs': 720000,
      'durationMs': 1440000,
      'lastOpenedAt': '2026-11-30T10:00:00.000',
      'lastSlot': 2,
      'partialHash16Mb': _hashA,
      'bangumiSubjectId': 400602,
      'bangumiChineseTitle': '葬送的芙莉莲',
    },
  ],
  'displayOverrides': <String, Object?>{'md5-$_hashA': '我的芙莉莲'},
};

void main() {
  late Directory tempDir;
  late String stateFile;
  late String bindingsFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_w2_identity_');
    stateFile = p.join(tempDir.path, 'vela_state.json');
    bindingsFile = p.join(tempDir.path, 'vela_danmaku_bindings.json');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  bool backupExists(String file) => File('$file.corrupt.bak').existsSync();

  group('watch history · v0.9.6 legacy migration', () {
    test('a real envelope-less document loads losslessly and is never archived',
        () async {
      final legacy = jsonEncode(_legacyDocument());
      await File(stateFile).writeAsString(legacy);

      final store = LocalWatchHistoryStore(stateFilePath: stateFile);
      await store.load();

      expect(backupExists(stateFile), isFalse,
          reason: 'a valid legacy document must never be treated as corrupt');
      expect(store.entries, hasLength(1));
      final entry = store.entries.single;
      expect(entry.locator, 'D:/WEB/[Group] Frieren - 05 [1080p].mkv');
      expect(entry.lastPosition, const Duration(minutes: 12));
      expect(entry.lastSlot, 2);
      expect(entry.partialHash16Mb, _hashA);
      expect(entry.bangumiSubjectId, 400602);
      expect(entry.seriesKey, isNull, reason: 'legacy records lack the new keys');
      expect(entry.episodeNumber, isNull);
      expect(store.getManualTitle('md5-$_hashA'), '我的芙莉莲');
    });

    test('the next write upgrades the document to the versioned envelope',
        () async {
      await File(stateFile).writeAsString(jsonEncode(_legacyDocument()));
      final store = LocalWatchHistoryStore(stateFilePath: stateFile);
      await store.load();

      await store.upsert(_watchEntry(
        locator: 'D:/WEB/[Group] Frieren - 06 [1080p].mkv',
        hash: _hashB,
        bangumiId: 400602,
        seriesKey: 'Frieren S1',
        episodeNumber: 6,
        openedAt: _openedAt.add(const Duration(hours: 1)),
      ));

      final raw = jsonDecode(await File(stateFile).readAsString());
      expect(raw, isA<Map<String, Object?>>());
      final envelope = raw! as Map<String, Object?>;
      expect(envelope['schemaVersion'], isA<int>(),
          reason: 'writes must use the versioned envelope');
      final payload = envelope['payload']! as Map<String, Object?>;
      final recent = payload['recent']! as List<Object?>;
      expect(recent, hasLength(2));
      final upgraded = recent
          .cast<Map<String, Object?>>()
          .firstWhere((e) => e['episodeNumber'] == 6);
      expect(upgraded['seriesKey'], 'Frieren S1');
      expect(upgraded['partialHash16Mb'], _hashB);
      expect(payload['displayOverrides'], contains('md5-$_hashA'));
      expect(backupExists(stateFile), isFalse);

      final reopened = LocalWatchHistoryStore(stateFilePath: stateFile);
      await reopened.load();
      expect(reopened.entries, hasLength(2),
          reason: 'the legacy entry survives the envelope upgrade');
      expect(reopened.getManualTitle('md5-$_hashA'), '我的芙莉莲');
    });

    test('only a truncated document is archived and the store fails open',
        () async {
      const corrupt = '{ "version": 1, "recent": [';
      await File(stateFile).writeAsString(corrupt);

      final store = LocalWatchHistoryStore(stateFilePath: stateFile);
      await store.load();

      expect(store.entries, isEmpty, reason: 'corruption must never block startup');
      expect(backupExists(stateFile), isTrue);
      expect(await File('$stateFile.corrupt.bak').readAsString(), corrupt);

      await store.upsert(_watchEntry(locator: 'D:/A/one.mkv', hash: _hashA));
      final recovered = LocalWatchHistoryStore(stateFilePath: stateFile);
      await recovered.load();
      expect(recovered.entries, hasLength(1),
          reason: 'the next write must recover a readable document');
    });

    test('legacy records with empty new fields stay unconfirmed', () async {
      await File(stateFile).writeAsString(jsonEncode(<String, Object?>{
        'version': 1,
        'recent': <Object?>[
          <String, Object?>{
            'locator': 'D:/A/one.mkv',
            'displayTitle': 'one.mkv',
            'episodeKey': 'local-one',
            'lastPositionMs': 1000,
            'durationMs': 2000,
            'lastOpenedAt': '2026-11-30T10:00:00.000',
            'seriesKey': '   ',
            'episodeNumber': 0,
          },
        ],
      }));

      final store = LocalWatchHistoryStore(stateFilePath: stateFile);
      await store.load();
      expect(store.entries.single.seriesKey, isNull);
      expect(store.entries.single.episodeNumber, isNull);
    });
  });

  group('watch history · exact identity inheritance', () {
    late LocalWatchHistoryStore store;

    setUp(() async {
      store = LocalWatchHistoryStore(stateFilePath: stateFile);
    });

    test('tier 1 inherits a file that only moved directories', () async {
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));

      final match = store.findExactIdentityInheritance(_identity(
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));

      expect(match, isNotNull);
      expect(match!.tier, MediaEpisodeMatchTier.partialHash16Mb);
      expect(match.entry.locator, 'D:/WEB/Anime - 05.mkv');
      expect(match.entry.lastPosition, const Duration(minutes: 12));
    });

    test('tier 2 inherits a BDrip with a different hash', () async {
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        episodeNumber: 5,
      ));

      final match = store.findExactIdentityInheritance(_identity(
        hash: _hashB,
        bangumiId: 21,
        episodeNumber: 5,
      ));

      expect(match, isNotNull);
      expect(match!.tier, MediaEpisodeMatchTier.bangumiEpisode);
      expect(match.entry.lastPosition, const Duration(minutes: 12));
    });

    test('tier 3 inherits a renamed release with no Bangumi ID', () async {
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));

      final match = store.findExactIdentityInheritance(_identity(
        hash: _hashB,
        seriesKey: '  anime   S１ ',
        episodeNumber: 5,
      ));

      expect(match, isNotNull);
      expect(match!.tier, MediaEpisodeMatchTier.seriesEpisode);
      expect(match.entry.locator, 'D:/WEB/Anime - 05.mkv');
      expect(
        store.findExactIdentityInheritance(_identity(
          hash: _hashC,
          seriesKey: 'Anime-S1',
          episodeNumber: 5,
        )),
        isNull,
        reason: 'punctuation must stay significant across seasons',
      );
    });

    test('refuses a shared series key backed by different Bangumi IDs',
        () async {
      await store.upsert(_watchEntry(
        locator: 'D:/A/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));
      await store.upsert(_watchEntry(
        locator: 'D:/B/Anime - 05.mkv',
        hash: _hashB,
        bangumiId: 31,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        openedAt: _openedAt.add(const Duration(hours: 1)),
      ));

      expect(
        store.findExactIdentityInheritance(_identity(
          hash: _hashC,
          seriesKey: 'Anime S1',
          episodeNumber: 5,
        )),
        isNull,
        reason: 'a conflicting subject under one series key is unsafe',
      );
    });

    test('keeps seasons separate and never crosses into another season',
        () async {
      await store.upsert(_watchEntry(
        locator: 'D:/S1/Anime - 05.mkv',
        hash: _hashA,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        position: const Duration(minutes: 10),
      ));
      await store.upsert(_watchEntry(
        locator: 'D:/S2/Anime - 05.mkv',
        hash: _hashB,
        seriesKey: 'Anime S2',
        episodeNumber: 5,
        position: const Duration(minutes: 20),
        openedAt: _openedAt.add(const Duration(hours: 1)),
      ));

      final seasonTwo = store.findExactIdentityInheritance(_identity(
        hash: _hashC,
        seriesKey: 'Anime S2',
        episodeNumber: 5,
      ));
      expect(seasonTwo?.entry.locator, 'D:/S2/Anime - 05.mkv');
      expect(seasonTwo?.entry.lastPosition, const Duration(minutes: 20));

      expect(
        store.findExactIdentityInheritance(_identity(
          hash: _hashD,
          seriesKey: 'Anime S3',
          episodeNumber: 5,
        )),
        isNull,
      );
    });

    test('an SP record sharing the season title is never inherited', () async {
      await store.upsert(_watchEntry(
        locator: 'D:/SP/Anime S1 - SP1.mkv',
        hash: _hashA,
        seriesKey: 'Anime S1 SP',
        episodeNumber: 1,
      ));

      expect(
        store.findExactIdentityInheritance(_identity(
          hash: _hashB,
          seriesKey: 'Anime S1',
          episodeNumber: 1,
        )),
        isNull,
      );
    });

    test('repeated versions of one episode still resolve to the newest',
        () async {
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        position: const Duration(minutes: 5),
      ));
      await store.upsert(_watchEntry(
        locator: 'D:/BD/Anime - 05.mkv',
        hash: _hashB,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        position: const Duration(minutes: 15),
        openedAt: _openedAt.add(const Duration(hours: 1)),
      ));

      final third = store.findExactIdentityInheritance(_identity(
        hash: _hashC,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));
      expect(third, isNotNull,
          reason: 'same-episode versions are distinct records, not ambiguity');
      expect(third!.tier, MediaEpisodeMatchTier.bangumiEpisode);
      expect(third.entry.locator, 'D:/BD/Anime - 05.mkv');
      expect(third.entry.lastPosition, const Duration(minutes: 15));
    });

    test('an unconfirmed episode number never falls back to the default',
        () async {
      await store.upsert(_watchEntry(
        locator: 'D:/A/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        episodeNumber: 5,
      ));

      expect(
        store.findExactIdentityInheritance(_identity(
          hash: _hashB,
          bangumiId: 21,
        )),
        isNull,
        reason: 'episodeIndex default 1 may not stand in for episodeNumber',
      );
    });

    test('the inherited evidence and new hash are persisted for the next open',
        () async {
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));
      await store.upsert(_watchEntry(
        locator: 'E:/BD/Anime - 05 BDRip.mkv',
        hash: _hashB,
        bangumiId: 21,
        episodeNumber: 5,
      ));

      final saved = store.entries
          .firstWhere((e) => e.locator == 'E:/BD/Anime - 05 BDRip.mkv');
      expect(saved.seriesKey, 'Anime S1',
          reason: 'evidence from the exact match is carried into the new row');
      expect(saved.episodeNumber, 5);
      expect(saved.partialHash16Mb, _hashB,
          reason: 'the new file hash is associated at save time');

      final reopened = LocalWatchHistoryStore(stateFilePath: stateFile);
      await reopened.load();
      final direct = reopened.findExactIdentityInheritance(_identity(
        hash: _hashB,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
      ));
      expect(direct?.tier, MediaEpisodeMatchTier.partialHash16Mb,
          reason: 'the persisted hash takes the fast tier next time');
    });
  });

  group('watch history · resume integration', () {
    test('a replaced BDrip resumes at the inherited position', () async {
      final store = LocalWatchHistoryStore(
        stateFilePath: stateFile,
        persistToDisk: false,
      );
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        bangumiId: 21,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        position: const Duration(minutes: 12),
      ));
      final provider = LocalFileMediaSourceProvider(historyStore: store);

      final request = provider.resolveLocalPlaybackStart(MediaItem(
        id: 'new',
        providerId: 'local_file',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Anime - 05 BDRip.mkv',
        locator: 'E:/BD/Anime - 05 BDRip.mkv',
        episodeIdentity: _identity(
          hash: _hashB,
          bangumiId: 21,
          seriesKey: 'Anime S1',
          episodeNumber: 5,
        ),
      ));

      expect(request.startPosition, const Duration(minutes: 12));
    });

    test('an inherited entry still restarts when it was near the end',
        () async {
      final store = LocalWatchHistoryStore(
        stateFilePath: stateFile,
        persistToDisk: false,
      );
      await store.upsert(_watchEntry(
        locator: 'D:/WEB/Anime - 05.mkv',
        hash: _hashA,
        seriesKey: 'Anime S1',
        episodeNumber: 5,
        position: const Duration(minutes: 23, seconds: 55),
      ));
      final provider = LocalFileMediaSourceProvider(historyStore: store);

      final request = provider.resolveLocalPlaybackStart(MediaItem(
        id: 'new',
        providerId: 'local_file',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Anime - 05 BDRip.mkv',
        locator: 'E:/BD/Anime - 05 BDRip.mkv',
        episodeIdentity: _identity(
          hash: _hashB,
          seriesKey: 'Anime S1',
          episodeNumber: 5,
        ),
      ));

      expect(request.startPosition, Duration.zero);
    });
  });

  group('danmaku bindings · exact identity inheritance', () {
    late DiskDanmakuBindingStore store;

    setUp(() {
      store = DiskDanmakuBindingStore(filePath: bindingsFile);
    });

    test('tier 1 re-keys a moved file by its derived content hash', () async {
      await store.put(_binding(
        canonicalId: 'frieren',
        episodeKey: 'md5-$_hashA',
        episodeId: 1001,
      ));

      final inherited = await store.resolveInherited(
        key: const DanmakuBindingKey(
          mediaCanonicalId: 'frieren-bd',
          episodeKey: 'md5-$_hashB',
        ),
        identity: _identity(hash: _hashA),
      );

      expect(inherited?.episodeId, 1001);
      expect(
        store
            .get(const DanmakuBindingKey(
              mediaCanonicalId: 'frieren-bd',
              episodeKey: 'md5-$_hashB',
            ))
            ?.episodeId,
        1001,
      );

      final reopened = DiskDanmakuBindingStore(filePath: bindingsFile);
      await reopened.load();
      expect(
        reopened
            .get(const DanmakuBindingKey(
              mediaCanonicalId: 'frieren-bd',
              episodeKey: 'md5-$_hashB',
            ))
            ?.episodeId,
        1001,
        reason: 'the inherited binding must survive a restart',
      );
    });

    test('tier 2 inherits a BDrip and preserves the manual flag', () async {
      await store.putWithIdentity(
        _binding(
          canonicalId: 'frieren',
          episodeKey: 'md5-$_hashA',
          episodeId: 1001,
          isManual: true,
        ),
        _identity(hash: _hashA, bangumiId: 21, episodeNumber: 5),
      );

      final inherited = await store.resolveInherited(
        key: const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'md5-$_hashB',
        ),
        identity: _identity(hash: _hashB, bangumiId: 21, episodeNumber: 5),
      );

      expect(inherited?.episodeId, 1001);
      expect(inherited?.isManual, isTrue);
      final raw = jsonDecode(await File(bindingsFile).readAsString())
          as Map<String, Object?>;
      final index = raw['identityIndex']! as List<Object?>;
      final newRecord = index
          .cast<Map<String, Object?>>()
          .firstWhere((e) => e['episodeKey'] == 'md5-$_hashB');
      expect(newRecord['partialHash16Mb'], _hashB,
          reason: 'the new file hash is associated when inheriting');
      expect(newRecord['seriesKey'], isNull);
      expect(newRecord['episodeNumber'], 5);
    });

    test('tier 3 inherits across release groups within one season', () async {
      await store.putWithIdentity(
        _binding(
          canonicalId: 'old-group',
          episodeKey: 'md5-$_hashA',
          episodeId: 2002,
        ),
        _identity(hash: _hashA, seriesKey: 'Anime S1', episodeNumber: 5),
      );

      final inherited = await store.resolveInherited(
        key: const DanmakuBindingKey(
          mediaCanonicalId: 'new-group',
          episodeKey: 'md5-$_hashB',
        ),
        identity: _identity(
          hash: _hashB,
          seriesKey: 'Anime S1',
          episodeNumber: 5,
        ),
      );

      expect(inherited?.episodeId, 2002);
    });

    test('refuses conflicting subjects, seasons and SP records', () async {
      await store.putWithIdentity(
        _binding(canonicalId: 'a', episodeKey: 'md5-$_hashA', episodeId: 1),
        _identity(hash: _hashA, bangumiId: 21, seriesKey: 'Anime S1', episodeNumber: 5),
      );
      await store.putWithIdentity(
        _binding(canonicalId: 'b', episodeKey: 'md5-$_hashB', episodeId: 2),
        _identity(hash: _hashB, bangumiId: 31, seriesKey: 'Anime S1', episodeNumber: 5),
      );
      await store.putWithIdentity(
        _binding(canonicalId: 'sp', episodeKey: 'md5-$_hashC', episodeId: 3),
        _identity(hash: _hashC, seriesKey: 'Anime S1 SP', episodeNumber: 1),
      );

      expect(
        await store.resolveInherited(
          key: const DanmakuBindingKey(
            mediaCanonicalId: 'x',
            episodeKey: 'md5-$_hashD',
          ),
          identity: _identity(
            hash: _hashD,
            seriesKey: 'Anime S1',
            episodeNumber: 5,
          ),
        ),
        isNull,
      );
      expect(
        await store.resolveInherited(
          key: const DanmakuBindingKey(
            mediaCanonicalId: 'x',
            episodeKey: 'md5-$_hashD',
          ),
          identity: _identity(
            hash: _hashD,
            seriesKey: 'Anime S1',
            episodeNumber: 1,
          ),
        ),
        isNull,
        reason: 'the SP season key must not answer a main-season query',
      );
    });

    test('an expired binding is not inherited', () async {
      await store.putWithIdentity(
        _binding(
          canonicalId: 'frieren',
          episodeKey: 'md5-$_hashA',
          episodeId: 1001,
          updatedAt: DateTime.now().subtract(const Duration(days: 30)),
        ),
        _identity(hash: _hashA, bangumiId: 21, episodeNumber: 5),
      );

      final inherited = await store.resolveInherited(
        key: const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'md5-$_hashB',
        ),
        identity: _identity(hash: _hashB, bangumiId: 21, episodeNumber: 5),
      );

      expect(inherited, isNull);
    });
  });

  group('concurrent writes', () {
    test('parallel history writes stay serialized and readable', () async {
      final store = LocalWatchHistoryStore(stateFilePath: stateFile);
      await Future.wait([
        for (var i = 0; i < 20; i++)
          store.upsert(_watchEntry(
            locator: 'D:/A/episode-$i.mkv',
            hash: i.isEven ? _hashA : _hashB,
            openedAt: _openedAt.add(Duration(minutes: i)),
          )),
      ]);

      final raw = jsonDecode(await File(stateFile).readAsString())
          as Map<String, Object?>;
      expect(raw['schemaVersion'], isA<int>());
      expect(
        (raw['payload']! as Map<String, Object?>)['recent'],
        hasLength(20),
      );
      expect(await File('$stateFile.tmp').exists(), isFalse);

      final reopened = LocalWatchHistoryStore(stateFilePath: stateFile);
      await reopened.load();
      expect(reopened.entries, hasLength(20));
    });

    test('parallel binding writes stay serialized and readable', () async {
      final store = DiskDanmakuBindingStore(filePath: bindingsFile);
      await Future.wait([
        for (var i = 0; i < 20; i++)
          store.putWithIdentity(
            _binding(
              canonicalId: 'series',
              episodeKey: 'md5-${i.toRadixString(16).padLeft(32, '0')}',
              episodeId: 5000 + i,
            ),
            _identity(
              hash: i.toRadixString(16).padLeft(32, '0'),
              bangumiId: 21,
              episodeNumber: i + 1,
            ),
          ),
      ]);

      final raw = jsonDecode(await File(bindingsFile).readAsString())
          as Map<String, Object?>;
      expect((raw['bindings']! as List<Object?>), hasLength(20));
      expect((raw['identityIndex']! as List<Object?>), hasLength(20));
      expect(await File('$bindingsFile.tmp').exists(), isFalse);

      final reopened = DiskDanmakuBindingStore(filePath: bindingsFile);
      await reopened.load();
      expect(reopened.length, 20);
    });
  });
}