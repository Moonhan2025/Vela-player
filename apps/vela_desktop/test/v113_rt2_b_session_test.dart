import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/playback_session.dart' show buildStreamRecentChapters;
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';
import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'package:vela_desktop/src/app/stream_session_binding.dart';

import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'v113_danmu_partial_trust_test.dart' show probe, cyber;

class _Measured extends DanmuApiSidecarClient {
  _Measured(this.result):super(baseEndpoint:'https://fixture.invalid');
  final DanmuMatchFetchResult result;
  void Function()? during;
  int direct = 0;

  @override
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    DanmuMatchRun? execution, int? labelOffset, required String sourceId,
    required Object bangumiId, required int episodeNumber, String? bangumiTitle,
    String? serverUrl, String? serverLabel, Duration? deadlineOverride,
  }) async {
    direct++;
    return result;
  }

  final durations = <int>[];

  @override
  Future<bool> ensureSidecarAvailable() async => true;

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context,DanmuMatchRun? execution,required String sourceId,
    required String fileName,String? fileHash16Mb,int fileSizeBytes=0,int videoDurationSeconds=0,
    String? fallbackTitle,int? fallbackEpisodeNumber,int? fallbackSeasonNumber,
    List<String> extraTitles=const [],Duration? deadlineOverride,
  }) async {
    durations.add(videoDurationSeconds);
    during?.call();
    return fallbackEpisodeNumber == 3 ? result : null;
  }
}

