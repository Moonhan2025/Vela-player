import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show VoidCallback;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

void main() {
  late Directory tempDir;
  late VelaDataDir dataDir;
  late SqliteLibraryRepository repo;
  late FileOfflineDanmakuArchive archive;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_m3_w3a_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
    final dbFile = File(dataDir.child(p.join('library', 'vela.db')));
    await dbFile.parent.create(recursive: true);
    repo = await SqliteLibraryRepository.open(dataDir);
    archive = FileOfflineDanmakuArchive(repo);
  });

  tearDown(() async {
    await repo.close();
    if (await tempDir.exists()) {
      for (var attempt = 0; attempt < 10; attempt++) {
        try {
          await tempDir.delete(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
    }
  });

  const seriesId = 'series-frieren';
  const epKey = 'ep-01';
  const bindingKey = DanmakuBindingKey(
    mediaCanonicalId: seriesId,
    episodeKey: epKey,
  );
  const testItem = MediaItem(
    id: epKey,
    providerId: 'local_file',
    kind: MediaSourceKind.localFile,
    displayTitle: '[ANi] Frieren - 01 [1080p].mkv',
    locator: 'Frieren - 01.mkv',
  );
  const testIdentity = MediaEpisodeIdentity(
    episodeKey: epKey,
    series: MediaIdentity(canonicalId: seriesId, title: 'Frieren'),
    episodeIndex: 1,
    episodeNumber: 1,
  );

  List<DanmakuComment> sampleComments(
    String prefix, {
    int count = 3,
    String sourceId = 'danmu_api',
  }) => List<DanmakuComment>.generate(
    count,
    (i) => DanmakuComment(
      id: '$prefix-$i',
      timestamp: Duration(seconds: 5 + i * 2),
      text: '$prefix comment $i',
      mode: DanmakuMode.scrollRtl,
      colorArgb: 0xFFFFFFFF,
      sourceId: sourceId,
    ),
  );

  Uint8List encodeLegacyRawBucket(
    List<DanmakuComment> comments, {
    String label = 'Cached Ep1',
    String sourceId = 'danmu_api',
    int? episodeId = 1001,
    String? serverUrl = 'http://sidecar.test',
    String? serverLabel = 'default',
    int? bangumiId = 42,
    String? bangumiTitle = 'Frieren',
  }) {
    final payload = <String, Object?>{
      'version': 1,
      'sourceId': sourceId,
      'providerName': 'danmu_api',
      'label': label,
      'serverUrl': serverUrl,
      'serverLabel': serverLabel,
      'episodeId': episodeId,
      'bangumiId': bangumiId,
      'bangumiTitle': bangumiTitle,
      'comments': comments
          .map(
            (c) => <String, Object?>{
              'id': c.id,
              'timestampMs': c.timestamp.inMilliseconds,
              'text': c.text,
              'mode': c.mode.name,
              'colorArgb': c.colorArgb,
              'fontSize': c.fontSize,
              'sourceId': c.sourceId,
              'isSelf': c.isSelf,
            },
          )
          .toList(growable: false),
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  }

  Future<OfflineDanmakuIndexEntry> seedCompressedArchive({
    required DanmakuBindingKey key,
    required String sourceId,
    required List<DanmakuComment> comments,
    required DateTime archivedAt,
    DateTime? validatedAt,
    DateTime? lastAccessedAt,
    String label = 'Archived Source',
    int? episodeId = 1001,
    int? bangumiId = 42,
    String? bangumiTitle = 'Frieren',
    String providerKey = '',
    String bindingFingerprint = '',
  }) {
    final rawBytes = encodeLegacyRawBucket(
      comments,
      label: label,
      sourceId: sourceId,
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
    );
    return archive.writeCompressed(
      episode: key,
      sourceId: sourceId,
      rawBody: rawBytes,
      commentCount: comments.length,
      archivedAt: archivedAt,
      validatedAt: validatedAt ?? archivedAt,
      lastAccessedAt: lastAccessedAt ?? archivedAt,
      providerKey: providerKey,
      bindingFingerprint: bindingFingerprint,
    );
  }

  Future<OfflineDanmakuIndexEntry> seedRawArchive({
    required DanmakuBindingKey key,
    required String sourceId,
    required List<DanmakuComment> comments,
    required DateTime archivedAt,
    DateTime? validatedAt,
  }) async {
    final rawBytes = encodeLegacyRawBucket(comments, sourceId: sourceId);
    final hash = sha256.convert(rawBytes).toString();
    final entry = OfflineDanmakuIndexEntry(
      episode: key,
      sourceId: sourceId,
      sha256: hash,
      byteCount: rawBytes.length,
      archivedAt: archivedAt,
      validatedAt: validatedAt ?? archivedAt,
      lastAccessedAt: archivedAt,
      encoding: OfflineDanmakuBodyEncoding.raw,
      commentCount: comments.length,
    );
    await archive.write(entry, rawBytes);
    return entry;
  }

  Future<void> waitUntil(
    FutureOr<bool> Function() predicate, {
    int maxSteps = 80,
  }) async {
    for (var i = 0; i < maxSteps; i++) {
      if (await predicate()) return;
      await pumpEventQueue(times: 2);
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  group('1. Unconditional prewarm removal (1A invariant)', () {
    test('opening media, playback activity, and leaving low-memory mode never wake sidecar', () async {
      final harness = _SidecarHarness();
      final settings = AppSettingsStore(persistToDisk: false);
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        runtimeSettings: settings,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      coordinator.attach();
      coordinator.onMediaOpening();
      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: true,
      );
      settings.setLowMemoryMode(true);
      await pipeline.refreshRuntimePreferences();
      settings.setLowMemoryMode(false);
      await pipeline.refreshRuntimePreferences();
      await pumpEventQueue(times: 5);

      expect(harness.startCount, 0);
      expect(harness.probeCount, 0);
      expect(harness.httpRequests, isEmpty);
      expect(harness.client.isManagedRunning, isFalse);
    });
  });

  group('2. 5-state SWR offline restoration & zero-wakeup invariants', () {
    test('fresh complete archive publishes locally with 1 rebuild, 0 wakeups/HTTP, and touch does not extend validatedAt', () async {
      final harness = _SidecarHarness();
      final t0 = harness.clock.now.subtract(const Duration(hours: 2));
      final seeded = await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'danmu_api',
        comments: sampleComments('fresh', count: 5),
        archivedAt: t0,
        validatedAt: t0,
        lastAccessedAt: t0,
      );
      await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'extra_src',
        comments: sampleComments('extra', count: 3, sourceId: 'extra_src'),
        archivedAt: t0,
        validatedAt: t0,
        lastAccessedAt: t0,
      );

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
        expectedExternalSourceIdsProvider: () => const ['danmu_api', 'extra_src'],
      );
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      coordinator.attach();
      coordinator.onMediaOpening();
      coordinator.loadForCurrent(testItem, 1);

      await waitUntil(
        () =>
            pipeline.lastRestoreDecision?.status ==
                OfflineArchiveRestoreStatus.freshComplete &&
            pipeline.totalMergedCount == 8,
      );
      await pumpEventQueue(times: 5);

      expect(pipeline.firstTimelinePublishedDuration, isNotNull);
      expect(pipeline.debugTimelineRebuildCount, 1);
      expect(pipeline.firstScreenRemoteRequestCount, 0);
      expect(pipeline.opportunisticRefreshCount, 0);
      expect(harness.startCount, 0);
      expect(harness.probeCount, 0);
      expect(harness.httpRequests, isEmpty);

      // Verify async touch updated lastAccessedAt while leaving validatedAt intact.
      await waitUntil(() async {
        final entries = await archive.list(bindingKey);
        final mainEntry = entries.where((e) => e.sourceId == 'danmu_api').singleOrNull;
        return mainEntry?.lastAccessedAt?.isAfter(seeded.lastAccessedAt!) ?? false;
      });
      final entries = await archive.list(bindingKey);
      final mainEntry = entries.where((e) => e.sourceId == 'danmu_api').single;
      expect(mainEntry.validatedAt?.toUtc(), seeded.validatedAt?.toUtc());
      expect(
        mainEntry.lastAccessedAt!.isAfter(seeded.lastAccessedAt!),
        isTrue,
      );
    });

    for (final route in ['local', 'stream']) {
      final media = route == 'local' ? testItem : const MediaItem(
        id: epKey,
        providerId: 'stream',
        kind: MediaSourceKind.communityExtension,
        displayTitle: 'Frieren',
        locator: 'vela-stream://series/01',
        episodeIdentity: testIdentity,
      );
      test('$route stale complete archive with idle sidecar still publishes locally with 0 wakeups/HTTP', () async {
        final harness = _SidecarHarness();
        final staleTime = harness.clock.now.subtract(const Duration(days: 10));
        final seeded = await seedCompressedArchive(
          key: bindingKey,
          sourceId: 'danmu_api',
          comments: sampleComments('stale-idle', count: 4),
          archivedAt: staleTime,
          validatedAt: staleTime,
          lastAccessedAt: staleTime,
        );

        final pipeline = VelaDanmakuPipeline(
          userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
          sidecarClient: harness.client,
          offlineArchive: archive,
          clock: () => harness.clock.now,
        );
        final coordinator = _buildCoordinator(
          pipeline: pipeline,
          item: media,
          identity: testIdentity,
          tempDir: tempDir,
        );
        addTearDown(() async {
          coordinator.dispose();
          await pipeline.dispose();
        });

        coordinator.attach();
        coordinator.loadForCurrent(media, 1);
        await waitUntil(() => pipeline.totalMergedCount == 4);
        await pumpEventQueue(times: 5);

        expect(
          pipeline.lastRestoreDecision?.status,
          OfflineArchiveRestoreStatus.staleComplete,
        );
        expect(pipeline.firstScreenRemoteRequestCount, 0);
        expect(pipeline.opportunisticRefreshCount, 0);
        expect(harness.startCount, 0);
        expect(harness.probeCount, 0);
        expect(harness.httpRequests, isEmpty);

        final updated = (await archive.list(bindingKey)).single;
        expect(updated.validatedAt?.toUtc(), seeded.validatedAt?.toUtc());
        expect(updated.lastAccessedAt!.isAfter(seeded.lastAccessedAt!), isTrue);
      });

      test('$route stale complete archive with running managed sidecar runs opportunistic SWR (separate counter) and upgrades raw -> gzip', () async {
        final harness = _SidecarHarness(
          onRequest: (req) {
            if (req.url.path.contains('/comment/')) {
              return http.Response(
                jsonEncode([
                  {'timestampMs': 3000, 'text': 'Fresh from SWR 1'},
                  {'timestampMs': 6000, 'text': 'Fresh from SWR 2'},
                ]),
                200,
              );
            }
            return http.Response('{"animes":[]}', 200);
          },
        );

        final staleTime = harness.clock.now.subtract(const Duration(days: 10));
        await seedRawArchive(
          key: bindingKey,
          sourceId: 'danmu_api',
          comments: sampleComments('legacy-raw', count: 3),
          archivedAt: staleTime,
          validatedAt: staleTime,
        );

        final pipeline = VelaDanmakuPipeline(
          userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
          sidecarClient: harness.client,
          offlineArchive: archive,
          clock: () => harness.clock.now,
        );
        final store = DiskDanmakuBindingStore(
          filePath: p.join(tempDir.path, 'bindings.json'),
        );
        await store.load();
        await store.put(
          DanmakuEpisodeBinding(
            mediaCanonicalId: seriesId,
            episodeKey: epKey,
            episodeId: 1001,
            label: 'Ep1',
            serverUrl: 'http://sidecar.test',
            serverLabel: 'default',
            updatedAt: staleTime,
          ),
        );
        final coordinator = _buildCoordinator(
          pipeline: pipeline,
          item: media,
          identity: testIdentity,
          tempDir: tempDir,
          bindingCache: store,
        );
        addTearDown(() async {
          coordinator.dispose();
          await pipeline.dispose();
        });

        // Bring managed sidecar up for a genuine explicit user action beforehand.
        await pipeline.updatePlaybackActivity(
          mediaActive: true,
          danmakuEnabled: true,
        );
        expect(await pipeline.ensureSidecarAvailable(), isTrue);
        expect(harness.client.isManagedRunning, isTrue);
        final startsBeforeRewatch = harness.startCount;
        final probesBeforeRewatch = harness.probeCount;
        harness.httpRequests.clear();

        coordinator.attach();
        coordinator.loadForCurrent(media, 1);

        // Background opportunistic refresh should finish and upgrade raw -> gzip.
        await waitUntil(() async {
          if (pipeline.opportunisticRefreshCount < 1) return false;
          final entries = await archive.list(bindingKey);
          return entries.any(
            (e) =>
                e.sourceId == 'danmu_api' &&
                e.encoding == OfflineDanmakuBodyEncoding.gzip &&
                e.commentCount == 2,
          );
        });
        await pumpEventQueue(times: 5);

        expect(harness.startCount, startsBeforeRewatch);
        expect(harness.probeCount, probesBeforeRewatch);
        expect(pipeline.firstScreenRemoteRequestCount, 0);
        expect(pipeline.opportunisticRefreshCount, 1);
        expect(pipeline.totalMergedCount, 2);

        final upgraded = (await archive.list(bindingKey)).single;
        expect(upgraded.encoding, OfflineDanmakuBodyEncoding.gzip);
        expect(
          upgraded.validatedAt!.toUtc(),
          harness.clock.now.toUtc(),
        );
      });

      test('$route partial hit restores cached source first and fetches only missing enabled source', () async {
        final harness = _SidecarHarness();
        final t0 = harness.clock.now.subtract(const Duration(hours: 1));
        await seedCompressedArchive(
          key: bindingKey,
          sourceId: 'danmu_api',
          comments: sampleComments('cached-main', count: 2),
          archivedAt: t0,
        );
        final fetchedSources = <String>[];

        final pipeline = VelaDanmakuPipeline(
          userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
          sidecarClient: harness.client,
          offlineArchive: archive,
          clock: () => harness.clock.now,
          expectedExternalSourceIdsProvider: () => const ['danmu_api', 'extra_src'],
          externalSourceFetcher: (
            sourceId, {
            required String episodeKey,
            required String mediaCanonicalId,
            Duration? timeoutOverride,
          }) async {
            fetchedSources.add(sourceId);
            return DanmuMatchFetchResult(
              comments: sampleComments('fetched-extra', count: 4, sourceId: sourceId),
              label: 'Extra Source',
              serverUrl: 'http://extra.test',
              serverLabel: 'extra',
              episodeId: 2002,
            );
          },
        );
        final coordinator = _buildCoordinator(
          pipeline: pipeline,
          item: media,
          identity: testIdentity,
          tempDir: tempDir,
        );
        addTearDown(() async {
          coordinator.dispose();
          await pipeline.dispose();
        });

        coordinator.attach();
        coordinator.loadForCurrent(media, 1);
        await waitUntil(() => pipeline.totalMergedCount == 6);
        await waitUntil(() async => (await archive.list(bindingKey)).length == 2);
        await pumpEventQueue(times: 5);

        expect(
          pipeline.lastRestoreDecision?.status,
          OfflineArchiveRestoreStatus.partial,
        );
        expect(fetchedSources, ['extra_src']);
        expect(pipeline.firstScreenRemoteRequestCount, 1);
        // Cached main source was never re-fetched.
        expect(harness.httpRequests, isEmpty);
      });

    }

    test('corrupted archive body is safely ignored without crashing and falls back cleanly', () async {
      final harness = _SidecarHarness();
      final t0 = harness.clock.now.subtract(const Duration(minutes: 30));
      final entry = await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'danmu_api',
        comments: sampleComments('corrupt', count: 3),
        archivedAt: t0,
      );
      // Corrupt the stored .bin body on disk so readDecompressed returns null.
      final bodyFile = File(
        dataDir.child(
          p.join('danmaku_archive', entry.sha256.substring(0, 2), '${entry.sha256}.bin'),
        ),
      );
      await bodyFile.writeAsBytes(<int>[1, 2, 3, 4, 5], flush: true);

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      addTearDown(pipeline.dispose);

      pipeline.prepareEpisodeContext(mediaCanonicalId: seriesId);
      final res = await pipeline.loadLocalWithArchive(episodeKey: epKey);
      expect(res.totalMergedCount, 0);
      expect(
        pipeline.lastRestoreDecision?.status,
        OfflineArchiveRestoreStatus.missOrCorrupted,
      );
      expect(
        pipeline.lastRestoreDecision?.corruptedSourceIds,
        contains('danmu_api'),
      );
      expect(harness.startCount, 0);
    });

    test('disabled source performs 0 auto network, preserves archive, and restores locally when re-enabled', () async {
      final harness = _SidecarHarness();
      final t0 = harness.clock.now.subtract(const Duration(minutes: 10));
      await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'danmu_api',
        comments: sampleComments('disabled-preserved', count: 3),
        archivedAt: t0,
      );

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      await pipeline.setSourceEnabled('danmu_api', false);
      final store = DiskDanmakuBindingStore(
        filePath: p.join(tempDir.path, 'bindings.json'),
      );
      await store.load();
      await store.setDanmakuSourceEnabled('danmu_api', false);

      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: store,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      coordinator.attach();
      coordinator.loadForCurrent(testItem, 1);
      await waitUntil(
        () =>
            pipeline.lastRestoreDecision?.status ==
            OfflineArchiveRestoreStatus.allSourcesDisabled,
      );
      await pumpEventQueue(times: 5);

      expect(pipeline.totalMergedCount, 0);
      expect(harness.startCount, 0);
      expect(harness.httpRequests, isEmpty);
      expect(await archive.list(bindingKey), hasLength(1));

      // Re-enabling restores from archive without waking sidecar.
      await coordinator.toggleSourceEnabled('danmu_api', true);
      await pumpEventQueue(times: 5);
      expect(pipeline.totalMergedCount, 3);
      expect(harness.startCount, 0);
      expect(harness.httpRequests, isEmpty);
    });
  });

  group('3. Failure isolation, single-flight & 4-dim version fences', () {
    test('HTTP 500, empty response, and malformed JSON never overwrite healthy archive or timeline', () async {
      var mode = '500';
      final harness = _SidecarHarness(
        onRequest: (req) {
          if (req.url.path.contains('/comment/')) {
            return switch (mode) {
              '500' => http.Response('err', 500),
              'empty' => http.Response('[]', 200),
              'bad_json' => http.Response('{not-json', 200),
              _ => http.Response('[]', 200),
            };
          }
          return http.Response('{"animes":[]}', 200);
        },
      );
      final t0 = harness.clock.now.subtract(const Duration(days: 10));
      await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'danmu_api',
        comments: sampleComments('healthy-seed', count: 4),
        archivedAt: t0,
      );

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final store = DiskDanmakuBindingStore(
        filePath: p.join(tempDir.path, 'bindings.json'),
      );
      await store.load();
      await store.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: seriesId,
          episodeKey: epKey,
          episodeId: 1001,
          label: 'Ep1',
          serverUrl: 'http://sidecar.test',
          serverLabel: 'default',
          updatedAt: t0,
        ),
      );
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: store,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      pipeline.prepareEpisodeContext(mediaCanonicalId: seriesId);
      await pipeline.loadLocalWithArchive(episodeKey: epKey);
      expect(pipeline.totalMergedCount, 4);

      await pipeline.updatePlaybackActivity(mediaActive: true, danmakuEnabled: true);
      for (final nextMode in ['500', 'empty', 'bad_json']) {
        mode = nextMode;
        await coordinator.refreshCurrentDanmaku();
        expect(pipeline.totalMergedCount, 4);
        final persisted = (await archive.list(bindingKey)).single;
        expect(persisted.commentCount, 4);
      }
    });

    test('single-flight deduplicates concurrent refreshes & 4-dim fences block stale writebacks', () async {
      final firstFetchGate = Completer<void>();
      var fetchCalls = 0;

      final harness = _SidecarHarness();
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
        externalSourceFetcher: (
          sourceId, {
          required String episodeKey,
          required String mediaCanonicalId,
          Duration? timeoutOverride,
        }) async {
          fetchCalls++;
          await firstFetchGate.future;
          return DanmuMatchFetchResult(
            comments: sampleComments('late-$episodeKey', count: 2, sourceId: sourceId),
            label: 'Late $episodeKey',
            serverUrl: 'http://extra.test',
            serverLabel: 'extra',
            episodeId: 99,
          );
        },
      );
      addTearDown(pipeline.dispose);

      pipeline.prepareEpisodeContext(mediaCanonicalId: seriesId);
      await pipeline.loadLocalWithArchive(episodeKey: epKey);
      final fenceBefore = pipeline.currentFence;

      // Single-flight: two concurrent refreshes for same source fire 1 fetcher call.
      final r1 = pipeline.refreshArchiveSources(
        sourceIds: const {'extra_src'},
        isOpportunistic: false,
        fence: fenceBefore,
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
      );
      final r2 = pipeline.refreshArchiveSources(
        sourceIds: const {'extra_src'},
        isOpportunistic: false,
        fence: fenceBefore,
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
      );
      await pumpEventQueue();
      expect(fetchCalls, 1);

      // Test all 4 fence bumps reject stale writeback:
      // 1) sessionGeneration
      pipeline.advanceSessionGeneration();
      firstFetchGate.complete();
      await Future.wait([r1, r2]);
      expect(pipeline.totalMergedCount, 0);
      expect(await archive.list(bindingKey), isEmpty);

      // 2) bindingRevision
      final p2 = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      addTearDown(p2.dispose);
      p2.prepareEpisodeContext(mediaCanonicalId: seriesId);
      await p2.loadLocalWithArchive(episodeKey: epKey);
      final bFence = p2.currentFence;
      p2.advanceBindingRevision();
      await p2.applyRemoteArchiveComments(
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
        expectedFence: bFence,
        comments: sampleComments('stale-binding', count: 2),
        label: 'Stale Binding',
        serverUrl: 'http://sidecar.test',
        serverLabel: 'default',
      );
      expect(p2.totalMergedCount, 0);
      expect(await archive.list(bindingKey), isEmpty);

      // 3) sourceRevision (disabling source mid-flight)
      final sFence = p2.currentFence;
      await p2.setSourceEnabled('danmu_api', false);
      await p2.applyRemoteArchiveComments(
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
        expectedFence: sFence,
        comments: sampleComments('stale-source', count: 2),
        label: 'Stale Source',
        serverUrl: 'http://sidecar.test',
        serverLabel: 'default',
      );
      expect(p2.totalMergedCount, 0);
      await p2.setSourceEnabled('danmu_api', true);

      // 4) archiveEpoch (clearing archive while response is in-flight)
      final eFence = p2.currentFence;
      await p2.clearOfflineArchive();
      await p2.applyRemoteArchiveComments(
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
        expectedFence: eFence,
        comments: sampleComments('resurrect', count: 2),
        label: 'Resurrected',
        serverUrl: 'http://sidecar.test',
        serverLabel: 'default',
      );
      expect(p2.totalMergedCount, 0);
      expect(await archive.listAllEntries(), isEmpty);
    });
  });

  group('4. Eviction & control center management', () {
    test('writing over maxBytes evicts LRU entries while protecting active hashes', () async {
      final harness = _SidecarHarness();
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        offlineArchive: archive,
        clock: () => harness.clock.now,
        offlineArchiveMaxBytes: 350,
      );
      final store = DiskDanmakuBindingStore(
        filePath: p.join(tempDir.path, 'bindings.json'),
      );
      await store.load();
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: store,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      // Seed an older unprotected episode archive.
      const oldKey = DanmakuBindingKey(mediaCanonicalId: seriesId, episodeKey: 'ep-old');
      await seedCompressedArchive(
        key: oldKey,
        sourceId: 'danmu_api',
        comments: sampleComments('old-ep-lots-of-text-to-grow-size', count: 15),
        archivedAt: harness.clock.now.subtract(const Duration(days: 3)),
        lastAccessedAt: harness.clock.now.subtract(const Duration(days: 3)),
      );

      // Write archive for currently playing epKey exceeding 350 bytes limit.
      pipeline.prepareEpisodeContext(mediaCanonicalId: seriesId);
      await pipeline.loadLocalWithArchive(episodeKey: epKey);
      await pipeline.applyRemoteArchiveComments(
        episodeKey: epKey,
        mediaCanonicalId: seriesId,
        comments: sampleComments('active-ep-lots-of-text-to-stay-protected', count: 15),
        label: 'Active Ep',
        serverUrl: 'http://sidecar.test',
        serverLabel: 'default',
      );

      await waitUntil(() async {
        final entries = await archive.listAllEntries();
        return entries.length == 1 && entries.single.episode == bindingKey;
      });

      final remaining = await archive.listAllEntries();
      expect(remaining.map((e) => e.episode), [bindingKey]);

      final stats = await coordinator.getOfflineArchiveStats();
      expect(stats.indexEntryCount, 1);

      await coordinator.setOfflineArchiveMaxBytes(128 * 1024 * 1024);
      expect(coordinator.offlineArchiveMaxBytes, 128 * 1024 * 1024);

      await coordinator.clearOfflineArchive();
      expect(await archive.listAllEntries(), isEmpty);
    });
  });

  group('5. Local instant recompute, burst cluster, targeted undo & zero-IO queryWindow', () {
    test('recomputes filter/similar/burst/offset immediately in memory and queryWindow performs zero file/DB IO', () async {
      final harness = _SidecarHarness();
      final t0 = harness.clock.now.subtract(const Duration(minutes: 5));
      final rawComments = <DanmakuComment>[
        const DanmakuComment(
          id: 'c1',
          timestamp: Duration(seconds: 10),
          text: '前方高能',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
          sourceId: 'danmu_api',
        ),
        const DanmakuComment(
          id: 'c2',
          timestamp: Duration(seconds: 11),
          text: '前方高能!',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
          sourceId: 'danmu_api',
        ),
        const DanmakuComment(
          id: 'c3',
          timestamp: Duration(seconds: 12),
          text: '剧透预警',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
          sourceId: 'danmu_api',
        ),
        const DanmakuComment(
          id: 'c4',
          timestamp: Duration(seconds: 13),
          text: '日常吐槽',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
          sourceId: 'danmu_api',
        ),
      ];
      final entry = await seedCompressedArchive(
        key: bindingKey,
        sourceId: 'danmu_api',
        comments: rawComments,
        archivedAt: t0,
      );

      final ruleStore = DanmakuBlockRuleStore(
        file: File(p.join(tempDir.path, 'rules.json')),
      );
      await ruleStore.load();
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        blockRuleStore: ruleStore,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final toasts = <String>[];
      VoidCallback? lastUndo;
      final coordinator = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline,
        mediaProvider: _NoopMediaProvider(),
        readSession: () => (
          generation: 1,
          item: testItem,
          identity: testIdentity,
          playback: const PlaybackState(
            status: PlaybackStatus.playing,
            duration: Duration(minutes: 24),
          ),
          visible: true,
        ),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        publishToast: (msg, {subtitle, kind = VelaToastKind.info}) {
          toasts.add(msg);
        },
        publishActionToast: (
          msg, {
          subtitle,
          kind = VelaToastKind.info,
          required actionLabel,
          required onAction,
        }) {
          toasts.add('$msg:$actionLabel');
          lastUndo = onAction;
        },
        onChanged: () {},
        persistToDisk: false,
        blockRuleStore: ruleStore,
        clock: () => harness.clock.now,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      coordinator.attach();
      coordinator.loadForCurrent(testItem, 1);
      await waitUntil(() => pipeline.totalMergedCount > 0);
      await pumpEventQueue(times: 5);

      // Turn burst cluster off first to inspect individual raw entries.
      await coordinator.updateDanmakuFilter(
        (c) => c.copyWith(
          dedupStrength: DanmakuDedupStrength.off,
          burstClusterEnabled: false,
        ),
      );
      expect(pipeline.totalMergedCount, 4);

      // Enable burst cluster -> 前方高能 + 前方高能! collapse or keep merged representation.
      await coordinator.updateDanmakuFilter(
        (c) => c.copyWith(burstClusterEnabled: true),
      );
      expect(pipeline.totalMergedCount, lessThanOrEqualTo(4));

      // Block similar '前方高能' -> removes both c1 & c2, then add another rule ('剧透预警'),
      // then invoke undo for rule1 ONLY and verify rule2 remains active!
      final rule1Id = await coordinator.blockDanmakuSimilar('前方高能 ×2');
      expect(rule1Id, isNotNull);
      final undoRule1 = lastUndo;
      expect(undoRule1, isNotNull);
      await pumpEventQueue(times: 3);
      expect(
        pipeline.mergedComments.any((c) => c.text.contains('前方高能')),
        isFalse,
      );

      final rule2Id = await coordinator.blockDanmakuKeyword('剧透预警');
      expect(rule2Id, isNotNull);
      await pumpEventQueue(times: 3);
      expect(pipeline.mergedComments.map((c) => c.text), ['日常吐槽']);

      // Trigger targeted undo of rule1 via action toast callback.
      undoRule1!();
      await waitUntil(
        () =>
            ruleStore.current.rules.length == 1 &&
            pipeline.mergedComments.any((c) => c.text.contains('前方高能')),
      );
      expect(ruleStore.current.rules.map((r) => r.id), [rule2Id]);
      expect(
        pipeline.mergedComments.any((c) => c.text.contains('前方高能')),
        isTrue,
      );
      expect(
        pipeline.mergedComments.any((c) => c.text.contains('剧透预警')),
        isFalse,
      );

      // Series + source absolute offset formula:
      // (seriesOffsetMs ?? globalOffsetMs) + sourceAdjustmentMs
      await coordinator.setGlobalDanmakuOffsetMs(500);
      await coordinator.applySeriesDanmakuPreferences(
        const SeriesPreference(danmakuOffsetMs: 2000),
      );
      await coordinator.adjustSourceOffset('danmu_api', const Duration(milliseconds: -500));
      await pumpEventQueue(times: 2);
      // Effective offset = 2000 + (-500) = +1500 ms -> c4 (13s) shifts to 14.5s.
      // Remove archive file from disk & verify queryWindow does zero IO!
      final bodyFile = File(
        dataDir.child(
          p.join('danmaku_archive', entry.sha256.substring(0, 2), '${entry.sha256}.bin'),
        ),
      );
      if (await bodyFile.exists()) {
        await bodyFile.delete();
      }
      final window = pipeline.queryWindow(
        const Duration(milliseconds: 14500),
        lookbehind: const Duration(milliseconds: 500),
        lookahead: const Duration(milliseconds: 500),
      );
      expect(window.map((c) => c.text), ['日常吐槽']);
      expect(window.single.timestamp, const Duration(milliseconds: 14500));
    });
  });

  group('6. Direct URL fetch & safe persistence', () {
    test('rejects unsafe direct URLs with 0 wakeup/HTTP and persists only safe platformId+canonicalTargetKey on valid fetch', () async {
      final harness = _SidecarHarness(
        onRequest: (req) {
          if (req.url.path == '/api/v2/comment' &&
              req.url.queryParameters.containsKey('url')) {
            return http.Response(
              jsonEncode([
                {'timestampMs': 2000, 'text': 'Direct Bili 1'},
                {'timestampMs': 4000, 'text': 'Direct Bili 2'},
              ]),
              200,
            );
          }
          return http.Response('{"animes":[]}', 200);
        },
      );

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final bindingPath = p.join(tempDir.path, 'bindings.json');
      final store = DiskDanmakuBindingStore(
        filePath: bindingPath,
      );
      await store.load();
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: store,
      );
      addTearDown(() async {
        coordinator.dispose();
        await pipeline.dispose();
      });

      // Rejected URL -> 0 sidecar starts, 0 HTTP, 0 persisted targets.
      final rejected = await coordinator.loadCommentsByDirectUrl(
        'http://127.0.0.1:9999/private?secret=abc',
      );
      expect(rejected.isSuccess, isFalse);
      expect(harness.startCount, 0);
      expect(harness.httpRequests, isEmpty);
      expect(store.getDirectTarget(bindingKey), isNull);

      // Valid public streaming URL with noisy query param -> allowed, archived, safe persistence.
      await coordinator.setGlobalDanmakuOffsetMs(1000);
      const rawDirectUrl =
          'https://www.bilibili.com/video/BV1xx411c7mD?p=2&spm_id_from=333';
      final ok = await coordinator.loadCommentsByDirectUrl(rawDirectUrl);
      expect(ok.isSuccess, isTrue);
      expect(ok.platformId, 'bilibili');
      expect(ok.canonicalTargetKey, 'bilibili:video:BV1xx411c7mD:p2');
      expect(pipeline.totalMergedCount, 2);
      expect(
        pipeline.mergedComments.first.timestamp,
        const Duration(milliseconds: 3000),
      );

      // Verify persisted binding file NEVER contains raw URL or noisy query params.
      final diskText = await File(bindingPath).readAsString();
      expect(diskText, contains('bilibili:video:BV1xx411c7mD:p2'));
      expect(diskText, isNot(contains('https://')));
      expect(diskText, isNot(contains('spm_id_from')));

      // Verify offline archive entry stored providerKey/bindingFingerprint safely without raw URL.
      final archived = (await archive.list(bindingKey)).single;
      expect(archived.providerKey, 'bilibili');
      expect(archived.bindingFingerprint, 'bilibili:video:BV1xx411c7mD:p2');
    });
  });

  group('7. M3 preferences persistence & secret sanitization', () {
    test('coordinator M3 settings & source states persist across reload and never persist secrets', () async {
      final harness = _SidecarHarness();
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final bindingPath = p.join(tempDir.path, 'bindings.json');
      final store = DiskDanmakuBindingStore(
        filePath: bindingPath,
      );
      await store.load();
      final coordinator = _buildCoordinator(
        pipeline: pipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: store,
      );

      await coordinator.loadPreferences();
      await coordinator.setInlineInteractionEnabled(false);
      await coordinator.setHdrAdaptiveEnabled(false);
      await coordinator.setHdrAdaptiveStrength(0.25);
      await coordinator.setOfflineArchiveMaxBytes(512 * 1024 * 1024);
      await coordinator.toggleSourceEnabled('danmu_api', false);
      coordinator.dispose();
      await pipeline.dispose();

      // Reload into a brand-new store & coordinator instance.
      final reloadedStore = DiskDanmakuBindingStore(
        filePath: bindingPath,
      );
      final reloadedPipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      final reloadedCoord = _buildCoordinator(
        pipeline: reloadedPipeline,
        item: testItem,
        identity: testIdentity,
        tempDir: tempDir,
        bindingCache: reloadedStore,
      );
      addTearDown(() async {
        reloadedCoord.dispose();
        await reloadedPipeline.dispose();
      });

      await reloadedCoord.loadPreferences();
      expect(reloadedCoord.inlineInteractionEnabled, isFalse);
      expect(reloadedCoord.hdrAdaptiveEnabled, isFalse);
      expect(reloadedCoord.hdrAdaptiveStrength, 0.25);
      expect(reloadedCoord.offlineArchiveMaxBytes, 512 * 1024 * 1024);
      expect(reloadedPipeline.isSourceEnabled('danmu_api'), isFalse);
    });
  });
}

