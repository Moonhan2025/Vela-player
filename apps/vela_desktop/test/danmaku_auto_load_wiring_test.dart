// C2 progressive-load wiring coverage: the disk-backed binding store, the
// pipeline's phase-1/phase-2 split, and the `onPartialResults` passthrough.
//
// Deliberately separate from `sidecar_search_deadline_test.dart` (which owns
// the frozen client budget contract) and from the shared widget harnesses.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

void main() {
  group('DiskDanmakuBindingStore', () {
    late Directory tempDir;
    late String bindingFile;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_bindings_');
      bindingFile = p.join(tempDir.path, 'vela_danmaku_bindings.json');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    DanmakuEpisodeBinding binding({
      String episodeKey = 'ep-1',
      int episodeId = 1001,
      bool isManual = false,
      DateTime? updatedAt,
    }) {
      return DanmakuEpisodeBinding(
        mediaCanonicalId: 'frieren',
        episodeKey: episodeKey,
        episodeId: episodeId,
        label: '葬送的芙莉莲 · 第1话',
        serverUrl: 'http://127.0.0.1:9321/87654321',
        serverLabel: 'danmu_api',
        updatedAt: updatedAt ?? DateTime.now(),
        isManual: isManual,
      );
    }

    test('persists bindings to its own file and reloads them', () async {
      final store = DiskDanmakuBindingStore(filePath: bindingFile);
      await store.load();
      await store.put(binding(isManual: true));

      expect(File(bindingFile).existsSync(), isTrue);
      // Must never piggyback on the watch-history document.
      expect(bindingFile.endsWith('vela_state.json'), isFalse);

      final decoded = jsonDecode(await File(bindingFile).readAsString());
      expect(decoded, isA<Map<String, Object?>>());
      expect((decoded as Map<String, Object?>)['version'],
          DiskDanmakuBindingStore.schemaVersion);

      final reopened = DiskDanmakuBindingStore(filePath: bindingFile);
      await reopened.load();
      final restored = reopened.get(
        const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-1',
        ),
      );
      expect(restored, isNotNull);
      expect(restored!.episodeId, 1001);
      expect(restored.isManual, isTrue);
    });

    test('survives a corrupt document and still accepts new writes', () async {
      await File(bindingFile).writeAsString('{ not json at all');
      final store = DiskDanmakuBindingStore(filePath: bindingFile);
      await store.load();
      expect(store.length, 0);

      await store.put(binding());
      final reopened = DiskDanmakuBindingStore(filePath: bindingFile);
      await reopened.load();
      expect(reopened.length, 1);
    });

    test('drops malformed and expired records instead of failing the load',
        () async {
      final now = DateTime.now();
      await File(bindingFile).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'bindings': <Object?>[
            // Missing episodeId -> rejected.
            <String, Object?>{'mediaCanonicalId': 'frieren', 'episodeKey': 'x'},
            // Expired auto binding (14-day TTL) -> dropped.
            binding(
              episodeKey: 'stale',
              episodeId: 1,
              updatedAt: now.subtract(const Duration(days: 30)),
            ).toJson(),
            // Fresh manual binding (180-day TTL) -> kept.
            binding(
              episodeKey: 'fresh',
              episodeId: 2,
              isManual: true,
              updatedAt: now.subtract(const Duration(days: 30)),
            ).toJson(),
          ],
        }),
      );

      final store = DiskDanmakuBindingStore(filePath: bindingFile);
      await store.load();
      expect(store.length, 1);
      expect(
        store.get(
          const DanmakuBindingKey(
            mediaCanonicalId: 'frieren',
            episodeKey: 'fresh',
          ),
        )?.episodeId,
        2,
      );
    });

    test('enforces the LRU cap on both memory and disk', () async {
      final store = DiskDanmakuBindingStore(
        filePath: bindingFile,
        maxEntries: 3,
      );
      await store.load();
      await store.put(binding(episodeKey: 'a', episodeId: 1));
      await store.put(binding(episodeKey: 'b', episodeId: 2));
      await store.put(binding(episodeKey: 'c', episodeId: 3));
      await store.put(binding(episodeKey: 'd', episodeId: 4));

      expect(store.length, 3);
      expect(
        store.get(
          const DanmakuBindingKey(
            mediaCanonicalId: 'frieren',
            episodeKey: 'a',
          ),
        ),
        isNull,
      );

      final reopened = DiskDanmakuBindingStore(
        filePath: bindingFile,
        maxEntries: 3,
      );
      await reopened.load();
      expect(reopened.length, 3);
    });

    test('remove and clear rewrite the document', () async {
      final store = DiskDanmakuBindingStore(filePath: bindingFile);
      await store.load();
      await store.put(binding(episodeKey: 'a', episodeId: 1));
      await store.put(binding(episodeKey: 'b', episodeId: 2));

      await store.remove(
        const DanmakuBindingKey(
          mediaCanonicalId: 'frieren',
          episodeKey: 'a',
        ),
      );
      final afterRemove = DiskDanmakuBindingStore(filePath: bindingFile);
      await afterRemove.load();
      expect(afterRemove.length, 1);

      await store.clear();
      final afterClear = DiskDanmakuBindingStore(filePath: bindingFile);
      await afterClear.load();
      expect(afterClear.length, 0);
    });

    test('persistToDisk:false never touches the filesystem', () async {
      final store = DiskDanmakuBindingStore(
        filePath: bindingFile,
        persistToDisk: false,
      );
      await store.load();
      await store.put(binding());
      expect(store.length, 1);
      expect(File(bindingFile).existsSync(), isFalse);
    });

    test('persists series bindings roundtrip and stays backward compatible with v1 JSON',
        () async {
      final now = DateTime.now();
      // 1. Existing v1 document without `seriesBindings` must load cleanly.
      await File(bindingFile).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'bindings': <Object?>[
            binding(episodeKey: 'ep-v1', episodeId: 9001, updatedAt: now)
                .toJson(),
          ],
        }),
      );
      final store = DiskDanmakuBindingStore(
        filePath: bindingFile,
        maxSeriesEntries: 2,
      );
      await store.load();
      expect(store.length, 1);
      expect(store.seriesLength, 0);
      expect(store.getSeries('frieren'), isNull);

      // 2. Write series bindings and verify roundtrip + LRU cap.
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'frieren',
          bangumiId: 400602,
          bangumiTitle: '葬送的芙莉莲',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'danmu_api',
          updatedAt: now,
          isManual: true,
        ),
      );
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'bocchi',
          seasonNumber: 2,
          partNumber: 1,
          numberingMode: 'absolute',
          episodeOffset: -25,
          mappingEvidence: 'manual',
          bangumiId: 328609,
          bangumiTitle: '孤独摇滚！',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'danmu_api',
          updatedAt: now,
        ),
      );
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'ave-mujica',
          bangumiId: 454684,
          bangumiTitle: 'Ave Mujica',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'danmu_api',
          updatedAt: now,
        ),
      );
      expect(store.seriesLength, 2);
      expect(store.getSeries('frieren'), isNull);

      final reopened = DiskDanmakuBindingStore(
        filePath: bindingFile,
        maxSeriesEntries: 2,
      );
      await reopened.load();
      expect(reopened.length, 1);
      expect(reopened.seriesLength, 2);
      final mapped = reopened.getSeries('bocchi')!;
      expect(mapped.bangumiId, 328609);
      expect(mapped.mappingEvidence, 'manual');
      expect(mapped.mapEpisode(27, season: 2, part: 1), 2);
      expect(mapped.mapEpisode(27, season: 2, part: 1, nonMain: true), isNull);
      expect(mapped.mapEpisode(27, season: 3, part: 1), isNull);
      expect(reopened.getSeries('ave-mujica')?.bangumiTitle, 'Ave Mujica');

      await reopened.removeSeries('bocchi');
      final afterRemove = DiskDanmakuBindingStore(filePath: bindingFile);
      await afterRemove.load();
      expect(afterRemove.seriesLength, 1);
      expect(afterRemove.getSeries('bocchi'), isNull);
      expect(afterRemove.getSeries('ave-mujica')?.bangumiId, 454684);
    });
  });

  group('VelaDanmakuPipeline progressive phases', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_pipeline_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<void> writeUserDanmaku(
      String episodeKey,
      List<Map<String, Object?>> entries,
    ) async {
      final dir = p.join(tempDir.path, 'user-danmaku');
      await Directory(dir).create(recursive: true);
      final safe = episodeKey.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      await File(p.join(dir, '$safe.json')).writeAsString(
        jsonEncode([
          for (final row in entries)
            {...row, 'mediaCanonicalId': episodeKey, 'episodeKey': episodeKey},
        ]),
      );
    }

    Future<String> writeLocalSidecar(List<List<String>> pItems) async {
      final file = File(p.join(tempDir.path, 'sibling.danmaku.json'));
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'comments': <Object?>[
            for (final item in pItems)
              <String, Object?>{'p': item[0], 'm': item[1]},
          ],
        }),
      );
      return file.path;
    }

    test('loadLocalOnly restores user + file sidecar without any network',
        () async {
      await writeUserDanmaku('ep-1', <Map<String, Object?>>[
        <String, Object?>{
          'id': 'self-1',
          'timestampMs': 5000,
          'text': '我的弹幕',
          'isSelf': true,
        },
      ]);
      final sidecarPath = await writeLocalSidecar(<List<String>>[
        <String>['10.0,1,16777215', '文件弹幕一'],
        <String>['11.0,1,16777215', '文件弹幕二'],
      ]);

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);

      final result = await pipeline.loadLocalOnly(
        episodeKey: 'ep-1',
        localSidecarPath: sidecarPath,
      );

      expect(result.totalMergedCount, 3);
      expect(pipeline.hasLocalFileSidecar, isTrue);
      expect(
        result.sources.map((s) => s.sourceId).toSet(),
        <String>{'user_local', 'local_sidecar'},
      );
      // Local phase must never claim a remote match.
      expect(pipeline.lastMatchedEpisodeId, isNull);
      expect(pipeline.canQuerySidecar, isFalse);
    });

    test('loadLocalOnly reports no file sidecar when only user danmaku exists',
        () async {
      await writeUserDanmaku('ep-2', <Map<String, Object?>>[
        <String, Object?>{
          'id': 'self-1',
          'timestampMs': 1000,
          'text': '只有我的',
          'isSelf': true,
        },
      ]);
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);

      final result = await pipeline.loadLocalOnly(episodeKey: 'ep-2');
      expect(result.totalMergedCount, 1);
      expect(pipeline.hasLocalFileSidecar, isFalse);
    });

    test('applyRemoteComments merges on top of local and bumps revision once',
        () async {
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);

      await pipeline.loadLocalOnly(episodeKey: 'ep-3');
      final revisionAfterLocal = pipeline.timelineRevision;

      final remote = <DanmakuComment>[
        const DanmakuComment(
          id: 'r-1',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 5),
          text: '远端弹幕',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
        const DanmakuComment(
          id: 'r-2',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 9),
          text: '远端弹幕二',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
      ];

      final merged = await pipeline.applyRemoteComments(
        episodeKey: 'ep-3',
        comments: remote,
        label: '测试番剧 · 第3话',
        serverUrl: 'http://127.0.0.1:9321/87654321',
        serverLabel: 'danmu_api',
        episodeId: 3003,
      );

      expect(merged.totalMergedCount, 2);
      expect(
        pipeline.timelineRevision,
        revisionAfterLocal + 1,
        reason: 'DanmakuCanvasOverlay syncs on an exact +1 revision delta',
      );
      expect(pipeline.lastMatchedEpisodeId, 3003);
      expect(pipeline.lastMatchedLabel, '测试番剧 · 第3话');
      expect(pipeline.mergedComments.map((c) => c.id), <String>['r-1', 'r-2']);
      // Local-only sources must be preserved, not replaced.
      expect(
        merged.sources.map((s) => s.sourceId),
        contains('danmu_api'),
      );
    });

    test('applyRemoteComments with an empty pool is a no-op', () async {
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      await pipeline.loadLocalOnly(episodeKey: 'ep-4');
      final revision = pipeline.timelineRevision;

      final result = await pipeline.applyRemoteComments(
        episodeKey: 'ep-4',
        comments: const <DanmakuComment>[],
        label: '空',
        serverUrl: 'http://127.0.0.1:9321',
        serverLabel: 'danmu_api',
      );
      expect(result.totalMergedCount, 0);
      expect(pipeline.timelineRevision, revision);
      expect(pipeline.lastMatchedEpisodeId, isNull);
    });

    test('dedup strength is honoured end to end and keeps self comments',
        () async {
      final sidecarPath = await writeLocalSidecar(<List<String>>[
        <String>['10.0,1,16777215', '前方高能'],
        <String>['10.4,1,16777215', '前方高能'],
        <String>['10.7,1,16777215', '前方高能！！！'],
        <String>['21.0,1,16777215', '2333'],
        <String>['22.5,1,16777215', '２３３３３３'],
      ]);
      await writeUserDanmaku('ep-5', <Map<String, Object?>>[
        <String, Object?>{
          'id': 'self-1',
          'timestampMs': 10000,
          'text': '前方高能',
          'isSelf': true,
        },
      ]);

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);

      await pipeline.loadLocalOnly(
        episodeKey: 'ep-5',
        localSidecarPath: sidecarPath,
      );
      await pipeline.updateFilter(
        pipeline.filterConfig.copyWith(
          dedupStrength: DanmakuDedupStrength.off,
          burstClusterEnabled: false,
        ),
      );
      expect(pipeline.totalMergedCount, 6, reason: 'off keeps everything');

      await pipeline.updateFilter(
        pipeline.filterConfig.copyWith(
          dedupStrength: DanmakuDedupStrength.standard,
        ),
      );
      expect(pipeline.totalMergedCount, lessThan(6));
      // The user's own comment is 100% exempt from dedup.
      expect(
        pipeline.mergedComments.where((c) => c.id == 'self-1'),
        hasLength(1),
      );
      // Legacy boolean still forces everything off.
      await pipeline.updateFilter(
        pipeline.filterConfig.copyWith(deduplicate: false),
      );
      expect(pipeline.totalMergedCount, 6);
    });

    test('searchSidecarAnime forwards per-endpoint batches to onPartialResults',
        () async {
      final hang = Completer<http.StreamedResponse>();
      final stub = _RoutingClient(
        (request) {
          if (request.url.host == 'fast.invalid') {
            final bytes = utf8.encode(
              jsonEncode(<String, Object?>{
                'animes': <Object?>[
                  <String, Object?>{
                    'bangumiId': 'fast-1',
                    'animeTitle': 'Koori',
                    'episodeCount': 12,
                  },
                ],
              }),
            );
            return Future<http.StreamedResponse>.value(
              http.StreamedResponse(
                Stream<List<int>>.value(bytes),
                200,
                contentLength: bytes.length,
                request: request,
              ),
            );
          }
          return hang.future;
        },
      );
      addTearDown(stub.close);

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        sidecarClient: DanmuApiSidecarClient(
          baseEndpoint: 'http://hang.invalid:9321',
          serverEndpoints: <DanmuServer>[
            (url: 'http://fast.invalid:9321', label: 'fast'),
          ],
          httpClient: stub,
          searchDeadline: const Duration(milliseconds: 300),
          searchRequestTimeout: const Duration(milliseconds: 300),
        ),
      );
      addTearDown(pipeline.dispose);

      final batches = <List<DanmuAnimeSearchResult>>[];
      final results = await pipeline.searchSidecarAnime(
        'Koori',
        onPartialResults: batches.add,
      );

      expect(batches, hasLength(1));
      expect(batches.single.single.bangumiId, 'fast-1');
      expect(results.single.bangumiId, 'fast-1');
    });
  });

  group('M3 W3A store wiring (preferences, source states, direct targets, rule IDs)', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_w3a_wiring_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('DiskDanmakuBindingStore persists M3 prefs, source states, and safe direct targets while stripping secrets', () async {
      final filePath = p.join(tempDir.path, 'vela_danmaku_bindings.json');
      final store = DiskDanmakuBindingStore(filePath: filePath);
      await store.load();
      await store.saveDanmakuPreferences(<String, Object?>{
        'opacity': 0.85,
        'inlineInteractionEnabled': true,
        'hdrAdaptiveEnabled': true,
        'hdrAdaptiveStrength': 0.65,
        'offlineArchiveMaxBytes': 64 * 1024 * 1024,
        // Disallowed secret / proxy / URL keys must be stripped:
        'proxyUrl': 'http://127.0.0.1:7890',
        'apiToken': 'secret-token',
        'directUrl': 'https://www.bilibili.com/video/BV1xx411c7mD?p=1',
      });
      await store.setDanmakuSourceEnabled('danmu_api', false);
      await store.setDanmakuSourceEnabled('bilibili_direct', true);
      await store.putDirectTarget(
        DanmakuDirectTargetBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-1',
          platformId: 'bilibili',
          canonicalTargetKey: 'bilibili:video:BV1xx411c7mD:p2',
          updatedAt: DateTime.utc(2026, 6, 1),
        ),
      );
      // Unsafe raw URL target must be rejected cleanly.
      await store.putDirectTarget(
        DanmakuDirectTargetBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-2',
          platformId: 'bilibili',
          canonicalTargetKey: 'https://www.bilibili.com/video/BV1xx411c7mD?p=2',
          updatedAt: DateTime.utc(2026, 6, 1),
        ),
      );

      final rawDisk = await File(filePath).readAsString();
      expect(rawDisk, isNot(contains('proxyUrl')));
      expect(rawDisk, isNot(contains('secret-token')));
      expect(rawDisk, isNot(contains('https://')));

      final reloaded = DiskDanmakuBindingStore(filePath: filePath);
      await reloaded.load();
      expect(reloaded.danmakuPreferences?['inlineInteractionEnabled'], isTrue);
      expect(reloaded.danmakuPreferences?['hdrAdaptiveEnabled'], isTrue);
      expect(reloaded.danmakuPreferences?['hdrAdaptiveStrength'], 0.65);
      expect(reloaded.danmakuPreferences?['offlineArchiveMaxBytes'], 64 * 1024 * 1024);
      expect(reloaded.danmakuSourceStates, hasLength(2));
      expect(
        reloaded.danmakuSourceStates
            .where((e) => e.sourceKey == 'danmu_api')
            .single
            .enabled,
        isFalse,
      );
      final target = reloaded.getDirectTarget(
        const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'ep-1'),
      );
      expect(target?.platformId, 'bilibili');
      expect(target?.canonicalTargetKey, 'bilibili:video:BV1xx411c7mD:p2');
      expect(
        reloaded.getDirectTarget(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'ep-2'),
        ),
        isNull,
      );
    });

    test('DanmakuBlockRuleStore addRuleWithId supports similar rules and targeted undo', () async {
      final store = DanmakuBlockRuleStore(
        file: File(p.join(tempDir.path, 'block_rules.json')),
      );
      await store.load();

      final first = await store.addRuleWithId(
        pattern: '前方高能 ×5',
        kind: DanmakuBlockRuleKind.similar,
        note: 'inline',
      );
      final second = await store.addRuleWithId(
        pattern: '剧透警告',
        kind: DanmakuBlockRuleKind.keyword,
      );
      expect(first.result.isValid, isTrue);
      expect(first.ruleId, isNotNull);
      expect(second.result.isValid, isTrue);
      expect(second.ruleId, isNotNull);
      expect(store.current.rules, hasLength(2));
      expect(store.current.rules.first.kind, DanmakuBlockRuleKind.similar);
      expect(store.current.rules.first.pattern, '前方高能');

      // Undo first rule ONLY; second rule remains intact.
      await store.removeRule(first.ruleId!);
      expect(store.current.rules, hasLength(1));
      expect(store.current.rules.single.id, second.ruleId);
      expect(store.current.rules.single.pattern, '剧透警告');
    });
  });
}

class _RoutingClient extends http.BaseClient {
  _RoutingClient(this._route);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _route;
  final List<http.BaseRequest> seen = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    seen.add(request);
    return _route(request);
  }
}
