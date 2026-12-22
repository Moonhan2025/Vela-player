import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/playback_session.dart' show buildStreamRecentChapters;
import 'package:vela_desktop/src/app/stream_session_binding.dart' show encodeStreamRecentLocator;
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart' show RecentWatchEntry;
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'v113_danmu_partial_trust_test.dart' show probe;

const name = '星海旅人';
const tv = '$name(2022)【TV动画】from dandan';
const film = '$name(2022)【电影】from dandan';

http.Response json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);

class Rt3MockSidecar extends DanmuApiSidecarClient {
  Rt3MockSidecar({required super.baseEndpoint, super.launcherPath,
      super.parentEnvironmentOverride, super.httpClient});

  final firstMatch = Completer<DanmuMatchFetchResult?>();
  final durations = <int>[];

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context, DanmuMatchRun? execution, required String sourceId,
    required String fileName, String? fileHash16Mb, int fileSizeBytes = 0,
    int videoDurationSeconds = 0, String? fallbackTitle, int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber, List<String> extraTitles = const [], Duration? deadlineOverride,
  }) async {
    durations.add(videoDurationSeconds);
    final result = await super.matchAndFetch(context: context, execution: execution,
        sourceId: sourceId, fileName: fileName, fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes, videoDurationSeconds: videoDurationSeconds,
        fallbackTitle: fallbackTitle, fallbackEpisodeNumber: fallbackEpisodeNumber,
        fallbackSeasonNumber: fallbackSeasonNumber, extraTitles: extraTitles,
        deadlineOverride: deadlineOverride);
    if (!firstMatch.isCompleted) firstMatch.complete(result);
    return result;
  }

  @override
  Future<bool> ensureSidecarAvailable() async => true;
}

Rt3MockSidecar sidecar({
  List<String> shows = const [tv],
  Map<int, String> details = const {},
  Map<int, String> types = const {},
  bool partial = false,
  int? density,
  bool single = false,
}) {
  final client = Rt3MockSidecar(
    baseEndpoint: 'http://localhost', launcherPath: 'managed',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((r) async {
      final path = r.url.path;
      if (path.endsWith('/search/anime')) {
        return json({
          if (partial) ...{'partial': true, 'timedOutSources': ['youku']},
          'animes': [
            for (final (i, show) in shows.indexed)
              {'animeId': i+1, 'animeTitle': show, 'episodeCount': single ? 1 : 3,
                'typeDescription': show == film ? '电影' : 'TV动画'},
          ],
        });
      }
      final id = int.tryParse(r.url.pathSegments.last) ?? 0;
      if (path.contains('/bangumi/')) {
        if (id == 99) return http.Response('', 500);
        return json({'bangumi': {
          'animeTitle': ?details[id], 'typeDescription': ?types[id],
          'episodes': [
            for (var n = 1; n <= (single ? 1 : 3); n++)
              {'episodeId': id*100+n, 'episodeNumber': n,
                'episodeTitle': shows[id-1] == film ? '正片' : '第$n话 星海篇章$n'},
          ],
        }});
      }
      final count = density == null ? 360 : id < 200 ? 60 : density;
      return json({'comments': [
        for (var n = 0; n < count; n++)
          {'p': '${n * 1440 ~/ count},1,16777215', 'm': '$id-line-$n'},
      ]});
    }),
  );
  addTearDown(client.dispose);
  return client;
}

Future<DanmuMatchFetchResult?> match(DanmuApiSidecarClient client, {bool movie = false}) =>
    client.matchAndFetch(sourceId: 'danmu_api', fileName: name,
        fallbackTitle: name, fallbackEpisodeNumber: movie ? 1 : 3,
        videoDurationSeconds: movie ? 5400 : 1440,
        context: DanmuSearchContext([name], year: 2022, isMovie: movie));

