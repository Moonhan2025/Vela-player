import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _Provider extends LocalFileMediaSourceProvider {
  _Provider()
    : super(historyStore: LocalWatchHistoryStore(persistToDisk: false));
  int scans = 0;
  int subtitleScans = 0;
  @override
  Future<List<String>> findSiblingSubtitles(String videoPath) async {
    subtitleScans++;
    return const [];
  }

  @override
  Future<String?> findSiblingDanmakuSidecar(String videoPath) async {
    scans++;
    return null;
  }
}

void main() {
  final provider = _Provider();
  late VelaDanmakuPipeline pipeline;
  late DanmakuSessionCoordinator coordinator;
  late MediaItem item;
  late FileOfflineDanmakuArchive archive;
  int starts = 0, probes = 0, requests = 0;
  MediaItem stream(
    String series,
    String key,
    String locator,
    MediaSourceKind kind,
  ) => MediaItem(
    id: 'opaque',
    providerId: 'rule',
    kind: kind,
    locator: locator,
    displayTitle: '第1集',
    metadata: const {'aliases': '["原題","别名"]', 'seasonNumber': '1'},
    episodeIdentity: MediaEpisodeIdentity(
      episodeKey: key,
      episodeIndex: 1,
      episodeNumber: 1,
      series: MediaIdentity(
        canonicalId: series,
        title: '中文名',
        externalIds: const {'bangumi': '8'},
      ),
    ),
  );

  setUp(() async {
    item = stream('8', 's01e01', 'opaque', MediaSourceKind.communityExtension);
    provider.scans = starts = probes = requests = 0;
    final dir = await Directory.systemTemp.createTemp('vela-d1-');
    final db = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
    );
    archive = FileOfflineDanmakuArchive(db);
    pipeline = VelaDanmakuPipeline(
      offlineArchive: archive,
      userDanmakuDir: dir.path,
      sidecarClient: DanmuApiSidecarClient(
        baseEndpoint: 'http://fixture.invalid',
        probePort: () async {
          probes++;
          return true;
        },
        startProcess: () async {
          starts++;
          return null;
        },
        httpClient: MockClient((_) async {
          requests++;
          return http.Response('{}', 200);
        }),
      ),
    );
    coordinator = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: provider,
      readSession: () => (
        generation: 1,
        item: item,
        identity: item.episodeIdentity,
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
    )..attach();
    addTearDown(() async {
      coordinator.dispose();
      await pipeline.dispose();
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  test(
    'D1 direct HTTP item never reaches local provider or history stat',
    () async {
      final local = _Provider();
      final backend = MultiSourceTestBackend();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local,
        identityResolver: local,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        settingsStore: AppSettingsStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      const url = 'https://fixture.invalid/s01e01';
      var stats = 0;
      await IOOverrides.runZoned(
        () async {
          await controller.openMediaItem(
            stream('8', 's01e01', url, MediaSourceKind.localFile),
          );
          await controller.closeCurrentMedia();
        },
        createFile: (name) {
          if (name == url) stats++;
          return Zone.root.run(() => File(name));
        },
      );
      expect(backend.openRequests.single.uri, url);
      expect([stats, local.subtitleScans, local.scans], [0, 0, 0]);
    },
  );

  for (final path in [
    'opaque',
    'vela-stream://8/s01e01',
    'https://fixture.invalid/s01e01',
    'http://fixture.invalid/s01e01',
  ]) {
    test('D1 skip stat and sibling lookup $path', () async {
      item = stream(
        'bangumi:8',
        's01e01',
        path,
        path == 'opaque'
            ? MediaSourceKind.communityExtension
            : MediaSourceKind.localFile,
      );
      await pipeline.updatePlaybackActivity(
        mediaActive: false,
        danmakuEnabled: false,
      );
      var files = 0;
      await IOOverrides.runZoned(
        () async {
          coordinator.loadForCurrent(item, 1);
          await pumpEventQueue();
          coordinator.openManualDanmakuSearch();
        },
        createFile: (name) {
          if (name == path) files++;
          return Zone.root.run(() => File(name));
        },
      );
      expect([files, provider.scans], [0, 0]);
      expect(coordinator.suggestedSearchKeyword, '中文名');
      expect(coordinator.danmakuSearchTitles, containsAll(['原題', '别名']));
    });
  }

  for (final (series, storedSeries, storedEpisode) in [
    ('8', 'bangumi:8', 's01e01'),
    ('bangumi:8', 'bangumi:8', 's01e01'),
    ('bangumi:8', '8', 's01e01'),
    ('8', 'bangumi:8', 'bangumi:8:ep:801'),
  ]) {
    test(
      'D1 local 1A hit $series from $storedSeries/$storedEpisode, no Node/probe/HTTP',
      () async {
        final key = DanmakuBindingKey(
          mediaCanonicalId: storedSeries,
          episodeKey: storedEpisode,
        );
        await pipeline.applyRemoteArchiveComments(
          mediaCanonicalId: key.mediaCanonicalId,
          episodeKey: key.episodeKey,
          comments: const [
            DanmakuComment(
              id: 'a',
              sourceId: 'danmu_api',
              timestamp: Duration(seconds: 2),
              text: 'local',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xffffffff,
            ),
          ],
          label: 'local',
          serverUrl: 'http://fixture.invalid',
          serverLabel: 'server',
          episodeId: 9,
        );
        expect(await archive.list(key), hasLength(1));
        coordinator.cancelLoad();
        item = stream(
          series,
          'bangumi:8:ep:801',
          'vela-stream://8/s01e01',
          MediaSourceKind.communityExtension,
        );
        await coordinator.applySeriesDanmakuPreferences(
          const SeriesPreference(danmakuOffsetMs: 300),
        );
        coordinator.preloadStream(item, () => true);
        coordinator.onMediaOpening();
        coordinator.loadForCurrent(item, 1);
        for (
          var i = 0;
          i < 100 && pipeline.totalMergedCount == 0 && probes == 0;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await pumpEventQueue();
        expect([starts, probes, requests], [0, 0, 0]);
        expect(
          pipeline.queryWindow(const Duration(seconds: 3)).single.text,
          'local',
        );
        expect(
          pipeline.currentSources
              .singleWhere((s) => s.sourceId == 'danmu_api')
              .offset
              .inMilliseconds,
          300,
        );
      },
    );
  }
}