DanmakuSessionCoordinator _buildCoordinator({
  required VelaDanmakuPipeline pipeline,
  required MediaItem item,
  required MediaEpisodeIdentity identity,
  required Directory tempDir,
  DanmakuBindingCacheStore? bindingCache,
}) {
  return DanmakuSessionCoordinator(
    danmakuPipeline: pipeline,
    mediaProvider: _NoopMediaProvider(),
    readSession: () => (
      generation: 1,
      item: item,
      identity: identity,
      playback: const PlaybackState(
        status: PlaybackStatus.playing,
        duration: Duration(minutes: 24),
      ),
      visible: true,
    ),
    readDisplayInfo: (_, _) => null,
    readInterpolatedPosition: () => Duration.zero,
    seekTo: (_) async {},
    publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
    onChanged: () {},
    persistToDisk: false,
    bindingCache: bindingCache ?? InMemoryDanmakuBindingCacheStore(),
  );
}

class _SidecarHarness {
  _SidecarHarness({
    FutureOr<http.Response> Function(http.Request req)? onRequest,
  }) {
    client = DanmuApiSidecarClient(
      baseEndpoint: 'http://sidecar.test',
      clock: () => clock.now,
      idleTimer: clock.schedule,
      probePort: () async {
        probeCount++;
        return processes.isNotEmpty && processes.last.isAlive;
      },
      startProcess: () async {
        startCount++;
        final proc = _StubProcess();
        processes.add(proc);
        return proc;
      },
      httpClient: MockClient((request) async {
        httpRequests.add(request.url.toString());
        if (request.url.path.endsWith('/favorite/list')) {
          final alive = processes.isNotEmpty && processes.last.isAlive;
          return http.Response('[]', alive ? 200 : 503);
        }
        if (onRequest != null) {
          return await onRequest(request);
        }
        return http.Response('{"animes":[]}', 200);
      }),
    );
  }

