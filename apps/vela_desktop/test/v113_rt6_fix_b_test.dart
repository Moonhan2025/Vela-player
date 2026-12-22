import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'v113_danmu_partial_trust_test.dart' show probe;
import 'v113_rt3_fix_b_test.dart' show Rt3MockSidecar, json, match, name, tv, film;
import 'v113_rt4_fix_b_test.dart' show binding, catalogue;

class _ColdSidecar extends Rt3MockSidecar {
  _ColdSidecar(this.cold) : super(
    baseEndpoint: 'http://localhost', launcherPath: 'managed',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/search/anime')) {
        return json({'animes': [
          {'animeId': 2, 'animeTitle': film, 'episodeCount': 1, 'typeDescription': '电影'},
        ]});
      }
      final id = int.tryParse(request.url.pathSegments.last) ?? 0;
      if (path.contains('/bangumi/')) {
        return json({'bangumi': {
          'typeDescription': '电影',
          'episodes': [
            {'episodeId': id * 100 + 1, 'episodeNumber': 1,
              'durationMs': 3000000,
              'episodeTitle': '正片'},
          ],
        }});
      }
      return json({'comments': [
        for (var i = 0; i < 360; i++)
          {'p': '${i * 8},1,16777215', 'm': 'row-$i'},
      ]});
    }),
  );

  final bool cold;
  late final _ready = Future<bool>.delayed(const Duration(milliseconds: 180), () => true);

  @override
  Future<bool> ensureSidecarAvailable() => cold ? _ready : Future.value(true);
}

