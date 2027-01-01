import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/playback_session.dart' show buildStreamRecentChapters;
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';

import '../../control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import '../../danmaku_session_b_test.dart' show SessionTestClient;
import '../../stream_session_binding_test.dart' show streamFixtures;
import 'fixtures/match_catalog.dart' show Rt3MockSidecar, json;
import 'fixtures/match_probe.dart' show cyber, probe;

const _web = '$cyber(2022)【WEB】from animeko';
const _episode = '【animeko】第3话 犯罪高手';
const _tv = '$cyber(2022)【TV动画】from dandan';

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
  group('g8 ona cyberpunk binding', () {
    for (final partial in [false, true]) {
      Rt3MockSidecar sidecar() {
        final client = Rt3MockSidecar(
          baseEndpoint: 'http://localhost',
          launcherPath: 'managed',
          parentEnvironmentOverride: const {},
          httpClient: MockClient((request) async {
            final path = request.url.path;
            if (path.endsWith('/search/anime')) {
              return json({
                if (partial) ...{
                  'partial': true,
                  'timedOutSources': ['youku', 'iqiyi', 'dandan'],
                },
                'animes': [
                  {'animeId': 1, 'animeTitle': _web, 'episodeCount': 10, 'typeDescription': 'WEB'},
                ],
              });
            }
            if (path.endsWith('/bangumi/1')) {
              return json({'bangumi': {
                'animeTitle': _web,
                'typeDescription': 'WEB',
                'episodes': [
                  for (var n = 1; n <= 10; n++)
                    {'episodeId': 100 + n, 'episodeNumber': n,
                      'episodeTitle': n == 3 ? _episode : '【animeko】第$n话'},
                ],
              }});
            }
            expect(path, endsWith('/comment/103'));
            return json({'comments': [
              for (var i = 0; i < 19; i++)
                {'p': '${i * 70},1,16777215', 'm': 'comment-$i'},
            ]});
          }),
        );
        addTearDown(client.dispose);
        return client;
      }

      test('G8 Cyberpunk episode 03, 19 comments, partial=$partial', () async {
        final client = sidecar();
        final run = DanmuMatchRun();
        final hit = await client.matchAndFetch(
          execution: run,
          sourceId: 'danmu_api',
          fileName: '$cyber (2022) - 03.mp4',
          fallbackTitle: cyber,
          fallbackEpisodeNumber: 3,
          videoDurationSeconds: 1440,
          context: DanmuSearchContext([cyber], year: 2022),
        );
        expect(hit?.label, '$_web · $_episode');
        expect(hit?.quality?.effectiveCount, 19);
        expect(run.incompleteSearch, partial);
        expect(hit?.trusted, isTrue);
        if (partial) expect(hit, isNot(isA<VerifiedSeriesMatch>()));
      });

      test('G8 local playback binds and archives episode 03, partial=$partial', () async {
        final h = await streamFixtures.start();
        addTearDown(h.close);
        final disk = DiskDanmakuBindingStore(repository: h.repo);
        await disk.load();
        final archive = FileOfflineDanmakuArchive(h.repo);
        final pipeline = VelaDanmakuPipeline(sidecarClient: sidecar(),
            offlineArchive: archive, userDanmakuDir: h.root.path);
        addTearDown(pipeline.dispose);
        const key = DanmakuBindingKey(mediaCanonicalId: 'bangumi:309311', episodeKey: 's01e03');
        const identity = MediaEpisodeIdentity(episodeKey: 's01e03', episodeIndex: 3,
            episodeNumber: 3, series: MediaIdentity(canonicalId: 'bangumi:309311',
                title: cyber, bangumiId: 309311));
        final item = MediaItem(id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
            locator: '${h.root.path}/$cyber (2022) - 03.mp4', displayTitle: cyber,
            episodeIdentity: identity, metadata: const {'year': '2022'});
        final video = PlaybackState(status: PlaybackStatus.playing, currentUri: item.locator,
            duration: const Duration(seconds: 1440));
        final toasts = <String>[];
        final session = DanmakuSessionCoordinator(
          danmakuPipeline: pipeline, mediaProvider: ControlCenterFakeMediaProvider(),
          bindingCache: disk, persistToDisk: false,
          readSession: () => (generation: 1, item: item, identity: identity, playback: video, visible: true),
          readDisplayInfo: (_, _) => null, readInterpolatedPosition: () => Duration.zero,
          seekTo: (_) async {}, onChanged: () {},
          publishToast: (text, {subtitle, Object? kind}) => toasts.add(text),
        );
        addTearDown(session.dispose);
        session.attach();
        session.onMediaOpening();
        session.loadForCurrent(item, 1);
        session.onPlaybackSample(video);
        await streamFixtures.wait(() => pipeline.totalMergedCount == 19);
        await streamFixtures.wait(() => disk.length == 1);
        await disk.flush();
        final reloaded = DiskDanmakuBindingStore(repository: h.repo);
        await reloaded.load();
        expect(reloaded.confirmed(key)?.episodeId, 103);
        if (partial) expect(reloaded.seriesLength, 0);
        for (var i = 0; i < 100 && (await archive.list(key)).isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect((await archive.list(key)).single.commentCount, 19);
        expect(toasts.join(), contains('弹幕加载成功'));
        expect(toasts.join(), isNot(contains('待确认')));
      });
    }

    test('G8 trusts the dandan 跑者 alias when animeko times out', () async {
      const title = '赛博朋克：边缘跑者(2022)【网络放送】from dandan';
      const episode = '【dandan】第3话 犯罪高手';
      DanmuSearchContext local({String? original}) => DanmakuSessionCoordinator.streamTitles(MediaItem(
        id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
        locator: '$cyber - 03.mp4', displayTitle: cyber,
        metadata: {'year': '2022', 'originalTitle': ?original},
      ));
      const english = 'Cyberpunk: Edgerunners';
      expect(local(original: english).originalTitle, english);
      final context = local();
      expect(context.title, cyber);
      expect(context.aliases.first, cyber);
      final run = DanmuMatchRun();
      final hit = await probe([title], title: context.title, context: context,
          timeouts: ['animeko'], run: run, lengths: {1: 10}, labels: {1: episode});
      expect(run.incompleteSearch, isTrue);
      expect(hit?.label, '$title · $episode');
      expect(hit?.episodeId, 103);
      expect(hit?.trusted, isTrue);
      expect(hit, isNot(isA<VerifiedSeriesMatch>()));
      expect((await probe([title], context: context, timeouts: ['dandan']))?.trusted, isNot(true));
    });

    test('B1 animeko with independent timeout and unrelated dandan hits', () async {
      final hit = await probe([
        _web,
        for (var i = 0; i < 25; i++) '其他作品$i(2019)【TV动画】from dandan',
      ], counts: {1: 19}, labels: {1: _episode}, timeouts: ['renren']);
      expect(hit?.label, '$_web · $_episode');
      expect(hit?.trusted, isTrue);
      expect(hit, isNot(isA<VerifiedSeriesMatch>()));
    });

    test('B1 animeko still requires attributable failure and exact identity', () async {
      for (final result in [
        await probe([_web], timeouts: ['animeko']),
        await probe([_web], timeouts: ['unknown']),
        await probe([_web], timeouts: ['youku'], year: null),
        await probe([_web], timeouts: ['youku'], labels: {1: '第4话'}),
        await probe([_web], timeouts: ['youku'], counts: {1: 0}),
        await probe([_web], timeouts: ['youku'], custom: true),
        await probe([_web, _tv], timeouts: ['youku']),
      ]) {
        expect(result?.trusted, isNot(true));
      }
    });

    test('B1 excludes non-core feeds', () async {
      for (final feed in ['renren', 'youku', 'iqiyi', 'tencent', 'mgtv']) {
        final hit = await probe([_web.replaceFirst('animeko', feed)], timeouts: ['dandan']);
        expect(hit?.trusted, isFalse, reason: feed);
      }
    });

    for (final tag in ['WEB', '网络放送', 'ONA']) {
      test('bare title accepts $tag but explicit TV conflicts both ways', () async {
        final raw = _web.replaceFirst('WEB', tag);
        for (final (a, b) in [(cyber, raw), (raw, cyber), (_web, raw)]) {
          expect(DanmuSearchTerms.sameQualifiers(a, b), isTrue);
        }
        for (final (a, b) in [(_tv, raw), (raw, _tv)]) {
          expect(DanmuSearchTerms.sameQualifiers(a, b), isFalse);
          expect(DanmuSearchTerms.detailEditionAgrees(a, b), isFalse);
        }
        expect(DanmuSearchTerms.detailEditionAgrees(raw, '', episodeTitle: '第3话【TV动画】'), isFalse);
        expect(DanmuSearchTerms.detailEditionAgrees(_tv, '', episodeTitle: '第3话【$tag】'), isFalse);
        expect(DanmuSearchTerms.detailEditionAgrees(raw, '', detailType: 'TV动画'), isFalse);
        expect(DanmuSearchTerms.detailEditionAgrees(_tv, '', detailType: '【$tag】'), isFalse);
        expect(DanmuSearchTerms.detailEditionAgrees(raw, _web), isTrue);
        expect((await probe([raw], timeouts: ['youku']))?.trusted, isTrue);
      });
    }

    test('other serialized ONA also qualifies', () async {
      final hit = await probe(['历物语(2016)【WEB】from animeko'], title: '历物语', year: 2016);
      expect(hit?.trusted, isTrue);
    });

    test('undated presentation fallback cannot bypass ONA conflicts', () async {
      for (final raw in ['$cyber BD版【WEB】', '$cyber【WEB】【TV动画】', '$cyber【WEB-DL】']) {
        final hit = await probe(['$raw from animeko'], year: null);
        expect(hit?.trusted, isNot(true), reason: raw);
      }
    });

    test('release, cut and language labels remain strict on ONA', () async {
      for (final tag in ['WEB-DL', 'WebRip', '网络版', '网路版', 'BD版', 'Blu-ray',
        'DVD', '英配版', '国语版', '无修版', '导演剪辑版']) {
        final other = _web.replaceFirst('WEB', tag);
        for (final title in [cyber, _tv, _web]) {
          expect(DanmuSearchTerms.sameQualifiers(title, other), isFalse, reason: tag);
        }
        expect(DanmuSearchTerms.detailEditionAgrees(_web, other), isFalse, reason: tag);
        expect(DanmuSearchTerms.detailEditionAgrees(_web, '', episodeTitle: '$_episode【$tag】'),
            isFalse, reason: tag);
        final mixed = _web.replaceFirst('【WEB】', '【WEB】【$tag】');
        expect((await probe([mixed]))?.trusted, isNot(true), reason: tag);
      }
    });
  });

  group('session handoff and cached year', () {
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
  });

  group('untrusted match cold recovery', () {
    for (final recovery in [false, true]) {
      test('untrusted match saves only episode 03, cold recovery=$recovery', () async {
        final h = await streamFixtures.start();
        addTearDown(h.close);
        final disk = DiskDanmakuBindingStore(repository: h.repo);
        await disk.load();
        final archive = FileOfflineDanmakuArchive(h.repo);
        final client = SessionTestClient()
          ..trusted = false
          ..missingSupplement = true
          ..posterHintUrl = 'https://example.invalid/poster.jpg';
        addTearDown(client.dispose);
        if (recovery) client.recovery = Completer();
        final pipeline = VelaDanmakuPipeline(
          sidecarClient: client,
          offlineArchive: archive,
          userDanmakuDir: h.root.path,
        );
        addTearDown(pipeline.dispose);
        const key = DanmakuBindingKey(mediaCanonicalId: 'series', episodeKey: 's01e03');
        const identity = MediaEpisodeIdentity(
          series: MediaIdentity(canonicalId: 'series', title: '莉可丽丝'),
          episodeKey: 's01e03', episodeIndex: 3, episodeNumber: 3,
        );
        final item = MediaItem(
          id: 'ep3', providerId: 'local', kind: MediaSourceKind.localFile,
          locator: '${h.root.path}/莉可丽丝 - 03.mkv', displayTitle: '莉可丽丝',
          episodeIdentity: identity,
        );
        final video = PlaybackState(status: PlaybackStatus.playing,
            currentUri: item.locator, duration: const Duration(minutes: 24));
        final toasts = <(String, VelaToastKind)>[];
        final posters = <String>[];
        final session = DanmakuSessionCoordinator(
          danmakuPipeline: pipeline,
          mediaProvider: ControlCenterFakeMediaProvider(),
          bindingCache: disk,
          autoLoad: DanmakuAutoLoadCoordinator(
            bindingCache: disk,
            budgets: DanmakuLoadBudgetConfig(sidecarReadyBudget: recovery
                ? const Duration(milliseconds: 150) : const Duration(seconds: 5)),
          ),
          persistToDisk: false,
          readSession: () => (generation: 1, item: item, identity: identity,
              playback: video, visible: true),
          readDisplayInfo: (_, _) => null,
          readInterpolatedPosition: () => Duration.zero,
          seekTo: (_) async {},
          onChanged: () {},
          rememberMatchedPoster: (_, url) => posters.add(url),
          publishToast: (text, {subtitle, kind = VelaToastKind.info}) =>
              toasts.add((text, kind)),
        );
        addTearDown(session.dispose);
        session.attach();
        session.onMediaOpening();
        session.loadForCurrent(item, 1);
        session.onPlaybackSample(video);
        if (recovery) {
          // The first readiness probe is still pending when recovery starts.
          await client.matching.future.timeout(const Duration(seconds: 3));
          expect(client.ensures, greaterThanOrEqualTo(2));
          client.recovery!.complete(client.result(103));
          client.coldStart.complete(true);
        }
        await streamFixtures.wait(() => pipeline.totalMergedCount == 14 && toasts.isNotEmpty);
        expect(toasts, [('弹幕加载成功 · 共 14 条', VelaToastKind.success)]);
        expect(posters, isEmpty);
        await streamFixtures.wait(() => disk.confirmed(key) != null);
        await disk.flush();
        final reloaded = DiskDanmakuBindingStore(repository: h.repo);
        await reloaded.load();
        expect(reloaded.confirmed(key)?.episodeId, recovery ? 103 : 101);
        expect(reloaded.confirmed(key)?.isManual, isFalse);
        expect(reloaded.seriesLength, 0);
        for (var i = 0; i < 100 && (await archive.list(key)).isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final entry = (await archive.list(key)).single;
        expect(entry.commentCount, 14);
        expect(await archive.read(entry), isNotEmpty);
        final refresh = await session.refreshCurrentDanmaku();
        expect(refresh.failed, isFalse);
        await disk.flush();
        await reloaded.reload();
        expect(reloaded.confirmed(key)?.episodeId, recovery ? 103 : 101);
        expect(reloaded.seriesLength, 0);
        final updated = (await archive.list(key)).single;
        expect(updated.commentCount, 20);
        expect(await archive.read(updated), isNotEmpty);
      });
    }
  });
}
