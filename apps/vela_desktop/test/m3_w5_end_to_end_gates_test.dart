import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_style.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/testing/vela_test_bridge.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost,
        kTestRuntimeConfig;

const _seriesId = 'series-frieren';
const _epKey = 'ep-01';
const _bindingKey = DanmakuBindingKey(
  mediaCanonicalId: _seriesId,
  episodeKey: _epKey,
);
const _testItem = MediaItem(
  id: _epKey,
  providerId: 'local_file',
  kind: MediaSourceKind.localFile,
  displayTitle: '[ANi] Frieren - 01 [1080p].mkv',
  locator: 'Frieren - 01.mkv',
);
const _testIdentity = MediaEpisodeIdentity(
  episodeKey: _epKey,
  series: MediaIdentity(canonicalId: _seriesId, title: 'Frieren'),
  episodeIndex: 1,
  episodeNumber: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late VelaDataDir dataDir;
  late SqliteLibraryRepository repo;
  late FileOfflineDanmakuArchive archive;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_m3_w5_gates_');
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

  group('G3 1A offline archive SWR closed loop', () {
    test(
      'archive writes on first load, then fresh and stale rewatch restore locally with zero sidecar starts, probes, or first-screen HTTP',
      () async {
        final harness = _SidecarHarness();
        final writer = VelaDanmakuPipeline(
          userDanmakuDir: p.join(tempDir.path, 'user_danmaku_writer'),
          sidecarClient: harness.client,
          offlineArchive: archive,
          clock: () => harness.clock.now,
        );
        writer.prepareEpisodeContext(mediaCanonicalId: _seriesId);
        await writer.applyRemoteArchiveComments(
          episodeKey: _epKey,
          mediaCanonicalId: _seriesId,
          comments: _sampleComments('first', count: 4),
          label: 'First',
          serverUrl: 'http://sidecar.test',
          serverLabel: 'default',
          episodeId: 1001,
        );
        expect(writer.totalMergedCount, 4);
        final archived = await archive.list(_bindingKey);
        expect(archived, hasLength(1));
        expect(archived.single.commentCount, 4);
        await writer.dispose();

        Future<void> rewatch(OfflineArchiveRestoreStatus expected) async {
          final pipeline = VelaDanmakuPipeline(
            userDanmakuDir: p.join(tempDir.path, 'user_danmaku_${expected.name}'),
            sidecarClient: harness.client,
            offlineArchive: archive,
            clock: () => harness.clock.now,
          );
          final coordinator = _buildCoordinator(
            pipeline: pipeline,
            clock: () => harness.clock.now,
          );
          try {
            coordinator.attach();
            coordinator.loadForCurrent(_testItem, 1);
            await _waitUntil(
              () =>
                  pipeline.totalMergedCount == 4 &&
                  pipeline.lastRestoreDecision?.status == expected,
            );
            await pumpEventQueue(times: 5);
            expect(pipeline.firstScreenRemoteRequestCount, 0);
            expect(pipeline.opportunisticRefreshCount, 0);
            expect(harness.startCount, 0);
            expect(harness.probeCount, 0);
            expect(harness.httpRequests, isEmpty);
          } finally {
            coordinator.dispose();
            await pipeline.dispose();
          }
        }

        await rewatch(OfflineArchiveRestoreStatus.freshComplete);
        harness.clock.advance(const Duration(days: 10));
        await rewatch(OfflineArchiveRestoreStatus.staleComplete);
      },
    );

    test('corrupted archive body is isolated without crash or sidecar wakeup', () async {
      final harness = _SidecarHarness();
      final entry = await _seedCompressedArchive(
        archive: archive,
        key: _bindingKey,
        sourceId: 'danmu_api',
        comments: _sampleComments('corrupt', count: 3),
        archivedAt: harness.clock.now.subtract(const Duration(minutes: 30)),
      );
      final bodyFile = File(
        dataDir.child(
          p.join('danmaku_archive', entry.sha256.substring(0, 2), '${entry.sha256}.bin'),
        ),
      );
      await bodyFile.writeAsBytes(<int>[1, 2, 3, 4, 5], flush: true);

      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user_danmaku_corrupt'),
        sidecarClient: harness.client,
        offlineArchive: archive,
        clock: () => harness.clock.now,
      );
      addTearDown(pipeline.dispose);
      pipeline.prepareEpisodeContext(mediaCanonicalId: _seriesId);
      final result = await pipeline.loadLocalWithArchive(episodeKey: _epKey);
      expect(result.totalMergedCount, 0);
      expect(
        pipeline.lastRestoreDecision?.status,
        OfflineArchiveRestoreStatus.missOrCorrupted,
      );
      expect(pipeline.lastRestoreDecision?.corruptedSourceIds, contains('danmu_api'));
      expect(harness.startCount, 0);
      expect(harness.httpRequests, isEmpty);
    });

    test(
      'HTTP 500, empty and malformed responses never overwrite a healthy archive, and local similar/keyword blocks recompute with zero network',
      () async {
        var mode = '500';
        final harness = _SidecarHarness(
          onRequest: (request) {
            if (request.url.path.contains('/comment/')) {
              return switch (mode) {
                '500' => http.Response('err', 500),
                'empty' => http.Response('[]', 200),
                _ => http.Response('{not-json', 200),
              };
            }
            return http.Response('{"animes":[]}', 200);
          },
        );
        final staleTime = harness.clock.now.subtract(const Duration(days: 10));
        await _seedCompressedArchive(
          archive: archive,
          key: _bindingKey,
          sourceId: 'danmu_api',
          comments: _ruleComments(),
          archivedAt: staleTime,
        );
        final bindingStore = DiskDanmakuBindingStore(
          filePath: p.join(tempDir.path, 'bindings.json'),
        );
        await bindingStore.load();
        await bindingStore.put(
          DanmakuEpisodeBinding(
            mediaCanonicalId: _seriesId,
            episodeKey: _epKey,
            episodeId: 1001,
            label: 'Ep1',
            serverUrl: 'http://sidecar.test',
            serverLabel: 'default',
            updatedAt: staleTime,
          ),
        );
        final ruleStore = DanmakuBlockRuleStore(
          file: File(p.join(tempDir.path, 'rules.json')),
        );
        await ruleStore.load();
        final pipeline = VelaDanmakuPipeline(
          userDanmakuDir: p.join(tempDir.path, 'user_danmaku_failures'),
          sidecarClient: harness.client,
          offlineArchive: archive,
          clock: () => harness.clock.now,
          blockRuleStore: ruleStore,
        );
        final coordinator = _buildCoordinator(
          pipeline: pipeline,
          bindingCache: bindingStore,
          blockRuleStore: ruleStore,
          clock: () => harness.clock.now,
        );
        addTearDown(() async {
          coordinator.dispose();
          ruleStore.dispose();
          await pipeline.dispose();
        });

        coordinator.attach();
        coordinator.loadForCurrent(_testItem, 1);
        await _waitUntil(
          () =>
              pipeline.totalMergedCount > 0 &&
              pipeline.lastRestoreDecision?.status ==
                  OfflineArchiveRestoreStatus.staleComplete,
        );
        await pumpEventQueue(times: 5);
        expect(harness.startCount, 0);
        expect(harness.probeCount, 0);
        expect(harness.httpRequests, isEmpty);
        await coordinator.updateDanmakuFilter(
          (config) => config.copyWith(
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
          ),
        );
        await pumpEventQueue(times: 2);
        expect(pipeline.totalMergedCount, 4);

        await pipeline.updatePlaybackActivity(
          mediaActive: true,
          danmakuEnabled: true,
        );
        expect(await pipeline.ensureSidecarAvailable(), isTrue);
        harness.httpRequests.clear();
        final startsBeforeRefresh = harness.startCount;
        final probesBeforeRefresh = harness.probeCount;
        for (final nextMode in <String>['500', 'empty', 'bad_json']) {
          mode = nextMode;
          await coordinator.refreshCurrentDanmaku();
          expect(pipeline.totalMergedCount, 4, reason: nextMode);
          final persisted = (await archive.list(_bindingKey)).single;
          expect(persisted.commentCount, 4, reason: nextMode);
        }
        expect(harness.startCount, startsBeforeRefresh);
        expect(harness.probeCount, probesBeforeRefresh);
        expect(harness.httpRequests, isNotEmpty);

        harness.httpRequests.clear();
        await coordinator.updateDanmakuFilter(
          (config) => config.copyWith(
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
          ),
        );
        await pumpEventQueue(times: 2);
        expect(pipeline.totalMergedCount, 4);

        final similarRule = await coordinator.blockDanmakuSimilar('前方高能 ×2');
        expect(similarRule, isNotNull);
        await pumpEventQueue(times: 3);
        expect(
          pipeline.mergedComments.any((comment) => comment.text.contains('前方高能')),
          isFalse,
        );
        final keywordRule = await coordinator.blockDanmakuKeyword('剧透预警');
        expect(keywordRule, isNotNull);
        await pumpEventQueue(times: 3);
        expect(pipeline.mergedComments.map((comment) => comment.text), ['日常吐槽']);
        expect(harness.httpRequests, isEmpty);
        expect(harness.startCount, startsBeforeRefresh);
        expect(harness.probeCount, probesBeforeRefresh);
      },
    );
  });

  group('G7 2A safe subtitle avoidance closed loop', () {
    test(
      'skips ASS/SSA, PGS and positioned cues, shifts plain bottom subtitles then restores, and never writes sub-ass-override',
      () async {
        final backend = _GateBackend(
          properties: <String, String>{
            'sid': '1',
            'sub-margin-y': '22',
            'sub-margin-y-offset': '0',
            'option-info/sub-margin-y-offset/type': 'int',
            'sub-pos': '100',
            'sub-text': 'Plain dialogue line',
          },
          tracks: const <TrackInfo>[
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: 'subrip',
              isSelected: true,
            ),
          ],
        );
        final harness = _TrackHarness(backend);
        addTearDown(() async {
          harness.dispose();
          await backend.dispose();
        });

        for (final codec in <String>[
          'ass',
          'ssa',
          'substation',
          's_text/ass',
          'hdmv_pgs_subtitle',
          'pgs',
          'vobsub',
          'dvd_subtitle',
          'unknown',
        ]) {
          backend.writes.clear();
          backend.setTracks(<TrackInfo>[
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: codec,
              isSelected: true,
            ),
          ]);
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 90,
            generation: harness.generation,
          );
          expect(backend.writes, isEmpty, reason: 'codec=$codec');
          expect(backend.properties['sub-margin-y-offset'], '0', reason: codec);
        }

        for (final text in <String>[
          r'{\pos(320,100)}Positioned',
          r'{\move(0,0,50,50)}Moving',
          r'{\an8}Top aligned',
        ]) {
          backend.writes.clear();
          backend.setTracks(const <TrackInfo>[
            TrackInfo(
              id: '1',
              type: TrackType.subtitle,
              codec: 'subrip',
              isSelected: true,
            ),
          ]);
          backend.properties['sub-text'] = text;
          await harness.coordinator.setOsdSubtitleOcclusion(
            visible: true,
            occludedHeightPx: 90,
            generation: harness.generation,
          );
          expect(backend.writes, isEmpty, reason: 'text=$text');
        }

        backend.properties['sub-text'] = 'Plain dialogue line';
        backend.writes.clear();
        backend.setTracks(const <TrackInfo>[
          TrackInfo(
            id: '1',
            type: TrackType.subtitle,
            codec: 'subrip',
            isSelected: true,
          ),
        ]);
        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: true,
          occludedHeightPx: 80,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '70');
        expect(backend.properties['sub-margin-y'], '22');

        await harness.coordinator.setOsdSubtitleOcclusion(
          visible: false,
          occludedHeightPx: 0,
          generation: harness.generation,
        );
        expect(backend.properties['sub-margin-y-offset'], '0');
        expect(backend.properties['sub-margin-y'], '22');
        expect(
          backend.writes.any((write) => write.$1 == 'sub-ass-override'),
          isFalse,
        );
      },
    );
  });

  group('G5 direct URL and outbound proxy policy', () {
    test('rejects private/loopback/non-HTTPS direct URLs and embedded proxy credentials', () {
      for (final rejected in <String>[
        'http://www.bilibili.com/video/BV1xx411c7mD',
        'https://127.0.0.1/video/BV1xx411c7mD',
        'https://[::1]/video/BV1xx411c7mD',
        'https://10.0.0.1/video/BV1xx411c7mD',
        'https://192.168.1.10/video/BV1xx411c7mD',
        'https://user:pass@www.bilibili.com/video/BV1xx411c7mD',
        'file:///etc/passwd',
        'https://www.bilibili.com/video/BV1xx411c7mD?token=secret',
        'https://www.bilibili.com/video/BV1xx411c7mD,https://v.qq.com/x/cover/abcd.html',
      ]) {
        final result = DanmakuDirectUrlPolicy.validate(rejected);
        expect(result.isAllowed, isFalse, reason: rejected);
      }
      final allowed = DanmakuDirectUrlPolicy.validate(
        'https://www.bilibili.com/video/BV1xx411c7mD?p=2&spm_id_from=333',
      );
      expect(allowed.isAllowed, isTrue);
      expect(allowed.platformId, 'bilibili');
      expect(allowed.canonicalTargetKey, 'bilibili:video:BV1xx411c7mD:p2');

      final badProxy = const DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.custom,
        customProxyUrl: 'http://alice:secret@127.0.0.1:7890',
      ).validate();
      expect(badProxy.isValid, isFalse);
      expect(badProxy.errorCode, 'userinfo_forbidden');
      expect(badProxy.normalizedUrl, isNull);

      final goodProxy = const DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.custom,
        customProxyUrl: 'socks5://127.0.0.1:1080',
      ).validate();
      expect(goodProxy.isValid, isTrue);
      expect(goodProxy.normalizedUrl, 'socks5://127.0.0.1:1080');
      expect(DanmakuOutboundProxyConfig.defaults.validate().isValid, isTrue);
      expect(DanmakuOutboundProxyConfig.defaults.effectiveFingerprint, 'off');
    });
  });

  group('G7 HDR/SDR danmaku adaptation math', () {
    test(
      'SDR is bit-exact, HDR weak/mid/strong converge monotonically, pure black stays 0, and SDR->HDR->SDR has no residue',
      () {
        const samples = <int>[
          0xFFFFFFFF,
          0xFFFF8040,
          0xFF00FFFF,
          0xFF303030,
          0xAAFF8040,
          0xFF000000,
          0x80000000,
        ];
        int adapt(
          int argb,
          DisplayHdrState state, {
          required bool enabled,
          required double strength,
        }) => DanmakuHdrColorAdapter.adaptArgb(
          argb,
          displayHdrState: state,
          hdrAdaptiveEnabled: enabled,
          hdrAdaptiveStrength: strength,
        );
        List<int> adaptAll(
          DisplayHdrState state, {
          required bool enabled,
          required double strength,
        }) => <int>[
          for (final argb in samples)
            adapt(argb, state, enabled: enabled, strength: strength),
        ];
        ({int maxAbsDiff, int changedPixels}) diff(
          List<int> baseline,
          List<int> candidate,
        ) {
          var maxAbsDiff = 0;
          var changedPixels = 0;
          for (var i = 0; i < baseline.length; i++) {
            var changed = false;
            for (final shift in <int>[16, 8, 0]) {
              final delta =
                  (((baseline[i] >> shift) & 0xFF) -
                          ((candidate[i] >> shift) & 0xFF))
                      .abs();
              if (delta > maxAbsDiff) maxAbsDiff = delta;
              if (delta > 0) changed = true;
            }
            if (changed) changedPixels++;
          }
          return (maxAbsDiff: maxAbsDiff, changedPixels: changedPixels);
        }

        double meanLuma(List<int> argbs) {
          var sum = 0.0;
          for (final argb in argbs) {
            sum +=
                0.2126 * ((argb >> 16) & 0xFF) +
                0.7152 * ((argb >> 8) & 0xFF) +
                0.0722 * (argb & 0xFF);
          }
          return sum / argbs.length;
        }

        for (final state in <DisplayHdrState>[
          DisplayHdrState.sdr,
          DisplayHdrState.unknown,
        ]) {
          final identity = adaptAll(state, enabled: true, strength: 0.75);
          final result = diff(samples, identity);
          expect(result.maxAbsDiff, 0, reason: state.name);
          expect(result.changedPixels, 0, reason: state.name);
        }
        final disabled = adaptAll(
          DisplayHdrState.hdr,
          enabled: false,
          strength: 1.0,
        );
        expect(diff(samples, disabled).maxAbsDiff, 0);

        final weak = adaptAll(DisplayHdrState.hdr, enabled: true, strength: 0.25);
        final medium = adaptAll(DisplayHdrState.hdr, enabled: true, strength: 0.5);
        final strong = adaptAll(DisplayHdrState.hdr, enabled: true, strength: 1.0);
        expect(diff(samples, weak).maxAbsDiff, greaterThan(0));
        expect(diff(samples, weak).changedPixels, greaterThan(0));
        expect(meanLuma(samples), greaterThan(meanLuma(weak)));
        expect(meanLuma(weak), greaterThan(meanLuma(medium)));
        expect(meanLuma(medium), greaterThan(meanLuma(strong)));

        final whiteWeak = (weak[0] >> 16) & 0xFF;
        final whiteMedium = (medium[0] >> 16) & 0xFF;
        final whiteStrong = (strong[0] >> 16) & 0xFF;
        expect(whiteWeak, greaterThan(whiteMedium));
        expect(whiteMedium, greaterThan(whiteStrong));

        expect(
          adapt(
            0xFF000000,
            DisplayHdrState.hdr,
            enabled: true,
            strength: 1.0,
          ),
          0xFF000000,
        );
        expect(
          adapt(
            0x80000000,
            DisplayHdrState.hdr,
            enabled: true,
            strength: 1.0,
          ),
          0x80000000,
        );
        expect((strong[4] >> 24) & 0xFF, 0xAA);

        final sdrBefore = adaptAll(DisplayHdrState.sdr, enabled: true, strength: 0.5);
        final hdrFrame = adaptAll(DisplayHdrState.hdr, enabled: true, strength: 0.5);
        final sdrAfter = adaptAll(DisplayHdrState.sdr, enabled: true, strength: 0.5);
        expect(diff(sdrBefore, hdrFrame).changedPixels, greaterThan(0));
        final roundTripDiff = diff(sdrBefore, sdrAfter);
        expect(roundTripDiff.maxAbsDiff, 0);
        expect(roundTripDiff.changedPixels, 0);
      },
    );
  });

  group('G9 .vela-profile schema v2 export and import', () {
    test(
      '3A LAN endpoint export warns and strips secrets; import applies atomically with idempotent recovery across phases',
      () async {
        const workspace = ProfileWorkspacePreferences(
          libraryFilter: 'local',
          librarySort: 'title',
          libraryViewMode: 'list',
        );
        const sourceStates = <DanmakuSourceStateEntry>[
          DanmakuSourceStateEntry(sourceKey: 'danmaku', enabled: true),
        ];
        await repo.m3Transaction((tx) async {
          await tx.putEndpoint(
            MediaSourceEndpoint(
              endpointId: 'ep-home',
              kind: MediaSourceKind.privateCloud,
              displayName: 'Home Emby',
              baseUri: Uri.parse('http://192.168.1.20:8096'),
              protocol: MediaSourceProtocol.emby,
              enabled: true,
              credentialRef: 'dpapi:local-secret-token',
            ),
          );
        });

        final service = VelaProfileBackupService(
          directory: Directory(dataDir.rootPath),
          repository: repo,
          readWorkspacePreferences: () => workspace,
          readDanmakuSourceStates: () => sourceStates,
        );
        final inspection = await service.inspectExport();
        expect(inspection.containsLanEndpoints, isTrue);
        expect(inspection.lanEndpointNames, hasLength(1));
        expect(inspection.lanEndpointNames.single, contains('Home Emby'));
        expect(inspection.warningMessage, isNotNull);

        final exportFile = File(dataDir.child('m3-w5-export.vela-profile'));
        final exportResult = await service.exportToFile(exportFile);
        expect(exportResult.success, isTrue);
        expect(exportResult.containsLanEndpoints, isTrue);
        expect(exportResult.warnings, isNotEmpty);
        final raw = await exportFile.readAsString();
        expect(raw, contains('http://192.168.1.20:8096'));
        expect(raw, isNot(contains('dpapi')));
        expect(raw, isNot(contains('local-secret-token')));
        expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
        final decoded = VelaProfileBackup.decodeAndValidate(raw);
        expect(decoded.isValid, isTrue);
        expect(decoded.profile!.schemaVersion, VelaProfileBackup.v2SchemaVersion);
        expect(decoded.profile!.hasLanRemoteEndpoints, isTrue);

        final phases = <String>[];
        final importService = VelaProfileBackupService(
          directory: Directory(dataDir.rootPath),
          repository: repo,
          onWorkspacePreferencesApplied: (_) {},
          onDanmakuSourceStatesApplied: (_) {},
          beforePhaseHook: phases.add,
        );
        var networkCalled = false;
        final imported = await HttpOverrides.runZoned(
          () => importService.importFromFile(exportFile),
          createHttpClient: (_) {
            networkCalled = true;
            throw StateError('Profile import must not issue HTTP requests.');
          },
        );
        expect(networkCalled, isFalse);
        expect(imported.success, isTrue);
        expect(
          phases,
          containsAll(<String>[
            'after_sql_commit',
            'before_committed_marker',
            'after_committed_cleanup',
          ]),
        );
        expect(await importService.readStoredWorkspacePreferences(), workspace);
        expect(await importService.readStoredDanmakuSourceStates(), sourceStates);
        final endpointsAfter = await repo.readM3Snapshot(
          (view) async => <String, MediaSourceEndpoint>{
            for (final endpoint in await view.endpoints())
              endpoint.endpointId: endpoint,
          },
        );
        expect(
          endpointsAfter['ep-home']!.credentialRef,
          'dpapi:local-secret-token',
        );
        expect(await repo.readSnapshot((view) => view.pendingImport()), isNull);

        expect((await importService.recoverPendingImport()).success, isTrue);
        expect((await importService.recoverPendingImport()).success, isTrue);
        expect(await repo.readSnapshot((view) => view.pendingImport()), isNull);

        final failing = VelaProfileBackupService(
          directory: Directory(dataDir.rootPath),
          repository: repo,
          beforePhaseHook: (stage) {
            if (stage == 'after_sql_commit') {
              throw StateError('injected import fault');
            }
          },
        );
        final failed = await failing.importFromFile(exportFile);
        expect(failed.success, isFalse);
        expect(await repo.readSnapshot((view) => view.pendingImport()), isNull);
        final recovery = VelaProfileBackupService(
          directory: Directory(dataDir.rootPath),
          repository: repo,
        );
        expect((await recovery.recoverPendingImport()).success, isTrue);
        expect((await recovery.recoverPendingImport()).success, isTrue);
        expect(await repo.readSnapshot((view) => view.pendingImport()), isNull);
        final endpointsRestored = await repo.readM3Snapshot(
          (view) async => <String, MediaSourceEndpoint>{
            for (final endpoint in await view.endpoints())
              endpoint.endpointId: endpoint,
          },
        );
        expect(
          endpointsRestored['ep-home']!.credentialRef,
          'dpapi:local-secret-token',
        );
      },
    );
  });

  group('G0/G1 VelaTestBridge bounded snapshot and sensitive sentinels', () {
    test(
      'state projects M3 read-only primitives with zero credential, proxy, title or local path leakage while release default stays disabled',
      () async {
        const forbiddenPath = r'C:\Users\secret-user\Videos\secret-episode.mkv';
        const forbiddenSecret = 'SECRET_SENTINEL_TOKEN_123';
        final backend = _GateBackend(
          properties: <String, String>{
            'sub-margin-y-offset': '64',
            'option-info/sub-margin-y-offset/type': 'int',
            'sub-text': 'subtitle $forbiddenPath $forbiddenSecret',
          },
        );
        backend.gateHost.hdrEnabled = true;
        backend.setHdrState(DisplayHdrState.hdr);
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: AppSettingsStore(persistToDisk: false),
        );
        addTearDown(controller.dispose);
        addTearDown(backend.dispose);
        final bridge = VelaTestBridge(controller);
        addTearDown(bridge.close);

        final danmaku = controller.danmakuSessionCoordinator;
        await danmaku.setHdrAdaptiveEnabled(true);
        await danmaku.setHdrAdaptiveStrength(0.75);
        await danmaku.setInlineInteractionEnabled(false);
        await danmaku.setOfflineArchiveMaxBytes(128 * 1024 * 1024);

        final snapshot = await bridge.debugSnapshot();
        expect(snapshot['display'], <String, Object?>{
          'hdr': true,
          'mode': 'HDR',
          'hdrState': 'hdr',
        });
        final danmakuNode = snapshot['danmaku'] as Map<String, Object?>;
        expect(danmakuNode['hdrAdaptiveEnabled'], isTrue);
        expect(danmakuNode['hdrAdaptiveStrength'], 0.75);
        expect(danmakuNode['inlineInteractionEnabled'], isFalse);
        expect(danmakuNode['offlineArchiveMaxBytes'], 128 * 1024 * 1024);
        expect(danmakuNode['firstScreenRemoteRequestCount'], 0);
        expect(
          (snapshot['subtitle'] as Map<String, Object?>)['avoidanceActive'],
          isTrue,
        );

        final encoded = jsonEncode(snapshot);
        for (final forbidden in <String>[
          forbiddenPath,
          forbiddenSecret,
          'Authorization',
          'Bearer',
          'DPAPI',
          '://',
          'token=',
          r'C:\',
          'Users',
          'credentialRef',
        ]) {
          expect(encoded, isNot(contains(forbidden)), reason: forbidden);
        }

        if (!kVelaTestBridgeEnabled) {
          await bridge.start(<String, String>{
            'VELA_TEST_BRIDGE_PORT': '65530',
            'VELA_TEST_BRIDGE_TOKEN': List<String>.filled(32, 'ab').join(),
          });
          expect(bridge.address, isNull);
        }
      },
    );
  });
}