void main() {
  for (final group in [
    ['WEB', 'WebRip', 'WEB-DL', '网络版', '網路版', '网络放送'],
    ['BD', 'Blu-ray', '藍光版', '蓝光'],
    ['国语', '國語', '中配', 'Chinese Dub'],
    ['English Dub', '英配版', '英語配音', '英语', '英文'],
    ['導演剪輯', '导演剪辑版'], ['重制版', '重製版'],
  ]) {
    test('P1-02 equivalent qualifiers ${group.first}', () {
      for (final tag in group) {
        expect(DanmuSearchTerms.sameQualifiers('$name【${group.first}】', '$name($tag)'), isTrue,
            reason: tag);
      }
    });
  }
  test('P1-02 bracket residue', () {
    for (final tag in ['[再収録]', '（配信限定）', '【TV动画 独家】', '(WEB + 新音源)']) {
      expect(DanmuSearchTerms.detailEditionAgrees(tv, '$name$tag'), isFalse, reason: tag);
    }
    expect(DanmuSearchTerms.sameQualifiers(name, '【$name】(2022)【番劇】from dandan'), isTrue);
  });
  test('R3-P2-01 remembered feature without title marker', () async {
    const raw = '$name(2022) from dandan';
    final client = sidecar(shows: [raw], single: true, types: {1: '映画'});
    final result = (await client.fetchEpisodeByBangumiId(
        sourceId: 'qa', bangumiId: 1, episodeNumber: 1, bangumiTitle: raw))!;
    expect(result.verifiedFeature, isTrue);
    final restored = await client.fetchBinding(DanmakuEpisodeBinding(
        mediaCanonicalId: 'b', episodeKey: '1', episodeId: result.episodeId,
        bangumiTitle: raw, label: result.label, catalogId: result.catalogId,
        providerEpisodeNumber: 1, sidecarSessionId: result.sidecarSessionId,
        serverUrl: result.serverUrl, serverLabel: 'fixture', updatedAt: DateTime.now()),
        execution: DanmuMatchRun());
    expect(restored?.verifiedFeature, isTrue);
  });
  for (final tag in ['WEB', '英配版', '網路版', 'English Dub', '会场限定母带']) {
    test('P1-02 partial $tag', () async {
      final hit = await match(sidecar(partial: true, details: {1: '$name(2022)【$tag】from dandan'}));
      expect(hit?.trusted, isNot(true));
    });
    for (final count in [178, 92]) {
      test('NEW-P1-03 density $tag $count', () async {
        final hit = await match(sidecar(density: count, shows: const [
          '$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko',
        ], details: {2: '$name(2022)【$tag】from animeko'}));
        expect(hit?.episodeId, 103);
        expect(await hit?.fetchSupplement?.call(), isNull);
      });
    }
  }
  for (final tag in ['【WEB】', '英語配音', 'TV动画【限定版】']) {
    test('P1-02 detail type $tag', () async {
      expect((await match(sidecar(partial: true, types: {1: tag})))?.trusted, isNot(true));
    });
  }
  for (final tag in ['电视动画', '電視動畫', 'テレビアニメ', 'Anime Series']) {
    test('P1-02 compatible TV $tag', () async {
      final raw = '$name(2022)【$tag】from dandan';
      expect((await match(sidecar(shows: [raw], partial: true)))?.trusted, isTrue);
    });
  }
  test('P1-02 partial compatible', () async {
    expect((await match(sidecar(partial: true, details: {1: tv})))?.trusted, isTrue);
  });
  for (final tag in ['电视动画', '電視動畫', 'テレビアニメ', 'TV Series', '動畫劇集']) {
    test('P1-07 film rejects $tag', () async {
      for (final typeOnly in [false, true]) {
        expect(await match(sidecar(shows: [film], single: true,
            details: {if (!typeOnly) 1: '$name(2022)【$tag】from dandan'},
            types: {if (typeOnly) 1: tag}), movie: true), isNull);
      }
    });
  }
  for (final tag in ['动画电影', 'OVA', 'SP', '真人', 'Live Action', 'TV Series', 'ONA']) {
    test('NEW-P1-01 automatic series $tag', () async {
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], mainEpisodeCount: 11), 1);
      final hit = await sidecar(types: {1: tag}).fetchEpisodeByBangumiId(
          sourceId: 'qa', bangumiId: 1, episodeNumber: 1, bangumiTitle: tv, execution: run);
      expect(hit?.trusted == true, ['TV Series', 'ONA'].contains(tag));
    });
  }
  for (final tag in ['', 'BD版', '国语版', '无修版', '【WEB-DL】', '【新录音】']) {
    test('R3-P1-01 relocation $tag', () async {
      final hit = await sidecar(shows: [tv.replaceFirst(name, '$name $tag')])
          .fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: 99, episodeNumber: 3, bangumiTitle: tv);
      expect(hit?.episodeId, tag.isEmpty ? 103 : null);
    });
  }
  for (final style in ['第一季 第#话', 'Season 1 Episode #', 'S01E0#v2', 'Cour 1 EP.# Ver.3 END']) {
    test('P1-03 winter $style', () async {
      String label(int n) => style.replaceFirst('#', '$n');
      const exact = '$name(2023)【TV动画】from renren';
      final hit = await probe([exact, tv], title: name, year: 2023, headings: {1: label, 2: label});
      expect(hit?.bangumiTitle, exact);
      expect(DanmuSearchTerms.episodeBody(label(1)), isEmpty);
      expect(DanmuSearchTerms.episodeBody('第1话 真寻与奇怪的早晨'), '真寻与奇怪的早晨');
    });
  }
  for (final tag in ['只有音频无画面', 'AudioOnly', '廣播劇', 'OST', 'Voice_Only', '無畫面',
      'ドラマCD', 'No-Video', '音频版', '评论音轨', 'Soundtrack']) {
    test('P1-06 feature veto $tag', () async {
      expect(await probe([film], title: name, type: '电影', film: ['PV', 'CM', '特典', '正片 · $tag'],
          seconds: 5400, episode: 1, context: DanmuSearchContext([name], year: 2022, isMovie: true)), isNull);
    });
  }
  test('R3-P1-02 winter year present only in detail', () async {
    final hit = await match(sidecar(shows: [
      '$name(2022)【TV动画】from renren', '$name【TV动画】from dandan',
    ], details: {2: '$name(2021)【TV动画】from dandan'}));
    expect(hit?.episodeId, 203);
    expect(hit?.trusted, isTrue);
    expect(hit, isNot(isA<VerifiedSeriesMatch>()));
  });
  test('R3-P1-02 bracket year', () async {
    final hit = await match(sidecar(shows: ['$name【TV动画】from dandan'],
        details: {1: '$name【2001】【TV动画】from dandan'}));
    expect(hit?.trusted, isNot(true));
  });
  for (final year in [2001, 2022]) {
    test('R3-P1-02 detail year $year', () async {
      final hit = await match(sidecar(shows: ['$name【TV动画】from dandan'],
          details: {1: '$name($year)【TV动画】from dandan'}));
      expect(hit?.trusted == true, year == 2022);
      expect(hit is VerifiedSeriesMatch, year == 2022);
    });
  }
  test('P2-01 limited peer', () async {
    final run = DanmuMatchRun();
    final hit = await probe([tv, '$name(2022)【TV动画】from animeko'],
        title: name, run: run, counts: {1: 60, 2: -429});
    expect(run.rateLimited, isTrue);
    expect(hit?.episodeId, 103);
    expect(hit, isNot(isA<VerifiedSeriesMatch>()));
  });
  for (final label in ['正片', '预告', '第1话', '未验证条目']) {
    test('R3-P2-01 same session $label', () async {
      final client = sidecar();
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], isMovie: true), 1);
      final title = label == '第1话' ? tv : film;
      final result = await client.fetchBinding(DanmakuEpisodeBinding(
          mediaCanonicalId: 'b', episodeKey: '1', episodeId: 101, bangumiTitle: title,
          label: '$title · $label', providerEpisodeNumber: 1, sidecarSessionId: client.sidecarSessionId,
          serverUrl: 'http://localhost', serverLabel: 'fixture', updatedAt: DateTime.now()),
          execution: run);
      expect(result?.verifiedFeature, label == '正片');
    });
  }
  for (final short in [false, true]) {
    test(short ? 'NEW-P1-04 padded short directory' : 'P1-10 absolute divergence', () async {
      final count = short ? 13 : 3;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.url.path == '/v0/subjects/1') {
          return json({'id': 1, 'infobox': [
            {'key':'MyAnimeList', 'value':'https://myanimelist.net/anime/290'},
          ]});
        }
        return json({'mappings': {'mal_id':290}, 'episodes': {
          for (var n = 1; n <= count; n++) '$n': {
            if (!short || n != count) 'image': 'https://images.example/$n',
            'seasonNumber': short && n == count ? 3 : 2,
            if (!short && n <= 2) 'absoluteEpisodeNumber': n == 1 ? 13 : 15,
            if (n == 1) 'airDate': '2026-01-01',
          },
        }});
      }));
      await client.fetchSubjectDetail(1);
      final alignment = EpisodeAlignment(isCatalogComplete: true, targetSeasonNumber: 2,
          catalog: [for (var n=1; n<=count; n++) (externalEpisodeId:n, rawSort:n+12, kind:0)]);
      final rows = await client.fetchEpisodeStills(1, seasonNumber: 2, episodeCount: count,
          catalogComplete: true, airDates: EpisodeStillTargets({
            for (var n = 1; n <= count; n++) n: n == 1 ? DateTime.utc(2026) : null,
          }, alignment));
      expect(rows.keys, [1]);
    });
  }
  for (final failed in [true, false]) {
    test(failed ? 'P1-05 failed refresh total' : 'NEW-P1-02 confirmed year', () async {
      final h = await streamFixtures.start();
      addTearDown(h.close);
      final local = StreamLocalBinding.repository(h.repo);
      const old = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 1);
      const fresh = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 11);
      final saved = StreamEpisodeCatalog([
        BangumiEpisodeEntry(externalId: 801, type: 0, rawSort: 1,
            displayNumber: '1', order: 1, title: '第1集'),
      ], subject: old, year: '2019', complete: true, season: 1);
      await local.localChaptersLoader(old, saved, null);
      final client = HttpBangumiSearchClient(client: MockClient((r) async =>
          failed ? http.Response('', 500) : json({'total': 1, 'data': [
            {'id': 801, 'subject_id': 8, 'type': 0, 'sort': 1, 'name': '第1集'},
          ]})));
      final model = await loadStreamWorkDetail(store: BangumiDiscoveryStore(client: client),
          subject: fresh, previousCatalog: saved, localChaptersLoader: local.localChaptersLoader,
          subjectDetail: BangumiSubjectDetail(subjectId: 8, name: name, date: '2001-01-01'));
      final cached = local.cachedCatalog(8)!;
      if (failed) expect(cached.subject?.episodeCount, 11);
      expect(cached.year, '2019');
      expect(cached.single.externalId, 801);
      expect(model.allChapters.single.year, '2001');
      final key = LogicalEpisodeKey('bangumi:8', 'bangumi:8:ep:801');
      final recent = RecentWatchEntry(locator: encodeStreamRecentLocator(key),
          displayTitle: name, episodeKey: key.episodeKey, episodeNumber: 1,
          lastPosition: Duration.zero, duration: const Duration(minutes: 90),
          lastOpenedAt: DateTime.utc(2026));
      final chapter = buildStreamRecentChapters([recent], recent, key,
          catalog: BangumiEpisodeCatalog(subjectId: 8, status: BangumiFetchStatus.complete,
              issue: null, episodes: cached)).single;
      expect(chapter.subjectEpisodeCount, 11);
      expect(chapter.query.singleFeature, isFalse);
      expect(chapter.year, '2019');
      await local.localChaptersLoader(fresh, StreamEpisodeCatalog(saved,
          subject: fresh, year: '2001', complete: true, season: 1), null);
      expect(local.cachedCatalog(8)?.year, '2019');
    });
  }
  test('P1-05 empty and partial local refresh preserve rows and higher total', () async {
    final h = await streamFixtures.start();
    addTearDown(h.close);
    final local = StreamLocalBinding.repository(h.repo);
    const old = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 1);
    const fresh = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 11);
    final saved = StreamEpisodeCatalog([
      BangumiEpisodeEntry(externalId: 801, type: 0, rawSort: 1,
          displayNumber: '1', order: 1, title: '第1集'),
    ], subject: old, year: '2019', complete: true, season: 1);
    await local.localChaptersLoader(old, saved, null);
    await local.localChaptersLoader(fresh, const [], null);
    expect(local.cachedCatalog(8)?.subject?.episodeCount, 11);
    await local.localChaptersLoader(old, StreamEpisodeCatalog(saved,
        subject: old, year: '2001', season: null), null);
    expect(local.cachedCatalog(8)?.single.externalId, 801);
    expect(local.cachedCatalog(8)?.subject?.episodeCount, 11);
    expect(local.cachedCatalog(8)?.year, '2019');
    expect(local.targetSeason(8), 1);
  });
  for (final (label, manual, preload) in [
    ('正片', false, false), ('正片', false, true),
    ('预告', false, false), ('预告', false, true), ('预告', true, false),
  ]) {
    test('R3-P2-01 coordinator $label manual=$manual preload=$preload', () async {
      final remote = sidecar(shows: [tv, film], single: true);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      final cache = InMemoryDanmakuBindingCacheStore();
      const raw = '$name(2022) from dandan';
      await cache.put(DanmakuEpisodeBinding(
          mediaCanonicalId: 'bangumi:8', episodeKey: 's01e01', episodeId: 301,
          bangumiTitle: raw, label: '$raw · $label', providerEpisodeNumber: 1,
          sidecarSessionId: remote.sidecarSessionId, isManual: manual,
          serverUrl: 'http://localhost', serverLabel: 'fixture', updatedAt: DateTime.now()));
      final identity = MediaEpisodeIdentity(episodeKey: 's01e01', episodeIndex: 1,
          episodeNumber: 1, series: const MediaIdentity(canonicalId: 'bangumi:8', title: name, bangumiId: 8));
      final item = MediaItem(id: 'bangumi:8', providerId: 'stream-rule:queue',
          kind: MediaSourceKind.communityExtension, displayTitle: name, locator: 'vela-stream://work/1',
          episodeIdentity: identity, metadata: const {'originalTitle': name, 'year': '2022',
            'mainEpisodeCount': '1', 'isMovie': 'true', 'catalogComplete': 'true'});
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri: item.locator, duration: const Duration(seconds: 5400));
      final coordinator = DanmakuSessionCoordinator(danmakuPipeline: pipeline,
          mediaProvider: ControlCenterFakeMediaProvider(), bindingCache: cache, persistToDisk: false,
          readSession: () => (generation: 3, item: item, identity: identity, playback: video, visible: true),
          readDisplayInfo: (_, _) => null, readInterpolatedPosition: () => Duration.zero, seekTo: (_) async {},
          publishToast: (_, {subtitle, Object? kind}) {}, onChanged: () {});
      addTearDown(coordinator.dispose);
      coordinator.attach();
      if (preload) coordinator.preloadStream(item, () => true);
      coordinator.onMediaOpening();
      coordinator.loadForCurrent(item, 3);
      await streamFixtures.wait(() => pipeline.lastMatchedEpisodeId != null);
      final reuse = manual || label == '正片';
      expect(pipeline.lastMatchedEpisodeId, reuse ? 301 : 201);
      expect(remote.durations, [if (!reuse) 5400]);
    });
  }
  for (final (seconds, delayed, conflict) in [
    for (final seconds in [2699, 2700, 5400]) (seconds, false, false),
    (2699, true, false), (2700, true, false), (2699, false, true),
  ]) {
    final scenario = conflict ? 'NEW-P1-02 conflict prevents series write'
        : 'R3-P1-03 preload $seconds${delayed ? " late sample" : ""}';
    test(scenario, () async {
      final h = await streamFixtures.start();
      addTearDown(h.close);
      final disk = DiskDanmakuBindingStore(repository: h.repo);
      await disk.load();
      final remote = sidecar(shows: [tv, film], single: true);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      final identity = MediaEpisodeIdentity(episodeKey: 's01e01', episodeIndex: 1,
          episodeNumber: 1, series: const MediaIdentity(canonicalId: 'bangumi:8', title: name, bangumiId: 8));
      final item = MediaItem(id:'bangumi:8', providerId:'stream-rule:queue',
        kind:MediaSourceKind.communityExtension, displayTitle:name, locator:'vela-stream://work/1',
        episodeIdentity: identity, metadata: const {'originalTitle':name,'year':'2022',
          'seasonNumber':'1','seasonEpisodeNumber':'1','absoluteEpisodeNumber':'1',
          'mainEpisodeCount':'1','singleFeature':'true','catalogComplete':'true'});
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri:item.locator, duration:Duration(seconds: seconds));
      final opening = PlaybackState(status: PlaybackStatus.playing,
          currentUri: item.locator, duration: Duration.zero);
      final coordinator = DanmakuSessionCoordinator(danmakuPipeline:pipeline,
        mediaProvider:ControlCenterFakeMediaProvider(),bindingCache:disk,persistToDisk:false,
        cachedSubjectYear: (id) => id == 8 ? (conflict ? 2019 : 2022) : null,
        readSession:()=> (generation:3,item:item,identity:identity,playback:delayed ? opening : video,visible:true),
        readDisplayInfo:(_,_)=>null,readInterpolatedPosition:()=>Duration.zero,seekTo:(_) async {},
        publishToast:(_,{subtitle,Object? kind}){},onChanged:(){});
      addTearDown(coordinator.dispose);
      coordinator.attach();
      coordinator.preloadStream(item, () => true);
      final first = await remote.firstMatch.future.timeout(const Duration(seconds: 5));
      expect(first, isA<VerifiedSeriesMatch>());
      expect(first?.episodeId, 101);
      expect(first?.promotion, isNull);
      coordinator.onMediaOpening();
      if (!delayed) coordinator.onPlaybackSample(video);
      coordinator.loadForCurrent(item,3);
      if (delayed) {
        await streamFixtures.wait(() => coordinator.firstScreenRemoteRequestCount > 0);
        coordinator.onPlaybackSample(video, generation: 2);
        expect(disk.length, 0);
        expect(disk.seriesLength, 0);
        coordinator.onPlaybackSample(video, generation: 3);
      }
      await streamFixtures.wait(() => disk.length == 1);
      await disk.flush();
      expect(disk.confirmed(const DanmakuBindingKey(
          mediaCanonicalId:'bangumi:8', episodeKey:'s01e01'))?.episodeId, seconds >= 2700 ? 201 : 101);
      expect(remote.durations, [0, if (seconds >= 2700) seconds]);
      if (seconds >= 2700) expect(disk.seriesLength, 0);
      if (seconds == 2699) expect(disk.seriesLength, conflict ? 0 : 1);
    });
  }
}
