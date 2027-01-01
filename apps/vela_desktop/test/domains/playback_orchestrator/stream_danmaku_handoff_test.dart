import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/playback_session.dart' show buildStreamRecentChapters;
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import '../../control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import '../../stream_session_binding_test.dart' show streamFixtures;
import 'package:vela_desktop/src/app/stream_session_binding.dart';

import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import '../danmaku_engine/fixtures/match_probe.dart' show probe, cyber;

class _Measured extends DanmuApiSidecarClient {
  _Measured(this.result):super(baseEndpoint:'https://fixture.invalid');
  final DanmuMatchFetchResult result;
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
    return fallbackEpisodeNumber == 3 ? result : null;
  }
}

void main() {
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
    final chapters = buildStreamRecentChapters([recent], recent, key,
        metadata: (aliases: [title], title: title, season: null), subjectEpisodeCount: 11,
        catalog: BangumiEpisodeCatalog(subjectId: 8, status: BangumiFetchStatus.complete,
          issue: null, episodes: [
            BangumiEpisodeEntry(externalId: 801, type: 0, rawSort: 1,
                displayNumber: '1', order: 1, title: '第1集'),
          ]));
    final intent = f.intent(rules: [f.rule(name: 'count', host: 'alpha')], chapters: chapters);
    expect((await f.open(h, intent)).opened, isTrue);
    final item = h.controller.localQueueSnapshot().current!.item;
    final context = DanmakuSessionCoordinator.streamTitles(item);
    expect(context.mainEpisodeCount, 11);
    expect(context.singleFeature, isFalse);
    final result = await probe(['$title(2023) from dandan'], title: title, seconds: 5400,
        episode: 1, context: context, type: '电影', film: ['正片']);
    expect(result?.verifiedFeature, isNot(true));
  });
  test('B05 one recent row does not establish a feature', () {
    final key = LogicalEpisodeKey('bangumi:42', 'bangumi:42:ep:501');
    final entry = RecentWatchEntry(locator: encodeStreamRecentLocator(key),
        displayTitle: '我推的孩子', episodeKey: key.episodeKey, episodeNumber: 1,
        lastPosition: Duration.zero, duration: const Duration(minutes: 90),
        lastOpenedAt: DateTime.utc(2026));
    final chapter = buildStreamRecentChapters([entry], entry, key,
        catalog: BangumiEpisodeCatalog(subjectId: 42, status: BangumiFetchStatus.complete,
          expectedTotal: 1, issue: null, episodes: [
            BangumiEpisodeEntry(externalId: 501, type: 0, rawSort: 1,
                displayNumber: '1', order: 1, title: '首集'),
          ])).single;
    expect(chapter.query.singleFeature, isFalse);
    for (final total in [1, 11]) {
      final restored = buildStreamRecentChapters([entry], entry, key,
          subjectEpisodeCount: total,
          subjectDetail: BangumiSubjectDetail(subjectId: 42, name: '我推的孩子', eps: 1),
          catalog: BangumiEpisodeCatalog(subjectId: 42, status: BangumiFetchStatus.complete,
            expectedTotal: 1, issue: null, episodes: [
              BangumiEpisodeEntry(externalId: 501, type: 0, rawSort: 1,
                  displayNumber: '1', order: 1, title: '首集'),
            ])).single;
      expect(restored.query.singleFeature, total == 1);
    }
  });
  for (final clustered in [true, false]) {
    test('B04 recheck adopted density before binding clustered=$clustered', () async {
      final promoted = (await probe(['$cyber(2022)【TV动画】from renren',
        '$cyber(2022)【TV动画】from animeko'], counts: {1:60, 2:178},
        seconds: 0, clustered: clustered, duration: clustered ? null : 720000))!;
      expect(promoted.episodeId, 203);
      final f = streamFixtures;
      final h = await f.start();
      addTearDown(h.close);
      final disk = DiskDanmakuBindingStore(repository: h.repo);
      await disk.load();
      final remote = _Measured(promoted);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      const identity = MediaEpisodeIdentity(episodeKey: 's01e03', episodeIndex: 3,
          episodeNumber: 3, series: MediaIdentity(canonicalId: 'bangumi:8', title: cyber, bangumiId: 8));
      final item = MediaItem(id:'bangumi:8', providerId:'stream-rule:queue',
        kind:MediaSourceKind.communityExtension, displayTitle:cyber, locator:'vela-stream://work/3',
        episodeIdentity: identity, metadata: const {'originalTitle':cyber,'year':'2022',
          'seasonNumber':'1','seasonEpisodeNumber':'3','absoluteEpisodeNumber':'3','mainEpisodeCount':'10'});
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri:item.locator, duration:const Duration(seconds:1440));
      final coordinator = DanmakuSessionCoordinator(danmakuPipeline:pipeline,
        mediaProvider:ControlCenterFakeMediaProvider(),bindingCache:disk,persistToDisk:false,
        readSession:()=> (generation:3,item:item,identity:identity,playback:video,visible:true),
        readDisplayInfo:(_,_)=>null,readInterpolatedPosition:()=>Duration.zero,seekTo:(_) async {},
        publishToast:(_,{subtitle,Object? kind}){},onChanged:(){});
      addTearDown(coordinator.dispose);
      coordinator.attach();
      coordinator.preloadStream(item, () => true);
      await f.wait(() => remote.durations.isNotEmpty);
      coordinator.onMediaOpening();
      coordinator.loadForCurrent(item,3);
      coordinator.onPlaybackSample(video);
      await f.wait(() => disk.length == 1, reason:'adopt preload');
      expect(remote.durations, [0]);
      expect(disk.confirmed(const DanmakuBindingKey(
          mediaCanonicalId:'bangumi:8', episodeKey:'s01e03'))?.episodeId, 103);
    });
  }
  test('partial writes one SQLite episode and no series, next episode starts without duration', () async {
    final partial = (await probe(['$cyber(2022)【TV动画】from dandan'],timeouts:['youku']))!;
    expect(partial.trusted,isTrue);
    expect(partial,isNot(isA<VerifiedSeriesMatch>()));
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    final disk = DiskDanmakuBindingStore(repository:h.repo);
    await disk.load();
    final remote = _Measured(partial);
    final archive = FileOfflineDanmakuArchive(h.repo);
    final pipeline = VelaDanmakuPipeline(sidecarClient:remote,offlineArchive:archive);
    addTearDown(pipeline.dispose);
    var n = 3;
    MediaItem item() => MediaItem(id:'bangumi:8',providerId:'stream-rule:queue',
      kind:MediaSourceKind.communityExtension,displayTitle:cyber,locator:'vela-stream://work/$n',
      metadata:{'originalTitle':cyber,'year':'2022','seasonNumber':'1','seasonEpisodeNumber':'$n',
        'danmakuEpisodeKey':'s01e0$n','absoluteEpisodeNumber':'$n','mainEpisodeCount':'10'});
    var playing = item();
    PlaybackState video(int seconds) => PlaybackState(status:PlaybackStatus.playing,
      currentUri:playing.locator,duration:Duration(seconds:seconds));
    final coordinator = DanmakuSessionCoordinator(danmakuPipeline:pipeline,
      mediaProvider:ControlCenterFakeMediaProvider(),bindingCache:disk,persistToDisk:false,
      readSession:()=> (generation:n,item:playing,identity:null,playback:video(0),visible:true),
      readDisplayInfo:(_,_)=>null,readInterpolatedPosition:()=>Duration.zero,seekTo:(_) async {},
      publishToast:(_,{subtitle,Object? kind}){},onChanged:(){});
    addTearDown(coordinator.dispose);
    coordinator.attach();
    coordinator.onMediaOpening();
    coordinator.loadForCurrent(playing,n);
    coordinator.onPlaybackSample(video(1440));
    await f.wait(()=>disk.length == 1,reason:'partial persisted');
    await disk.flush();
    const key = DanmakuBindingKey(mediaCanonicalId:'bangumi:8',episodeKey:'s01e03');
    final fresh = DiskDanmakuBindingStore(repository:h.repo);
    await fresh.load();
    expect(fresh.confirmed(key)?.episodeId,partial.episodeId);
    expect(fresh.length,1);
    expect(fresh.seriesLength,0);
    for (var i=0;i<100 && (await archive.list(key)).isEmpty;i++) {
      await Future<void>.delayed(const Duration(milliseconds:20));
    }
    expect(await archive.list(key),isNotEmpty);
    expect(remote.durations,[1440]);
    coordinator.onMediaClosing(n);
    n++;
    playing = item();
    coordinator.onMediaOpening();
    coordinator.loadForCurrent(playing,n);
    await f.wait(()=>remote.durations.length>=2,reason:'next episode');
    expect(remote.durations[1],0);
    expect(disk.seriesLength,0);
  });
  test('trusted feature metadata reaches sidecar matching and TV veto', () async {
    for (final movie in [true,false]) {
      final title = movie ? '莉兹与青鸟' : '我推的孩子';
      final year = movie ? 2018 : 2023;
      final item = MediaItem(id:'1',providerId:'stream-rule:queue',
        kind:MediaSourceKind.communityExtension,displayTitle:title,locator:'vela-stream://work/1',
        metadata:Map.unmodifiable({
          ...streamFeatureMetadata(movie:movie,single:movie,mainCount:movie ? 1 : 11,special:false),
          'year':'$year','originalTitle':title,'catalogComplete':'true',
          'seasonEpisodeNumber':'1','absoluteEpisodeNumber':'1',
          if (movie) 'nonMain':'true',
        }));
      final ctx = DanmakuSessionCoordinator.streamTitles(item);
      expect(ctx.online && ctx.complete,isTrue);
      expect(ctx.mainEpisodeCount,movie ? 1 : 11);
      expect(ctx.seasonEpisode,1);
      expect(ctx.absolute,1);
      final result = await probe(['$title($year)${movie ? ' ' : '【TV动画】'}from dandan'],
        title:title,year:year,seconds:5400,episode:1,context:ctx,
        type:movie ? '电影' : 'TV动画',film:movie ? ['PV',title] : null);
      expect(result?.episodeId,movie ? 102 : 101);
      expect(result?.verifiedFeature,movie);
    }
  });
  test('one independent timeout permits only the current episode', () async {
    final result = await probe(['$cyber(2022)【TV动画】from dandan'],timeouts:['youku']);
    expect(result?.trusted,isTrue);
    expect(result,isNot(isA<VerifiedSeriesMatch>()));
    final conflict = await probe(['$cyber(2022)【TV动画】from dandan'],timeouts:['dandan']);
    expect(conflict?.trusted,isNot(true));
  });
  test('莉兹与青鸟 and 我推的孩子 retain distinct trusted metadata', () {
    for (final n in [1,11]) {
      final data = streamFeatureMetadata(movie:n==1, single:n==1, mainCount:n, special:false);
      expect(data['isMovie'],(n==1).toString());
      expect(data['singleFeature'],(n==1).toString());
      expect(data['mainEpisodeCount'],'$n');
      expect(data.containsKey('videoDurationSeconds'),isFalse);
    }
  });
}