List<DanmakuComment> _sampleComments(
  String prefix, {
  int count = 3,
  String sourceId = 'danmu_api',
}) => List<DanmakuComment>.generate(
  count,
  (index) => DanmakuComment(
    id: '$prefix-$index',
    timestamp: Duration(seconds: 5 + index * 2),
    text: '$prefix comment $index',
    mode: DanmakuMode.scrollRtl,
    colorArgb: 0xFFFFFFFF,
    sourceId: sourceId,
  ),
);

List<DanmakuComment> _ruleComments() => const <DanmakuComment>[
  DanmakuComment(
    id: 'c1',
    timestamp: Duration(seconds: 10),
    text: '前方高能',
    mode: DanmakuMode.scrollRtl,
    colorArgb: 0xFFFFFFFF,
    sourceId: 'danmu_api',
  ),
  DanmakuComment(
    id: 'c2',
    timestamp: Duration(seconds: 11),
    text: '前方高能!',
    mode: DanmakuMode.scrollRtl,
    colorArgb: 0xFFFFFFFF,
    sourceId: 'danmu_api',
  ),
  DanmakuComment(
    id: 'c3',
    timestamp: Duration(seconds: 12),
    text: '剧透预警',
    mode: DanmakuMode.scrollRtl,
    colorArgb: 0xFFFFFFFF,
    sourceId: 'danmu_api',
  ),
  DanmakuComment(
    id: 'c4',
    timestamp: Duration(seconds: 13),
    text: '日常吐槽',
    mode: DanmakuMode.scrollRtl,
    colorArgb: 0xFFFFFFFF,
    sourceId: 'danmu_api',
  ),
];

