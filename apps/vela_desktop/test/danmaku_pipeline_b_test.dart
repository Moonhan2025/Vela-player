import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

class _RefreshPipeline extends VelaDanmakuPipeline {
  _RefreshPipeline({
    required super.externalSourceFetcher,
    super.userDanmakuDir,
  });

  @override
  bool get canQuerySidecar => true;
}

void main() {
  const extra = VelaDanmakuPipeline.supplementalSourceId;
  const episode = 'ep-01';
  late Directory temp;
  late SqliteLibraryRepository repo;
  late VelaDanmakuPipeline pipeline;

  Future<void> restore() async {
    await pipeline.loadLocalWithArchive(
      episodeKey: episode,
      mediaCanonicalId: 'series',
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vela_supplement_');
    final dir = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    repo = await SqliteLibraryRepository.open(dir);
    pipeline = VelaDanmakuPipeline(
      offlineArchive: FileOfflineDanmakuArchive(repo),
      userDanmakuDir: dir.child('user-danmaku'),
    );
    await restore();
  });

  tearDown(() async {
    await pipeline.dispose();
    await repo.close();
    await temp.delete(recursive: true);
  });

  List<DanmakuComment> pool(String tag, int count, int lag) => List.generate(
    count,
    (i) => DanmakuComment(
      id: 'comment-$i',
      sourceId: 'danmu_api',
      timestamp: Duration(seconds: 5 + i * i + lag),
      text: '$tag comment $i',
      mode: DanmakuMode.scrollRtl,
      colorArgb: 0xFFFFFFFF,
    ),
  );

  Future<void> primary(int count, {bool manual = false}) async {
    await pipeline.applyRemoteArchiveComments(
      episodeKey: episode,
      comments: pool('primary', count, 0),
      label: 'primary',
      episodeId: 10,
      serverLabel: 'A',
      serverUrl: 'https://a.example',
      manualBinding: manual,
    );
  }

  test(
    'explicit refresh keeps the richer archive on a partial reply',
    () async {
      var size = 2;
      var calls = 0;
      final remote = _RefreshPipeline(
        userDanmakuDir: temp.path,
        externalSourceFetcher:
            (
              id, {
              required episodeKey,
              required mediaCanonicalId,
              timeoutOverride,
            }) async {
              calls++;
              return DanmuMatchFetchResult(
                label: 'new',
                episodeId: 11,
                comments: pool('new', size, 0),
                serverUrl: 'https://b.example',
                serverLabel: 'B',
              );
            },
      );
      addTearDown(remote.dispose);
      await remote.loadLocalWithArchive(
        episodeKey: episode,
        mediaCanonicalId: 'series',
      );
      await remote.applyRemoteArchiveComments(
        episodeKey: episode,
        comments: pool('old', 14, 0),
        label: 'old',
        episodeId: 10,
        serverLabel: 'A',
        serverUrl: 'https://a.example',
      );
      Future<void> refresh() => remote.refreshArchiveSources(
        sourceIds: {'danmu_api'},
        isOpportunistic: false,
        allowSidecarWakeup: true,
        fence: remote.currentFence,
        episodeKey: episode,
        mediaCanonicalId: 'series',
      );
      await refresh();
      expect(remote.totalMergedCount, 14);
      expect(remote.lastMatchedEpisodeId, 10);
      size = 80;
      await refresh();
      expect(remote.totalMergedCount, 80);
      expect(remote.lastMatchedEpisodeId, 11);
      expect(calls, 2);
    },
  );

  Future<bool> attach({
    int count = 25,
    int lag = 4,
    DanmakuVersionFence? fence,
  }) => pipeline.applySupplementalComments(
    episodeKey: episode,
    expectedFence: fence ?? pipeline.currentFence,
    result: DanmuMatchFetchResult(
      label: 'other',
      episodeId: 20,
      serverLabel: 'B',
      serverUrl: 'https://b.example',
      comments: pool('other', count, lag),
    ),
  );

  DanmakuSourceInfo supplement() =>
      pipeline.currentSources.singleWhere((s) => s.sourceId == extra);

  test(
    'compatible supplement uses primary clock and survives offline replay',
    () async {
      await primary(25);
      await pipeline.setSourceOffset('danmu_api', const Duration(seconds: 2));
      expect(await attach(), isTrue);
      expect(supplement().enabled, isTrue);
      expect(supplement().offset, const Duration(seconds: -2));
      expect(pipeline.activeRemotePool!.episodeId, 10);
      expect(pipeline.mergedComments.map((c) => c.id).toSet(), hasLength(50));
      await pipeline.setSourceOffset(extra, Duration.zero);
      expect(await attach(count: 26), isFalse);
      expect(supplement().offset, Duration.zero);
      await restore();
      expect(supplement().enabled, isTrue);
      expect(supplement().offset, const Duration(seconds: -4));
      expect(
        pipeline.mergedComments.where((c) => c.sourceId == extra),
        hasLength(25),
      );
      expect(await attach(count: 5), isFalse);
      await restore();
      expect(supplement().commentCount, 25);
    },
  );

  test('re-enabling an archived primary restores its matching supplement offline', () async {
    await primary(25);
    expect(await attach(), isTrue);
    await pipeline.setSourceEnabled('danmu_api', false);
    await restore();
    expect(pipeline.totalMergedCount, 0);
    await pipeline.setSourceEnabled('danmu_api', true);
    expect(pipeline.totalMergedCount, 50);
    expect(supplement().offset, const Duration(seconds: -4));
  });

  test('first manual nudge preserves alignment and series offset', () async {
    final session = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: LocalFileMediaSourceProvider(
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      ),
      readSession: () => (
        generation: 1,
        item: null,
        identity: null,
        playback: const PlaybackState(status: PlaybackStatus.playing),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
      onChanged: () {},
      persistToDisk: false,
    );
    addTearDown(session.dispose);
    session.attach();
    await session.setGlobalDanmakuOffsetMs(1000);
    await session.applySeriesDanmakuPreferences(
      const SeriesPreference(danmakuOffsetMs: 2000),
    );
    await primary(25);
    expect(await attach(), isTrue);
    await pumpEventQueue();
    expect(supplement().offset, const Duration(seconds: -2));
    await session.adjustSourceOffset(extra, const Duration(milliseconds: 500));
    expect(supplement().offset, const Duration(milliseconds: -1500));
    await session.adjustSourceOffset(extra, const Duration(milliseconds: 500));
    expect(supplement().offset, const Duration(milliseconds: -1000));
  });

  test('imported empty source list resets cached toggles but not opt-in sources', () async {
    await primary(14);
    expect(await attach(count: 40, lag: 4), isTrue);
    pipeline.applySourceStates(const [
      DanmakuSourceStateEntry(sourceKey: 'danmu_api', enabled: false),
    ]);
    expect(pipeline.totalMergedCount, 0);
    pipeline.applySourceStates(const [], replace: true);
    expect(pipeline.isSourceEnabled('danmu_api'), isTrue);
    expect(supplement().enabled, isFalse);
    expect(pipeline.totalMergedCount, 14);
  });

  for (final n in [14, 19, 25]) {
    test(
      'uncertain or conflicting primary ($n) leaves a selectable candidate',
      () async {
        await primary(n);
        expect(await attach(count: 40, lag: n == 25 ? 900 : 4), isTrue);
        pipeline.applySourceStates(const [
          DanmakuSourceStateEntry(sourceKey: extra, enabled: true),
        ]);
        expect(supplement().enabled, isFalse);
        expect(pipeline.totalMergedCount, n);
        await pipeline.setSourceEnabled(extra, true);
        expect(pipeline.totalMergedCount, n + 40);
        await restore();
        expect(supplement().enabled, isFalse);
        expect(pipeline.totalMergedCount, n);
      },
    );
  }

  test(
    'manual binding removes the old supplement from memory and disk',
    () async {
      await primary(25);
      await attach();
      final fence = pipeline.currentFence;
      await primary(25, manual: true);
      expect(await attach(fence: fence), isFalse);
      expect(pipeline.currentSources, hasLength(1));
      await restore();
      expect(pipeline.currentSources, hasLength(1));
    },
  );

  test(
    'changing the primary invalidates in-flight supplements and old offsets',
    () async {
      await primary(25);
      await attach();
      await pipeline.setSourceOffset(extra, const Duration(seconds: 7));
      final fence = pipeline.currentFence;
      await pipeline.applyRemoteComments(
        episodeKey: episode,
        comments: pool('replacement', 25, 0),
        label: 'replacement',
        episodeId: 11,
        serverLabel: 'A',
        serverUrl: 'https://a.example',
      );
      expect(await attach(fence: fence), isFalse);
      expect(pipeline.currentSources, hasLength(1));
      await restore();
      expect(pipeline.currentSources, hasLength(1));
      expect(await attach(), isTrue);
      expect(supplement().offset, const Duration(seconds: -4));
    },
  );

  test(
    'late results cannot return after invalidation or episode switch',
    () async {
      await primary(25);
      var fence = pipeline.currentFence;
      pipeline.advanceBindingRevision();
      expect(await attach(fence: fence), isFalse);
      fence = pipeline.currentFence;
      await pipeline.clearOfflineArchive();
      expect(await attach(fence: fence), isFalse);
      fence = pipeline.currentFence;
      await pipeline.loadLocalWithArchive(
        episodeKey: 'ep-02',
        mediaCanonicalId: 'series',
      );
      expect(await attach(fence: fence), isFalse);
      expect(pipeline.currentSources, isEmpty);
    },
  );
}