void main() {
  test('P1-02 combined tags retain each edition and compound language', () {
    expect(DanmuSearchTerms.editionQualifiers('【BD版/英配版】', episode: true),
        unorderedEquals(['bd', 'en']));
    expect(DanmuSearchTerms.editionQualifiers('【English Dub 1080p】', episode: true), {'en'});
    expect(DanmuSearchTerms.detailEditionAgrees('$name【英配版】', '',
        episodeTitle: '第3话 【英配版 1080P】星海篇章', movie: false), isTrue);
  });
  test('R5-P1-01 pure movie tags and independent special markers', () {
    for (final label in ['【Movie】', '【动画电影】', '【剧场版】', '星海 OAV',
        '星海 总集篇', '星海 總集篇', '星海 特別編', '星海 特典', '【番外/1080p】']) {
      expect(DanmuSearchTerms.nonTvEpisode('第3话 $label', season: 1), isTrue, reason: label);
    }
  });
  test('R6-P1-01 multiple explicit ordinals must agree', () {
    expect(DanmuSearchTerms.episodeEvidence('第 3 话 · Episode #4').conflict, isTrue);
    expect(DanmuSearchTerms.episodeEvidence('第 3 话 · Episode No. 3'),
        (number: 3, conflict: false));
  });
  test('P1-02 compound disc and subtitle tokens keep their distinct meanings', () {
    expect(DanmuSearchTerms.editionQualifiers('【Blu-ray 1080p】', episode: true), {'bd'});
    expect(DanmuSearchTerms.editionQualifiers('第3话 双语字幕', episode: true), isEmpty);
    expect(DanmuSearchTerms.editionQualifiers('第3话 中日双语', episode: true), isEmpty);
    expect(DanmuSearchTerms.editionQualifiers('第3话 双语', episode: true), {'dual'});
  });
  for (final row in [
    '第3话 【英配版 1080P】星海篇章', '第3话 【BD版/英配版】星海篇章',
    '第3话 [WEB|1080p] 星海篇', '第3话 （国语版、1080P）星海篇',
    '第3话 【OVA 1】星海篇', '第3话 星海篇章 OVA', '第3话 (SP_1) 星海篇',
    '第3话 星海篇章 OAD 2', '第3话 星海篇章 総集編', '第3话 【特典-01】',
    'Episode #4', 'Episode No. 4', 'Ep. No.4', 'EP-04', 'Episode: 4',
    '03-04', '03~04', 'EP03-04', '第3-4话',
  ]) {
    test('P1-02 R5-P1-01 R6-P1-01 partial + full $row', () async {
      for (final partial in [true, false]) {
        expect(await match(catalogue(partial: partial, row: row)), isNull);
      }
    });
    test('R3-P1-01 direct + relocation $row', () async {
      for (final id in [1, 99]) {
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name]), 3);
        expect(await catalogue(row: row).fetchEpisodeByBangumiId(sourceId: 'qa',
            bangumiId: id, episodeNumber: 3, bangumiTitle: tv, execution: run), isNull);
      }
    });
    for (final count in [178, 92]) {
      test('NEW-P1-03 promotion + supplement $count $row', () async {
        final hit = await match(catalogue(density: count, target: 2, row: row,
            shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
        expect(hit?.episodeId, 103);
        expect(await hit?.fetchSupplement?.call(), isNull);
      });
    }
  }
  for (final row in ['第3话 A New Movie', '第3话 【电影之夜】', '第3话 (一起去看电影吧！)',
      '第3话 【A New Movie】', 'Episode #3', 'Episode No. 3', 'EP-03', '第3话 OVAtion']) {
    test('R4-P1-02 narrative + correct ordinal $row', () async {
      for (final partial in [true, false]) {
        final hit = await match(catalogue(row: row, partial: partial));
        expect(hit?.episodeId, 103);
        expect(hit?.trusted, isTrue);
        expect(hit is VerifiedSeriesMatch, !partial);
      }
    });
  }
  for (final style in ['EP-0@', 'EP_0@', 'EP: @', 'Episode: @', 'Episode - @',
      for (final sub in ['中文字幕', '简中字幕', '繁中字幕', '双语字幕', '简繁字幕', '中日双语',
          '简中', '繁中', '中字', '双字', '内封', '外挂字幕', '生肉', '熟肉', '无字'])
        '第@话 1080p $sub']) {
    test('P1-03 release only $style', () async {
      String heading(int n) => style.replaceFirst('@', '$n');
      const exact = '别当欧尼酱了！(2023)【TV动画】from renren';
      final hit = await probe([exact, '别当欧尼酱了！(2022)【TV动画】from dandan'],
          title: '别当欧尼酱了！', year: 2023, headings: {1: heading, 2: heading});
      expect(hit?.bangumiTitle, exact);
      expect(DanmuSearchTerms.episodeBody(heading(1)), isEmpty);
      expect(DanmuSearchTerms.episodeEvidence(heading(1)).number, 1);
      expect(DanmuSearchTerms.episodeBody('EP-01 生日 中文字幕'), '生日');
    });
  }
  for (final (title, row) in [
    ('音乐', '音乐'), ('音乐之声', '音乐之声'), ('音樂', '音樂'),
    ('星海音乐会', '正片 · 星海音乐会'), (name, '正片'), (name, '正片 (2024/05/01)'),
    (name, '正片 (10/12)'),
  ]) {
    test('R6-P1-02 complete movie $row', () async {
      final hit = await probe(['$title(2022)【电影】from dandan'], title: title,
          type: '电影', film: ['PV', 'CM', '特典', row], seconds: 5400, episode: 1,
          context: DanmuSearchContext([title], year: 2022, isMovie: true));
      expect(hit?.episodeId, 104);
      expect(hit?.trusted, isTrue);
    });
  }
  for (final tag in ['纯音乐', '純音樂', '仅音乐', '僅音樂', '背景音乐', '原聲音樂', '音乐版',
      '純音訊', '画面なし', '副音声', '音声解説', '音轨', '无视频', '无画面', '无影像',
      '片头曲', '片尾曲', '主题曲', '1/2', '2/2', '第 01 部分', '第 09 巻']) {
    test('R4-P1-04 audio and split film $tag', () async {
      final client = catalogue();
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], isMovie: true), 1);
      final result = await client.fetchBinding(binding(client, film, '正片 · $tag'), execution: run);
      expect(result?.verifiedFeature, isFalse);
      expect(await probe([film], title: name, type: '电影', film: ['PV', '正片 · $tag'],
          seconds: 5400, episode: 1, context: DanmuSearchContext([name], year: 2022, isMovie: true)), isNull);
    });
  }

  for (final variant in ['duplicate', 'padded', 'unique', 'episodeNumber', 'absoluteEpisodeNumber']) {
    test('P1-10 NEW-P1-04 initial and cached $variant', () async {
      final short = variant.endsWith('Number');
      final count = short ? 13 : 3;
      var requests = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.url.path == '/v0/subjects/1') {
          return json({'id': 1, 'infobox': [
            {'key': 'MyAnimeList', 'value': 'https://myanimelist.net/anime/290'},
          ]});
        }
        requests++;
        return json({'mappings': {'mal_id': 290}, 'episodes': {
          for (var n = 1; n <= count; n++) '$n': {
            if (short || n != 2) 'image': 'https://images.example/$n',
            'seasonNumber': 2,
            if (short && n == count) variant: variant == 'episodeNumber' ? 12 : 24,
            if (variant == 'duplicate' && n <= 2) 'episodeNumber': 1,
            if (variant == 'padded' && n == 2) 'episodeNumber': '02',
            if (n == 1) 'airDate': '2026-01-01',
            if (!short && (n == 3 || (variant != 'unique' && n == 2))) 'airDate': '2026-01-08',
          },
        }});
      }));
      addTearDown(client.close);
      await client.fetchSubjectDetail(1);
      final alignment = EpisodeAlignment(isCatalogComplete: true, targetSeasonNumber: 2,
          catalog: [for (var n = 1; n <= count; n++) (externalEpisodeId: n, rawSort: n + 12, kind: 0)]);
      for (var i = 0; i < 2; i++) {
        final rows = await client.fetchEpisodeStills(1, seasonNumber: 2, episodeCount: count,
            catalogComplete: true, airDates: EpisodeStillTargets({
              for (var n = 1; n <= count; n++) n: n == 1 ? DateTime.utc(2026) :
                  !short && n == 2 ? DateTime.utc(2026, 1, 8) : null,
            }, alignment));
        expect(rows.keys, variant == 'unique' ? [1, 2] : [1]);
      }
      expect(requests, 1);
    });
  }

  for (final (movie, seconds, cold) in [
    (false, 3000, false), (false, 3000, true),
    (false, 5400, true), (true, 3000, true),
  ]) {
    test('R6-P1-03 movie=$movie seconds=$seconds cold=$cold', () async {
      final remote = _ColdSidecar(cold);
      addTearDown(remote.dispose);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      final cache = InMemoryDanmakuBindingCacheStore();
      final identity = MediaEpisodeIdentity(episodeKey: 's01e01', episodeIndex: 1,
          episodeNumber: 1, series: const MediaIdentity(canonicalId: 'bangumi:8', title: name, bangumiId: 8));
      final item = MediaItem(id: 'bangumi:8', providerId: 'stream-rule:queue',
          kind: MediaSourceKind.communityExtension, displayTitle: name, locator: 'vela-stream://work/1',
          episodeIdentity: identity, metadata: {'originalTitle': name, 'year': '2022',
            'mainEpisodeCount': '1', 'isMovie': '$movie', 'singleFeature': 'true', 'catalogComplete': 'true'});
      final video = PlaybackState(status: PlaybackStatus.playing,
          currentUri: item.locator, duration: Duration(seconds: seconds));
      final opening = PlaybackState(status: PlaybackStatus.playing, currentUri: item.locator);
      var missed = false;
      final coordinator = DanmakuSessionCoordinator(danmakuPipeline: pipeline,
          autoLoad: cold ? DanmakuAutoLoadCoordinator(bindingCache: cache,
              budgets: const DanmakuLoadBudgetConfig(sidecarReadyBudget: Duration(milliseconds: 80),
                  totalRemoteBudget: Duration(seconds: 2))) : null,
          mediaProvider: ControlCenterFakeMediaProvider(), bindingCache: cache, persistToDisk: false,
          readSession: () => (generation: 3, item: item, identity: identity, playback: opening, visible: true),
          readDisplayInfo: (_, _) => null, readInterpolatedPosition: () => Duration.zero, seekTo: (_) async {},
          publishToast: (title, {subtitle, Object? kind}) {
            if (title == '未自动匹配到弹幕') missed = true;
          }, onChanged: () {});
      addTearDown(coordinator.dispose);
      coordinator.attach();
      coordinator.onMediaOpening();
      coordinator.loadForCurrent(item, 3);
      final provisional = await remote.firstMatch.future.timeout(const Duration(seconds: 5));
      expect(provisional?.episodeId, movie ? 201 : null);
      expect(remote.durations, [0]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(pipeline.lastMatchedEpisodeId, isNull);
      coordinator.onPlaybackSample(video, generation: 3);
      final expected = seconds == 5400 ? null : 201;
      await streamFixtures.wait(() => pipeline.lastMatchedEpisodeId != null || missed);
      expect(remote.durations, movie ? [0] : [0, seconds]);
      expect(pipeline.lastMatchedEpisodeId, expected);
      expect(missed, expected == null);
      coordinator.onPlaybackSample(opening);
      final refresh = await coordinator.refreshCurrentDanmaku();
      expect(pipeline.lastMatchedEpisodeId, expected);
      expect(refresh.failed, expected == null);
    });
  }
}
