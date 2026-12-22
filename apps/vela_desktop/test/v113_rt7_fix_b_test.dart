import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';

import 'v113_danmu_partial_trust_test.dart' show probe;
import 'v113_rt3_fix_b_test.dart' show film, json, match, name, tv;
import 'v113_rt4_fix_b_test.dart' show binding, catalogue;

void main() {
  for (final row in [
    for (final tag in ['英配版+1080P', 'BD版:1080P', '英配版&国语', '特典01', '总集篇01',
        '剧场版 1080P', '總集篇02', '番外篇03', '特別編01', '劇場版01', 'OVA02'])
      '第3话 【$tag】星海篇章',
    '[03-04] 星海篇章', '【03-04】星海篇章', '(03-04)', '第3话 （03-04）',
  ]) {
    test('P1-02 R5/R6-P1-01 partial and season $row', () async {
      for (final partial in [true, false]) {
        expect(await match(catalogue(row: row, partial: partial)), isNull);
      }
    });
    test('R3-P1-01 relocation $row', () async {
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name]), 3);
      expect(await catalogue(row: row).fetchEpisodeByBangumiId(sourceId: 'qa',
          bangumiId: 99, episodeNumber: 3, bangumiTitle: tv, execution: run), isNull);
    });
    for (final count in [178, 92]) {
      test('NEW-P1-03 promotion/supplement $count $row', () async {
        final hit = await match(catalogue(density: count, target: 2, row: row,
            shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
        expect(hit?.episodeId, 103);
        expect(await hit?.fetchSupplement?.call(), isNull);
      });
    }
  }
  test('P1-02 metadata separators', () {
    for (final separator in ' /|·-_,，、+:：;；&'.split('')) {
      expect(DanmuSearchTerms.editionQualifiers('【英配版${separator}1080p】', episode: true),
          contains('en'), reason: separator);
    }
  });
  for (final row in ['第3话 A New Movie', '第3话 【电影之夜】', '第3话 (一起去看电影吧！)']) {
    test('R5-P1-01 ordinary prose $row', () async {
      for (final partial in [true, false]) {
        final hit = await match(catalogue(row: row, partial: partial));
        expect(hit?.episodeId, 103);
        expect(hit?.trusted, isTrue);
        expect(hit is VerifiedSeriesMatch, !partial);
      }
    });
  }
  for (final sub in ['中日双语字幕', '简体字幕', '内嵌字幕', '官方精校中英双语字幕',
      '外挂繁体字幕', '内嵌', '外挂', '简体', '繁体']) {
    test('P1-03 release alone cannot prove adjacent year $sub', () async {
      String heading(int n) => '第$n话 1080p $sub';
      const exact = '别当欧尼酱了！(2023)【TV动画】from renren';
      final hit = await probe([exact, '别当欧尼酱了！(2022)【TV动画】from dandan'],
          title: '别当欧尼酱了！', year: 2023, headings: {1: heading, 2: heading});
      expect(hit?.bangumiTitle, exact);
      expect(DanmuSearchTerms.episodeBody(heading(1)), isEmpty);
      expect(DanmuSearchTerms.episodeBody('第1话 生日 1080p $sub'), '生日');
      expect(DanmuSearchTerms.editionQualifiers(heading(1), episode: true), isEmpty);
    });
  }

  test('P1-03 subtitle prose survives', () {
    expect(DanmuSearchTerms.episodeBody('第1话 字幕组的故事'), '字幕组的故事');
  });
  for (final tag in ['纯音乐', '纯 音乐', '只有音乐', '仅有音乐', '仅含音乐', '只含 音樂',
      '僅含 音訊', '1/2', '01/02', '2/2', '1/3', '09/09', '第 01 部分']) {
    test('P1-R7-01 R4-P1-04 movie and binding veto $tag', () async {
      final client = catalogue();
      final run = DanmuMatchRun();
      final context = DanmuSearchContext([name], year: 2022, isMovie: true);
      DanmuMatchService.guardAutomaticLookup(run, context, 1);
      final result = await client.fetchBinding(binding(client, film, '正片 · $tag'), execution: run);
      expect(result?.verifiedFeature, isFalse);
      expect(await probe([film], title: name, type: '电影', film: ['PV', '正片 · $tag'],
          seconds: 5400, episode: 1, context: context), isNull);
    });
  }
  test('P1-06 audio does not compete with the feature', () async {
    final hit = await probe([film], title: name, type: '电影', film: ['正片 · 只有音乐', '正片'],
        seconds: 5400, episode: 1, context: DanmuSearchContext([name], year: 2022, isMovie: true));
    expect(hit?.episodeId, 102);
  });
  for (final (title, row) in [
    ('音乐', '音乐'), ('音乐之声', '音乐之声'), ('星海音乐会', '正片 · 星海音乐会'),
    ('乱马1/2 中国昆仑大决战', '乱马1/2 中国昆仑大决战'), ('Ranma 1/2', 'Ranma 1/2'),
    ('Ranma 1/2', '正片 · Ranma 1/2'), ('Ranma (1/2)', 'Ranma (1/2)'),
    (name, '正片 (2024/1/2)'),
    (name, '正片 (2024/01/02)'), (name, '正片 (1/2/2024)'), (name, '正片 (3/2)'),
  ]) {
    test('R6-P1-02 R7-P1-01 complete feature $row', () async {
      final hit = await probe(['$title(2022)【电影】from dandan'], title: title,
          type: '电影', film: ['PV', 'CM', '特典', row], seconds: 5400, episode: 1,
          context: DanmuSearchContext([title], year: 2022, isMovie: true));
      expect(hit?.episodeId, 104);
      expect(hit?.trusted, isTrue);
    });
  }
  test('Only the known title exempts a fraction, never a second segment', () {
    DanmuEpisodeInfo? select(String row) => DanmuSearchService.selectFeatureEpisode([
      DanmuEpisodeInfo(episodeId: 104, episodeNumber: '1', episodeTitle: row, durationMs: 5400000),
    ], catalogueTitle: film, matchTitles: ['Ranma 1/2'], verifiedFilmType: true, videoDurationSeconds: 5400);
    expect(select('Ranma 1/2')?.episodeId, 104);
    expect(select('Ranma 1/2 · 01/02'), isNull);
    expect(select('正片 · 1/2'), isNull);
  });

  for (final number in ['02', 1, 2]) {
    for (final day in [7, 8, 9, 11]) {
      test('P1-10 raw E02=$number day=$day initial and cached', () async {
        var requests = 0;
        final client = HttpBangumiSearchClient(client: MockClient((r) async {
          if (r.url.path == '/v0/subjects/1') {
            return json({'id': 1, 'infobox': [
              {'key': 'MyAnimeList', 'value': 'https://myanimelist.net/anime/290'},
            ]});
          }
          requests++;
          return json({'mappings': {'mal_id': 290}, 'episodes': {
            '1': {'seasonNumber': 2, 'episodeNumber': 1, 'image': 'https://images.example/1',
              'airDate': '2026-01-01'},
            '2': {'seasonNumber': 2, 'episodeNumber': number,
              'airdate': day == 11 ? '2026-01-11' : '2026-01-08'},
            '3': {'seasonNumber': 2, 'image': 'https://images.example/3',
              'airDate': day == 11 ? '2026-01-09' : '2026-01-0$day'},
          }});
        }));
        addTearDown(client.close);
        await client.fetchSubjectDetail(1);
        final alignment = EpisodeAlignment(isCatalogComplete: true, targetSeasonNumber: 2,
            catalog: [for (var n = 1; n <= 3; n++) (externalEpisodeId: n, rawSort: n + 12, kind: 0)]);
        for (var i = 0; i < 2; i++) {
          final rows = await client.fetchEpisodeStills(1, seasonNumber: 2, episodeCount: 3,
              catalogComplete: true, airDates: EpisodeStillTargets({
                1: DateTime.utc(2026), 2: DateTime.utc(2026, 1, 8), 3: null,
              }, alignment));
          expect(rows, {1: 'https://images.example/1', if (day == 11) 2: 'https://images.example/3'});
        }
        expect(requests, 1);
      });
    }
  }
  for (final token in ['EP07', 'EP-07', 'EP07[1080p]', '[EP07]', 'EP07·']) {
    test('P1-R6-03 local identity $token', () {
      final media = LocalMediaClassifier.classify(rootPath: '/library',
          filePath: '/library/星海旅人 第 02 期 $token 24 小时的约定.mkv');
      expect(media.episodeKey, 's02e07');
      expect(media.conflictReasons, isEmpty);
    });
  }
}