Uint8List _encodeLegacyRawBucket(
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
          (comment) => <String, Object?>{
            'id': comment.id,
            'timestampMs': comment.timestamp.inMilliseconds,
            'text': comment.text,
            'mode': comment.mode.name,
            'colorArgb': comment.colorArgb,
            'fontSize': comment.fontSize,
            'sourceId': comment.sourceId,
            'isSelf': comment.isSelf,
          },
        )
        .toList(growable: false),
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
}

Future<OfflineDanmakuIndexEntry> _seedCompressedArchive({
  required FileOfflineDanmakuArchive archive,
  required DanmakuBindingKey key,
  required String sourceId,
  required List<DanmakuComment> comments,
  required DateTime archivedAt,
  DateTime? validatedAt,
  DateTime? lastAccessedAt,
}) {
  final rawBytes = _encodeLegacyRawBucket(comments, sourceId: sourceId);
  return archive.writeCompressed(
    episode: key,
    sourceId: sourceId,
    rawBody: rawBytes,
    commentCount: comments.length,
    archivedAt: archivedAt,
    validatedAt: validatedAt ?? archivedAt,
    lastAccessedAt: lastAccessedAt ?? archivedAt,
  );
}

DanmakuSessionCoordinator _buildCoordinator({
  required DanmakuPipeline pipeline,
  DanmakuBindingCacheStore? bindingCache,
  DanmakuBlockRuleStore? blockRuleStore,
  DateTime Function()? clock,
}) {
  return DanmakuSessionCoordinator(
    danmakuPipeline: pipeline,
    mediaProvider: _NoopMediaProvider(),
    readSession: () => (
      generation: 1,
      item: _testItem,
      identity: _testIdentity,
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
    bindingCache: bindingCache,
    blockRuleStore: blockRuleStore,
    clock: clock,
  );
}

Future<void> _waitUntil(
  FutureOr<bool> Function() predicate, {
  int maxSteps = 120,
}) async {
  for (var i = 0; i < maxSteps; i++) {
    if (await predicate()) return;
    await pumpEventQueue(times: 2);
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  fail('Condition was not met in time');
}

final class _GateSurfaceHost extends ControlCenterFakeSurfaceHost
    implements DisplayColorHost {
  final StreamController<void> _displayChanges =
      StreamController<void>.broadcast();
  bool? hdrEnabled = false;

  @override
  Stream<void> get displayChanges => _displayChanges.stream;

  @override
  Future<bool?> queryHdrEnabled() async => hdrEnabled;

  @override
  Future<void> dispose() async {
    await _displayChanges.close();
    await super.dispose();
  }
}

final class _GateBackend
    implements PlayerBackend, SubtitleAvoidanceControl, DisplayHdrStateProvider {
  _GateBackend({
    Map<String, String>? properties,
    List<TrackInfo>? tracks,
  }) : properties = Map<String, String>.from(properties ?? const <String, String>{}),
       _state = PlaybackState(
         status: PlaybackStatus.playing,
         tracks: tracks ?? const <TrackInfo>[],
       );

  final _GateSurfaceHost gateHost = _GateSurfaceHost();
  final Map<String, String> properties;
  final List<(String, String)> writes = <(String, String)>[];
  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController =
      StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController =
      StreamController<BackendLogEntry>.broadcast();
  final StreamController<DisplayHdrState> _hdrController =
      StreamController<DisplayHdrState>.broadcast();
  PlaybackState _state;
  DisplayHdrState _hdrState = DisplayHdrState.sdr;

  void setHdrState(DisplayHdrState state) {
    _hdrState = state;
    if (!_hdrController.isClosed) _hdrController.add(state);
  }

  void setTracks(List<TrackInfo> tracks) {
    _state = _state.copyWith(tracks: tracks);
  }

  @override
  NativeVideoSurfaceHost get surfaceHost => gateHost;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  DisplayHdrState get displayHdrState => _hdrState;

  @override
  Stream<DisplayHdrState> get displayHdrStateStream => _hdrController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
    );
    if (!_stateController.isClosed) _stateController.add(_state);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    if (type == TrackType.subtitle) {
      properties['sid'] = trackId;
      _state = _state.copyWith(
        tracks: <TrackInfo>[
          for (final track in _state.tracks)
            if (track.type == TrackType.subtitle)
              TrackInfo(
                id: track.id,
                type: track.type,
                title: track.title,
                language: track.language,
                codec: track.codec,
                isDefault: track.isDefault,
                isSelected: track.id == trackId,
                isExternal: track.isExternal,
              )
            else
              track,
        ],
      );
    }
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {
    writes.add((name, value));
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<bool> supportsSubtitleMarginOffset() async =>
      properties.containsKey('option-info/sub-margin-y-offset/type');

  @override
  Future<int?> readSubtitleMarginY({required bool secondary}) async =>
      int.tryParse(
        properties[secondary ? 'secondary-sub-margin-y' : 'sub-margin-y'] ?? '',
      );

  @override
  Future<void> writeSubtitleMarginY({
    required bool secondary,
    required int value,
  }) async {
    final key = secondary ? 'secondary-sub-margin-y' : 'sub-margin-y';
    writes.add((key, '$value'));
    properties[key] = '$value';
  }

  @override
  Future<int?> readSubtitleMarginYOffset({required bool secondary}) async =>
      int.tryParse(
        properties[secondary
                ? 'secondary-sub-margin-y-offset'
                : 'sub-margin-y-offset'] ??
            '',
      );

  @override
  Future<void> writeSubtitleMarginYOffset({
    required bool secondary,
    required int value,
  }) async {
    final key = secondary
        ? 'secondary-sub-margin-y-offset'
        : 'sub-margin-y-offset';
    writes.add((key, '$value'));
    properties[key] = '$value';
  }

  @override
  Future<String?> readActiveSubtitleText({required bool secondary}) async =>
      properties[secondary ? 'secondary-sub-text' : 'sub-text'];

  @override
  Future<void> dispose() async {
    await gateHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
    await _hdrController.close();
  }
}

final class _TrackHarness {
  _TrackHarness(this.backend)
    : settings = AppSettingsStore(persistToDisk: false),
      preferences = ValueNotifier<PlaybackPreferences>(
        PlaybackPreferences.defaults,
      ),
      audio = AudioCoordinator(
        playerBackend: backend,
        persistToDisk: false,
        onToast: (_) {},
      ) {
    coordinator = TrackPresentationCoordinator(
      playerBackend: backend,
      readGeneration: () => generation,
      hasCurrentMedia: (gen) => !disposed && gen == generation && isOpen,
      serialize: _enqueue,
      preferences: preferences,
      pushToast: (_, {subtitle, kind = VelaToastKind.info}) {},
      enableLocalFontProbe: false,
      settings: settings,
      audioCoordinator: audio,
      isDisposed: () => disposed,
      isInitialized: () => initialized,
      isCurrent: (gen) => !disposed && gen == generation,
      isOpen: () => isOpen,
      readItem: () => item,
      readPlayback: () => backend.currentState,
      readOpeningGeneration: () => generation,
      openingFailed: () => false,
      updatePreference: (apply) async {
        preferences.value = apply(preferences.value);
      },
      readEngineProperty: (name) async =>
          await backend.getEngineProperty(name) ?? '',
    );
  }

  final _GateBackend backend;
  final AppSettingsStore settings;
  final ValueNotifier<PlaybackPreferences> preferences;
  final AudioCoordinator audio;
  late final TrackPresentationCoordinator coordinator;
  Future<void> _serialTail = Future<void>.value();
  int generation = 1;
  bool disposed = false;
  bool initialized = true;
  bool isOpen = true;
  MediaItem? item = const MediaItem(
    id: 'ep1',
    providerId: 'local',
    kind: MediaSourceKind.localFile,
    displayTitle: 'ep1.mkv',
    locator: 'ep1.mkv',
  );

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _serialTail.then((_) => task());
    _serialTail = next.catchError((Object _, StackTrace _) {});
    return next;
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    coordinator.dispose();
    unawaited(audio.dispose());
    settings.dispose();
    preferences.dispose();
  }
}

class _SidecarHarness {
  _SidecarHarness({
    FutureOr<http.Response> Function(http.Request request)? onRequest,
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
        final process = _StubProcess();
        processes.add(process);
        return process;
      },
      httpClient: MockClient((request) async {
        httpRequests.add(request.url.toString());
        if (request.url.path.endsWith('/favorite/list')) {
          final alive = processes.isNotEmpty && processes.last.isAlive;
          return http.Response('[]', alive ? 200 : 503);
        }
        if (onRequest != null) return await onRequest(request);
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

  Timer schedule(Duration duration, void Function() fire) =>
      _timer = _FakeTimer(now.add(duration), fire);

  void advance(Duration duration) {
    now = now.add(duration);
    final timer = _timer;
    if (timer != null && timer.isActive && !timer.deadline.isAfter(now)) {
      timer.cancel();
      timer.fire();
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
    final controller = StreamController<List<int>>();
    unawaited(controller.stream.drain<void>().then((_) => exit()));
    stdin = IOSink(_DiscardSink(controller));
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
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);
}
