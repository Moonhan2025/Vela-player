import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/stream_partition_binding.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

import '../../control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import '../../stream_session_binding_test.dart' show streamFixtures;
import '../danmaku_engine/fixtures/match_probe.dart' show probe, cyber;

class _Measured extends DanmuApiSidecarClient {
  _Measured(this.result) : super(baseEndpoint: 'https://fixture.invalid');
  final DanmuMatchFetchResult result;
  String? title;
  int? number;
  final durations = <int>[];

  @override
  Future<bool> ensureSidecarAvailable() async => true;

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context,
    DanmuMatchRun? execution,
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber,
    List<String> extraTitles = const [],
    Duration? deadlineOverride,
  }) async {
    title = fallbackTitle;
    number = fallbackEpisodeNumber;
    durations.add(videoDurationSeconds);
    return fallbackEpisodeNumber == 3 ? result : null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('B7-H01 history JSON and B7-H06 SQLite exact partition first', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    const work = 'bangumi:12';
    final key = LogicalEpisodeKey(work, provisionalEpisodeKey(work, 2, 7));
    final locator = encodeStreamRecentLocator(key);
    final path = '${dir.path}/history.json';
    final store = LocalWatchHistoryStore(stateFilePath: path);
    await store.upsert(
      RecentWatchEntry(
        locator: locator,
        displayTitle: '第 07 集',
        bangumiChineseTitle: 'Show S2',
        episodeKey: key.episodeKey,
        episodeNumber: 7,
        lastPosition: const Duration(seconds: 70),
        duration: const Duration(minutes: 22),
        lastOpenedAt: DateTime.now(),
        bangumiSubjectId: 12,
      ),
    );
    final reopened = LocalWatchHistoryStore(stateFilePath: path);
    await reopened.load();
    final recent = reopened.findByLocator(locator)!;
    expect(recent.streamSubjectId, isNull);
    expect(recent.hasStreamIdentityConflict, isFalse);
    expect(recent.episodeKey, key.episodeKey);
    expect(recent.seriesTitle, 'Show S2');
    expect(provisionalEpisode('bangumi:13', key.episodeKey), isNull);
    expect(provisionalEpisodeKey(work, 1, 7), isNot(key.episodeKey));
    final repo = await SqliteLibraryRepository.open(VelaDataDir.resolve({'LOCALAPPDATA': dir.path}));
    addTearDown(repo.close);
    final binding = StreamPartitionBinding(repositoryResolver: () async => repo);
    StreamIdentity identity(
      LogicalEpisodeKey episode, {
      String asset = 'rev',
      String source = 'one',
      String? part,
    }) => StreamIdentity(
      episode: episode,
      sourceKey: (endpointId: 'stream-rule:test', providerItemId: source),
      assetRevision: asset,
      bindingRevision: 'binding',
      part: part,
    );
    Future<bool> save(StreamIdentity id, int position) => repo.writeStreamProgress(
      identity: id,
      positionMs: position,
      durationMs: 1500000,
      watchedMs: position,
      completed: false,
      revision: 1,
      expectedRevision: 0,
      updatedAt: DateTime.now(),
    );
    expect(await save(identity(key), 70000), isTrue);
    final real = LogicalEpisodeKey(work, 'bangumi:12:ep:107');
    final old = identity(key);
    expect((await binding.readStreamPartition(old))?.positionMs, 70000);
    for (final id in [
      identity(real, asset: 'changed'),
      identity(real, source: 'two'),
      identity(real, part: 'A'),
    ]) {
      StreamPartitionBinding.attachProvisional(id, season: 2, number: 7);
      expect(await binding.readStreamPartition(id), isNull);
    }
    final active = identity(real);
    StreamPartitionBinding.attachProvisional(active, season: 2, number: 7);
    expect((await binding.readStreamPartition(active))?.positionMs, 70000);
    expect(await save(active, 90000), isTrue);
    expect((await binding.readStreamPartition(active))?.positionMs, 90000);
  });

  test('B7 offline provisional_identity', () async {
    for (final n in [0, 12, 100000000]) {
      final model = await loadStreamWorkDetail(
        store: BangumiDiscoveryStore(
          client: HttpBangumiSearchClient(client: MockClient((_) async => http.Response('', 503))),
        ),
        subject: const BangumiSubjectCandidate(id: 12, nameCn: '', name: 'Show S2'),
        subjectDetail: BangumiSubjectDetail(subjectId: 12, name: 'Show S2', eps: n, platform: 'TV'),
      );
      if (n == 12) {
        final chapter = model.allChapters.elementAt(6);
        expect(chapter.chapterKey, 'provisional:v1:b12:s2:main:7');
        final key = LogicalEpisodeKey(model.workId, chapter.chapterKey);
        expect(parseStreamRecentLocator(encodeStreamRecentLocator(key))?.episodeKey, key.episodeKey);
      }
    }
  });
  test('B7-H11 automatic sidecar request uses series and provisional key', () async {
    final promoted = (await probe(
      ['$cyber(2022)【TV动画】from renren', '$cyber(2022)【TV动画】from animeko'],
      counts: {1: 60, 2: 178},
      seconds: 0,
      clustered: false,
      duration: 720000,
    ))!;
    expect(promoted.episodeId, 203);
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final disk = DiskDanmakuBindingStore(repository: h.repo);
    await disk.load();
    final remote = _Measured(promoted);
    final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
    addTearDown(pipeline.dispose);
    const identity = MediaEpisodeIdentity(
      episodeKey: 'provisional:v1:b8:s1:main:3',
      episodeIndex: 3,
      episodeNumber: 3,
      series: MediaIdentity(canonicalId: 'bangumi:8', title: cyber, bangumiId: 8),
    );
    final item = MediaItem(
      id: 'bangumi:8',
      providerId: 'stream-rule:queue',
      kind: MediaSourceKind.communityExtension,
      displayTitle: '第 03 集',
      locator: 'vela-stream://work/3',
      episodeIdentity: identity,
      metadata: const {
        'originalTitle': cyber,
        'year': '2022',
        'seasonNumber': '1',
        'seasonEpisodeNumber': '3',
        'absoluteEpisodeNumber': '3',
        'mainEpisodeCount': '10',
      },
    );
    final video = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: item.locator,
      duration: const Duration(seconds: 1440),
    );
    final coordinator = DanmakuSessionCoordinator(
      danmakuPipeline: pipeline,
      mediaProvider: ControlCenterFakeMediaProvider(),
      bindingCache: disk,
      persistToDisk: false,
      readSession: () => (generation: 3, item: item, identity: identity, playback: video, visible: true),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (_, {subtitle, Object? kind}) {},
      onChanged: () {},
    );
    addTearDown(coordinator.dispose);
    coordinator.attach();
    coordinator.preloadStream(item, () => true);
    await f.wait(() => remote.durations.isNotEmpty);
    coordinator.onMediaOpening();
    coordinator.loadForCurrent(item, 3);
    coordinator.onPlaybackSample(video);
    await f.wait(() => disk.length == 1, reason: 'adopt preload');
    expect(remote.durations, [0]);
    expect(remote.number, 3);
    expect(remote.title, cyber);
    expect(
      disk
          .confirmed(
            const DanmakuBindingKey(mediaCanonicalId: 'bangumi:8', episodeKey: 'provisional:v1:b8:s1:main:3'),
          )
          ?.episodeId,
      103,
    );
  });
}