void main() {
  for (final (old, year) in [(2001, 2019), (2003, 2009), (2008, 2024)]) {
    test('cached year $year excludes only old hit $old', () async {
      const title = '水果篮子';
      final key = LogicalEpisodeKey('bangumi:8', 'bangumi:8:ep:803');
      final recent = RecentWatchEntry(locator: encodeStreamRecentLocator(key),
          displayTitle: title, bangumiChineseTitle: title, episodeKey: key.episodeKey, episodeNumber: 3,
          lastPosition: Duration.zero, duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime.utc(2026));
      final cached = StreamEpisodeCatalog([
        for (var n = 1; n <= 3; n++)
          BangumiEpisodeEntry(externalId: 800+n, type: 0, rawSort: n.toDouble(),
              displayNumber: '$n', order: n, title: '第$n集'),
      ], season: 1, complete: true, year: '$year',
          subject: const BangumiSubjectCandidate(id: 8, name: title, nameCn: ''));
      final chapters = buildStreamRecentChapters([recent], recent, key,
          catalog: BangumiEpisodeCatalog(subjectId: 8, status: BangumiFetchStatus.complete,
              issue: null, episodes: cached));
      final chapter = chapters.last;
      expect(chapter.year, '$year');
      expect(chapter.query.year, year);
      final f = streamFixtures;
      final h = await f.start();
      addTearDown(h.close);
      h.server.searchTitle = title;
      h.server.episodeName = '第3集';
      final intent = f.intent(rules: [f.rule(name: 'cached', host: 'alpha')], chapters: chapters, selected: key);
      expect((await f.open(h, intent)).opened, isTrue);
      final item = h.controller.localQueueSnapshot().current!.item;
      final context = DanmakuSessionCoordinator.streamTitles(item);
      expect(context.year, year);
      final hit = await probe(['$title($old)【TV动画】from dandan'], title: title,
          context: context);
      expect(hit?.trusted, isNot(true));
    });
  }
  test('B05 cached total beats one-row queue at actual session handoff', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    const title = '我推的孩子';
    h.server.searchTitle = title;
    h.server.episodeName = '第1集';
    final key = f.chapter(catalogId: 801, episodeNumber: 1, title: title).episode;
    final recent = RecentWatchEntry(locator: encodeStreamRecentLocator(key),
        displayTitle: title, episodeKey: key.episodeKey, episodeNumber: 1,
        lastPosition: Duration.zero, duration: const Duration(minutes: 90),
        lastOpenedAt: DateTime.utc(2026));
    final subject = resolveStreamSubject(
        const BangumiSubjectCandidate(id: 8, name: title, nameCn: '', episodeCount: 11),
        BangumiSubjectDetail(subjectId: 8, name: title, eps: 1));
    final rows = StreamEpisodeCatalog([
      BangumiEpisodeEntry(externalId: 801, type: 0, rawSort: 1,
          displayNumber: '1', order: 1, title: '第1集'),
    ], subject: subject, year: '2023', complete: true, season: 1);
    final local = StreamLocalBinding.repository(h.repo);
    await local.localChaptersLoader(subject, rows, null);
    final cached = local.cachedCatalog(8)!;
    final chapters = buildStreamRecentChapters([recent], recent, key,
        metadata: (aliases: [title], title: title, season: null),
        catalog: BangumiEpisodeCatalog(subjectId: 8, status: BangumiFetchStatus.complete,
            issue: null, episodes: cached));
    final intent = f.intent(rules: [f.rule(name: 'count', host: 'alpha')], chapters: chapters);
    expect((await f.open(h, intent)).opened, isTrue);
    final item = h.controller.localQueueSnapshot().current!.item;
    final context = DanmakuSessionCoordinator.streamTitles(item);
    expect(context.year, 2023);
    expect(context.mainEpisodeCount, 11);
    expect(context.singleFeature, isFalse);
    final result = await probe(['$title(2023) from dandan'], title: title, seconds: 5400,
        episode: 1, context: context, type: '电影', film: ['正片']);
    expect(result?.verifiedFeature, isNot(true));
  });
  test('multi-episode detail also overrides a single search hit', () {
    final subject = resolveStreamSubject(
        const BangumiSubjectCandidate(id: 8, name: '我推的孩子', nameCn: '', episodeCount: 1),
        BangumiSubjectDetail(subjectId: 8, name: '我推的孩子', eps: 11));
    expect(subject.episodeCount, 11);
  });
  for (final mode in ['early', 'snapshot', 'during', 'series', 'stale', 'conflict']) {
    final clustered = mode == 'early';
    final series = mode == 'series';
    test('B04 automatic handoff $mode', () async {
      final conflict = mode == 'conflict';
      final promoted = conflict ? (await probe(['$cyber(2022)【TV动画】from dandan']))! : series ? (await probe(['$cyber(2022) from dandan'],
          type: '电影', film: ['正片'], rebind: 1))! : (await probe(['$cyber(2022)【TV动画】from renren',
        '$cyber(2022)【TV动画】from animeko'], counts: {1:60, 2:178},
        seconds: 0, clustered: clustered, duration: clustered ? null : 720000))!;
      expect(promoted.episodeId, series ? 101 : conflict ? 103 : 203);
      final f = streamFixtures;
      final h = await f.start();
      addTearDown(h.close);
      final disk = DiskDanmakuBindingStore(repository: h.repo);
      await disk.load();
      if (series) {
        await disk.putSeries(DanmakuSeriesBinding(seriesKey: 'bangumi:8', seasonNumber: 1,
            bangumiId: 1, bangumiTitle: '$cyber(2022) from dandan', serverUrl: 'http://localhost',
            serverLabel: 'fixture', updatedAt: DateTime.now()));
      }
      final remote = _Measured(promoted);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      final n = series ? 1 : 3;
      final identity = MediaEpisodeIdentity(episodeKey: 's01e0$n', episodeIndex: n,
          episodeNumber: n, series: const MediaIdentity(canonicalId: 'bangumi:8', title: cyber, bangumiId: 8));
      final item = MediaItem(id:'bangumi:8', providerId:'stream-rule:queue',
        kind:MediaSourceKind.communityExtension, displayTitle:cyber, locator:'vela-stream://work/3',
        episodeIdentity: identity, metadata: {'originalTitle':cyber,'year':'2022',
          'seasonNumber':'1','seasonEpisodeNumber':'$n','absoluteEpisodeNumber':'$n','mainEpisodeCount':'11'});
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri:item.locator, duration:Duration(seconds: series ? 5400 : 1440));
      final coordinator = DanmakuSessionCoordinator(danmakuPipeline:pipeline,
        cachedSubjectYear: (id) => conflict && id == 8 ? 2001 : null,
        mediaProvider:ControlCenterFakeMediaProvider(),bindingCache:disk,persistToDisk:false,
        readSession:()=> (generation:3,item:item,identity:identity,playback:mode == 'snapshot' || series ? video : video.copyWith(duration: Duration.zero),visible:true),
        readDisplayInfo:(_,_)=>null,readInterpolatedPosition:()=>Duration.zero,seekTo:(_) async {},
        publishToast:(_,{subtitle,Object? kind}){},onChanged:(){});
      addTearDown(coordinator.dispose);
      coordinator.attach();
      if (mode == 'early' || mode == 'snapshot') {
        coordinator.preloadStream(item, () => true);
        await f.wait(() => remote.durations.isNotEmpty);
      }
      coordinator.onMediaOpening();
      if (mode == 'stale') {
        coordinator.onPlaybackSample(video, generation: 2);
        coordinator.onPlaybackSample(video.copyWith(currentUri: 'vela-stream://work/2'));
      }
      if (mode == 'early') coordinator.onPlaybackSample(video);
      if (mode == 'during') remote.during = () => coordinator.onPlaybackSample(video);
      coordinator.loadForCurrent(item,3);
      if (series) {
        await f.wait(() => remote.durations.isNotEmpty || disk.length > 0);
        expect(remote.direct, 1);
        expect(remote.durations, [5400]);
        expect(disk.length, 0);
        return;
      }
      await f.wait(() => disk.length == 1, reason:'adopt preload');
      expect(remote.durations, [0]);
      if (conflict) expect(disk.seriesLength, 0);
      expect(disk.confirmed(const DanmakuBindingKey(
          mediaCanonicalId:'bangumi:8', episodeKey:'s01e03'))?.episodeId, mode == 'stale' ? 203 : 103);
    });
  }
}
