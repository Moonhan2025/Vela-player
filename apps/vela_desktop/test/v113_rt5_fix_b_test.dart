import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'v113_danmu_partial_trust_test.dart' show probe;

import 'v113_rt3_fix_b_test.dart' show Rt3MockSidecar, json, match, name, tv, film;

import 'v113_rt4_fix_b_test.dart' show binding, catalogue;

class _ColdSidecar extends Rt3MockSidecar {
  _ColdSidecar(int Function() seconds) : super(
    baseEndpoint: 'http://localhost', launcherPath: 'managed',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/search/anime')) {
        return json({'animes': [
          {'animeId': 1, 'animeTitle': tv, 'episodeCount': 1, 'typeDescription': 'TV动画'},
          {'animeId': 2, 'animeTitle': film, 'episodeCount': 1, 'typeDescription': '电影'},
        ]});
      }
      final id = int.tryParse(request.url.pathSegments.last) ?? 0;
      if (path.contains('/bangumi/')) {
        return json({'bangumi': {
          'typeDescription': id == 2 ? '电影' : 'TV动画',
          'episodes': [
            {'episodeId': id * 100 + 1, 'episodeNumber': 1,
              if (id == 2) 'durationMs': seconds() * 1000,
              'episodeTitle': id == 2 ? '正片' : '第1话 星海篇章'},
          ],
        }});
      }
      return json({'comments': [
        for (var i = 0; i < 360; i++)
          {'p': '${i * 8},1,16777215', 'm': 'row-$i'},
      ]});
    }),
  );

  late final _ready = Future<bool>.delayed(const Duration(milliseconds: 180), () => true);

  @override
  Future<bool> ensureSidecarAvailable() => _ready;
}