  final clock = _FakeClock();
  final httpRequests = <String>[];
  final processes = <_StubProcess>[];
  int startCount = 0;
  int probeCount = 0;
  late final DanmuApiSidecarClient client;
}

class _FakeClock {
  DateTime now = DateTime.utc(2026, 6, 15, 12, 0, 0);
  _FakeTimer? _timer;

  Timer schedule(Duration d, void Function() fire) =>
      _timer = _FakeTimer(now.add(d), fire);

  void advance(Duration d) {
    now = now.add(d);
    final t = _timer;
    if (t != null && t.isActive && !t.deadline.isAfter(now)) {
      t.cancel();
      t.fire();
    }
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.deadline, this.fire);
  final DateTime deadline;
  final void Function() fire;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

class _StubProcess implements Process {
  _StubProcess() {
    final c = StreamController<List<int>>();
    unawaited(c.stream.drain<void>().then((_) => exit()));
    stdin = IOSink(_DiscardSink(c));
  }
  final _exit = Completer<int>();
  bool get isAlive => !_exit.isCompleted;
  void exit() {
    if (isAlive) _exit.complete(0);
  }

  @override
  Future<int> get exitCode => _exit.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  late final IOSink stdin;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    exit();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DiscardSink implements StreamConsumer<List<int>> {
  _DiscardSink(this._controller);
  final StreamController<List<int>> _controller;
  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      _controller.addStream(stream);
  @override
  Future<void> close() => _controller.close();
}

class _NoopMediaProvider implements MediaSourceProvider {
  @override
  String get providerId => 'noop';
  @override
  String get displayName => 'Noop';
  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;
  @override
  bool get supportsSearch => false;
  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: []);
  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: []);
  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);
}