void main() {
  for (final (suffix, s, e) in [
    ('第 02 期 EP07', 2, 7), ('EP07 季节更替', null, 7),
    ('第三季 第1期 EP07', 3, 7), ('第三季 第1回v2 - END', 3, 1),
  ]) {
    test('P1-NEW-01 R4-P1-01 P1-R5-01 P2-R5-01 P1-11 $suffix', () {
      final result = MediaTitleSanitizer.parseFilename('星海旅人 $suffix.mkv');
      expect((result.seasonNumber, result.episodeNumber), (s, e));
      final wrapped = MediaTitleSanitizer.parseFilename('【字幕组】【星海旅人】 第三季 第1期 EP07.mkv');
      expect(wrapped.cleanSeriesTitle, name);
    });
  }
  for (final separator in ['·', '|', '/', '-', '—', ':', '：']) {
    test('P1-02 standalone WEB before $separator', () {
      expect(DanmuSearchTerms.detailEditionAgrees(tv, '',
          episodeTitle: '第3话 WEB$separator星海篇章', movie: false), isFalse);
      expect(DanmuSearchTerms.detailEditionAgrees(tv, '',
          episodeTitle: '第3话 Web of Stars$separator星海篇章', movie: false), isTrue);
    });
  }
  for (final ordinal in ['S01E03', '第1季 第3话', 'Episode #3', 'EP03v2']) {
    test('R5-P1-01 compound ordinal $ordinal', () {
      expect(DanmuSearchTerms.nonTvEpisode('$ordinal OVA 星海篇', season: 1), isTrue);
      expect(DanmuSearchTerms.nonTvEpisode('$ordinal A New Movie', season: 1), isFalse);
    });
  }
  for (final tag in ['英配版', 'BD版', 'Blu-ray', '法配版', '泰语版', '4K', 'HDR', '导演剪辑版']) {
    final row = '第3话 $tag · 星海篇章';
    test('P1-02 partial and ordinary $tag', () async {
      for (final partial in [true, false]) {
        expect((await match(catalogue(partial: partial, row: row)))?.trusted, isNot(true));
      }
    });
    for (final count in [178, 92]) {
      test('NEW-P1-03 $tag $count', () async {
        final hit = await match(catalogue(density: count, target: 2, row: row,
            shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
        expect(hit?.episodeId, 103);
        expect(await hit?.fetchSupplement?.call(), isNull);
      });
    }
    for (final id in [1, 99]) {
      test('R3-P1-01 automatic and relocation $tag $id', () async {
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name]), 3);
        expect(await catalogue(row: row).fetchEpisodeByBangumiId(sourceId: 'qa',
            bangumiId: id, episodeNumber: 3, bangumiTitle: tv, execution: run), isNull);
      });
    }
  }
  for (final type in ['テレビドラマ', 'TVDrama', '连续剧', '連續劇', '電視影集', '影集',
      'Drama', 'ドラマ', '特別編', 'OAV', 'OVA', 'SP', '真人', '総集編', 'Live Action']) {
    test('P1-07 movie $type', () async {
      expect(await match(catalogue(shows: [film], single: true, type: type), movie: true), isNull);
    });
    test('NEW-P1-01 serialized $type', () async {
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], mainEpisodeCount: 11), 1);
      expect(await catalogue(type: type).fetchEpisodeByBangumiId(sourceId: 'qa',
          bangumiId: 1, episodeNumber: 1, bangumiTitle: tv, execution: run), isNull);
    });
  }
  for (final text in ['A New Movie', '(一起去看电影吧！)', '【电影之夜】', '一起去看电影吧！',
      '【A New Movie】', '【星海篇章】', '电影之夜', 'SPARK', 'OVAtion']) {
    test('R4-P1-02 narrative $text', () async {
      final hit = await match(catalogue(row: '第3话 $text'));
      expect(hit?.episodeId, 103);
      expect(hit?.trusted, isTrue);
    });
  }
  for (final tag in ['OVA', 'OAV', 'SP', '总集篇', '總集篇', '総集編', '特別編',
      '特典', '番外篇', '預告', 'PV', 'CM']) {
    test('R5-P1-01 structural prefix $tag', () async {
      final row = '第3话 $tag 星海篇';
      expect(await match(catalogue(row: row)), isNull);
      expect(await match(catalogue(row: row, partial: true)), isNull);
      expect(await catalogue(row: row).fetchEpisodeByBangumiId(
          sourceId: 'qa', bangumiId: 99, episodeNumber: 3, bangumiTitle: tv), isNull);
      expect(DanmuSearchTerms.nonTvEpisode('EP03 $tag 星海篇', season: 1), isTrue);
    });
  }
  for (final style in ['Episode #@', 'Ep. #@', '第@话 1920x1080', '第@话 1080p x264 10bit CHS',
      '第@话 1920 × 1080 AV1 DTS JPSC', 'S01E@ HEVC VP9 OPUS BIG5', '第@话 简繁 双语 内嵌 ASS']) {
    test('P1-03 release-only $style', () async {
      String heading(int n) => style.replaceFirst('@', '$n');
      const exact = '别当欧尼酱了！(2023)【TV动画】from renren';
      final hit = await probe([exact, '别当欧尼酱了！(2022)【TV动画】from dandan'],
          title: '别当欧尼酱了！', year: 2023, headings: {1: heading, 2: heading});
      expect(hit?.bangumiTitle, exact);
      expect(DanmuSearchTerms.episodeBody(heading(1)), isEmpty);
      expect(DanmuSearchTerms.episodeBody('第1话 真寻与奇怪的早晨'), '真寻与奇怪的早晨');
    });
  }
  for (final tag in ['纯音乐', '无影像', '無影像', '純音訊', '画面なし', '上篇', '第一部分',
      '前編', '後巻', '第5章', 'Disc 7', 'Vol. 6', 'music_only', 'instrumental']) {
    test('P1-06 film $tag', () async {
      expect(await probe([film], title: name, type: '电影', film: ['PV', 'CM', '特典', '正片 · $tag'],
          seconds: 5400, episode: 1, context: DanmuSearchContext([name], year: 2022, isMovie: true)), isNull);
    });
    test('R4-P1-04 restoration $tag', () async {
      final client = catalogue();
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], isMovie: true), 1);
      final result = await client.fetchBinding(binding(client, film, '正片 · $tag'), execution: run);
      expect(result?.verifiedFeature, isFalse);
    });
  }

  test('R5-P1-02 corroboration alone never promotes', () async {
    final calls = <int>[];
    final hit = await probe([tv, '$name(2022)【TV动画】from animeko'], title: name,
        timeouts: ['youku'], counts: {1: 360, 2: 500}, duration: 720000, calls: calls);
    expect(calls, [103, 203]);
    expect(hit?.episodeId, 103);
    expect(hit, isA<VerifiedSeriesMatch>());
  });
  for (final failed in [['dandan', 'bahamut'], ['dandan'], ['bahamut'], ['youku']]) {
    test('P2-01 independent feeds $failed', () async {
      final hit = await probe([tv, '$name(2022)【TV动画】from bahamut'],
          title: name, timeouts: failed);
      expect(hit is VerifiedSeriesMatch, failed.contains('youku'));
    });
  }
  for (final year in [2001, 2019]) {
    test('R3-P1-02 relocation search year $year', () async {
      const title = '水果篮子';
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([title], year: 2019), 3);
      final result = await catalogue(shows: ['$title($year)【TV动画】from dandan'])
          .fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: 99, episodeNumber: 3,
              bangumiTitle: '$title【TV动画】from dandan', execution: run);
      expect(result?.episodeId, year == 2019 ? 103 : null);
    });
  }
  test('R5-P1-03 authoritative catalogue updates duration', () async {
    var seconds = 5400;
    final remote = _ColdSidecar(() => seconds);
    addTearDown(remote.dispose);
    for (seconds in [5400, 3000]) {
      final result = await remote.fetchEpisodeByBangumiId(
          sourceId: 'qa', bangumiId: 2, episodeNumber: 1, bangumiTitle: film);
      expect(result?.verifiedFeature, isTrue);
      final restored = await remote.fetchBinding(DanmakuEpisodeBinding(
          mediaCanonicalId: 'bangumi:8', episodeKey: 's01e01',
          episodeId: result!.episodeId, bangumiTitle: film, label: result.label,
          sidecarSessionId: remote.sidecarSessionId, catalogId: result.catalogId,
          serverUrl: result.serverUrl, serverLabel: result.serverLabel, updatedAt: DateTime.now()),
          execution: DanmuMatchRun());
      final duration = DanmuMatchService.featureDuration(restored!);
      expect(duration, seconds * 1000);
      expect(DanmuSearchService.featureDurationAgrees(duration, 5400), seconds == 5400);
    }
  });

  for (final variant in ['date', 'unique', 'episodeNumber', 'absoluteEpisodeNumber']) {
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
            if (short && n == count) variant: variant == 'episodeNumber' ? 14 : 26,
            if (n == 1) 'airDate': '2026-01-01',
            if (!short && (n == 3 || (variant == 'date' && n == 2))) 'airDate': '2026-01-08',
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

  for (final (movie, seconds, bound, cold) in [
    (false, 5400, true, false), (false, 5400, false, false),
    (true, 5400, false, false), (true, 3000, false, false),
    (false, 5400, false, true), (true, 5400, false, true),
    (true, 3000, false, true), (false, 2699, false, true),
  ]) {
    test('R3-P1-03 R4-P1-03 movie=$movie $seconds bound=$bound cold=$cold', () async {
      final remote = cold ? _ColdSidecar(() => 3000) :
          catalogue(shows: [tv, film], single: true, duration: 3000);
      if (cold) addTearDown(remote.dispose);
      final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
      addTearDown(pipeline.dispose);
      final cache = InMemoryDanmakuBindingCacheStore();
      if (bound) await cache.put(binding(remote, tv, '第1话'));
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
      if (!cold) coordinator.preloadStream(item, () => true);
      if (!cold && !bound) await remote.firstMatch.future.timeout(const Duration(seconds: 5));
      coordinator.onMediaOpening();
      if (!cold) coordinator.onPlaybackSample(video);
      coordinator.loadForCurrent(item, 3);
      if (cold) {
        final provisional = await remote.firstMatch.future.timeout(const Duration(seconds: 5));
        expect(provisional?.episodeId, movie ? 201 : 101);
        expect(remote.durations, [0]);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pipeline.lastMatchedEpisodeId, isNull);
        coordinator.onPlaybackSample(video, generation: 3);
      }
      final expected = seconds == 5400 ? null : movie ? 201 : 101;
      await streamFixtures.wait(() => pipeline.lastMatchedEpisodeId != null || missed);
      expect(pipeline.lastMatchedEpisodeId, expected);
      coordinator.onPlaybackSample(opening);
      final refresh = await coordinator.refreshCurrentDanmaku();
      expect(pipeline.lastMatchedEpisodeId, expected);
      expect(refresh.failed, expected == null);
      if (expected == null) expect(remote.durations.last, seconds);
    });
  }
}
