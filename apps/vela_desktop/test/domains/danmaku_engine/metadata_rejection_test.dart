import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';

import 'fixtures/binding_evidence.dart' show binding, catalogue;
import 'fixtures/match_catalog.dart' show film, json, match, name, tv;
import 'fixtures/match_probe.dart' show probe;

void main() {
  group('metadata rejection round 7', () {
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
  });

  group('metadata rejection round 8', () {
    for (final kind in [
      '预告', '預告', '特报', '特報', 'PV', 'CM', 'MV', '电影', '電影', 'Movie',
      'Film', '剧场版', '劇場版', '动画电影', '動畫電影', 'OVA', 'OAV', 'OAD',
      'SP', '特典', '番外', '番外篇', '总集篇', '總集篇', '総集編', '特别篇',
      '特別篇', '特別編', '真人', '真人版',
    ]) {
      test('R5-P1-01 whole non-TV token $kind', () async {
        for (final tag in ['${kind}01', '$kind 1080P', '1080P+${kind}02', '$kind HEVC']) {
          final row = '第3话 【$tag】';
          expect(DanmuSearchTerms.nonTvEpisode(row, season: 1), isTrue, reason: tag);
          for (final partial in [true, false]) {
            expect(await match(catalogue(row: row, partial: partial)), isNull, reason: tag);
          }
        }
      });
    }
    for (final tag in ['预告01', 'PV 1080P', '电影 1080P']) {
      test('R5-P1-01 relocation, promotion and supplement reject $tag', () async {
        final row = '第3话 【$tag】';
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name]), 3);
        expect(await catalogue(row: row).fetchEpisodeByBangumiId(sourceId: 'qa',
            bangumiId: 99, episodeNumber: 3, bangumiTitle: tv, execution: run), isNull);
        for (final count in [178, 92]) {
          final hit = await match(catalogue(row: row, target: 2, density: count,
              shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
          expect(hit?.episodeId, 103);
          expect(await hit?.fetchSupplement?.call(), isNull);
        }
      });
    }
    for (final row in [
      '第3话 【电影之夜】', '第3话 (一起去看电影吧！)', '第3话 A New Movie',
      '第3话 【A New Movie】', '第3话 【Film Night】',
    ]) {
      test('R5-P1-01 retain prose $row', () async {
        final hit = await match(catalogue(row: row));
        expect(hit?.trusted, isTrue);
        expect(hit?.episodeId, 103);
      });
    }
    for (final tag in ['繁體字幕', '中日雙語字幕', '內嵌字幕', '外掛字幕', '簡繁雙語字幕', '內嵌简体雙語字幕']) {
      test('P1-03 script variants cannot establish adjacent-year equivalence $tag', () async {
        String heading(int n) => '第$n話 1080p $tag';
        expect(DanmuSearchTerms.episodeBody(heading(1)), isEmpty);
        expect(DanmuSearchTerms.episodeBody('第1话 真尋與奇怪的早晨 1080p $tag'), '真寻与奇怪的早晨');
        const exact = '别当欧尼酱了！(2023)【TV动画】from renren';
        final hit = await probe([exact, '别当欧尼酱了！(2022)【TV动画】from dandan'],
            title: '别当欧尼酱了！', year: 2023, headings: {1: heading, 2: heading});
        expect(hit?.bangumiTitle, exact);
        expect(hit?.episodeId, 103);
      });
    }
    for (final (title, row, complete) in [
      for (final row in [
        '正片 · 1/2', '正片 · 01/02', '正片1/2', '正片_1/2', '正片 · 1/2：开篇',
        '正片 · 1/2（上）', '正片 第1/2部分', '正片 (2024/1/2) 002 / 009尾声',
      ]) (name, row, false),
      ('Ranma 1/2', 'Ranma 1/2 · 1/2', false),
      ('乱马1/2 中国昆仑大决战', '乱马1/2 中国昆仑大决战', true),
      ('Ranma 1/2', 'Ranma 1/2', true),
      for (final date in ['2024/1/2', '2024/01/02', '1/2/2024', '2024-1/2'])
        (name, '正片 ($date)', true),
    ]) {
      test('R4-P1-04 P1-R8-01 match and restore $row', () async {
        final film = '$title(2022)【电影】from dandan';
        final context = DanmuSearchContext([title], year: 2022, isMovie: true);
        final client = catalogue();
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, context, 1);
        final restored = await client.fetchBinding(binding(client, film, row), execution: run);
        expect(restored?.verifiedFeature, complete);
        for (final extras in [<String>[], ['PV', 'CM', '特典']]) {
          final hit = await probe([film], title: title, type: '电影', film: [...extras, row],
              seconds: 5400, episode: 1, context: context);
          if (complete) {
            expect(hit?.episodeId, 101 + extras.length);
            expect(hit?.trusted, isTrue);
            expect(hit?.verifiedFeature, isTrue);
          } else {
            expect(hit, isNull);
          }
        }
      });
    }
    test('Fraction arithmetic without a catalogue', () {
      for (var a = 1; a <= 10; a++) {
        for (var b = 1; b <= 10; b++) {
          final row = '正片0$a/0$b：开篇';
          expect(DanmuSearchTerms.isVerifiedFeatureEntryTitle(row),
              !(b >= 2 && b <= 9 && a <= b), reason: row);
        }
      }
    });
    for (final token in ['EP-07', 'EP07[1080p]', '[EP07]', 'EP07·', 'EP07—', 'EP07・', 'EP07［1080p］']) {
      test('P1-R6-03 local key $token', () {
        final media = LocalMediaClassifier.classify(rootPath: '/library',
            filePath: '/library/星海旅人 第 02 期 $token 24 小时的约定.mkv');
        expect(media.episodeKey, 's02e07');
        expect(media.conflictReasons, isEmpty);
      });
    }
    test('P1-11 P2-R5-01 one flat library series across subtitles', () {
      final ids = <String>{};
      for (final (tail, key) in [
        ('- 07 生日', 's03e07'), ('[EP07] 生日', 's03e07'), ('[EP08] 重逢', 's03e08'),
        ('第1期 - [EP07] 【生日】', 's03e07'), ('第1期 - 【EP07】 【生日】', 's03e07'),
      ]) {
        final file = '【我推的孩子】 第三季 $tail.mkv';
        expect(MediaTitleSanitizer.parseFilename(file).cleanSeriesTitle, '我推的孩子', reason: file);
        final media = LocalMediaClassifier.classify(rootPath: '/library', filePath: '/library/$file');
        expect(media.episodeKey, key, reason: file);
        ids.add(media.seriesCanonicalId);
      }
      expect(ids, hasLength(1));
    });
  });

  group('metadata rejection round 9', () {
    for (final tag in [
      'SP.01', 'OVA.1080P', '特典(01)', '总集篇・1080P', '预告01', 'PV 1080P',
      '电影 1080P', 'Special 01', 'Special BD', 'Special WEB-DL', 'Movie HEVC',
      'Special Blu-ray', 'Film DVD',
    ]) {
      test('R5-P1-01 reject $tag across automatic paths', () async {
        final row = '第3话 【$tag】';
        for (final partial in [false, true]) {
          expect(await match(catalogue(row: row, partial: partial)), isNull);
        }
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name]), 3);
        expect(await catalogue(row: row).fetchEpisodeByBangumiId(sourceId: 'qa',
            bangumiId: 99, episodeNumber: 3, bangumiTitle: tv, execution: run), isNull);
        for (final count in [178, 92]) {
          final hit = await match(catalogue(row: row, target: 2, density: count,
              shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
          expect(hit?.episodeId, 103);
          expect(await hit?.fetchSupplement?.call(), isNull);
        }
      });
    }
    for (final phrase in [
      '【A Special Day】', '【Our Special Night】', '【My Film】', 'A New Movie', '【电影之夜】',
    ]) {
      test('R9-P2-01 ordinary prose $phrase', () async {
        final hit = await match(catalogue(row: '第3话 $phrase'));
        expect(hit?.trusted, isTrue);
        expect(hit?.episodeId, 103);
      });
    }
    for (final (first, second) in [
      ('无字幕', '無字幕'), ('简体中文', '繁體中文'), ('繁日双语字幕', '繁日雙語字幕'),
      ('繁體字幕', '中日雙語字幕'), ('內嵌字幕', '中文'), ('简体', '繁体'),
    ]) {
      test('P1-03 release metadata $first / $second', () async {
        for (final tag in [first, second]) {
          expect(DanmuSearchTerms.episodeBody('第1话 1080p $tag'), isEmpty);
          expect(DanmuSearchTerms.episodeBody('第1话 中文课的秘密 1080p $tag'), '中文课的秘密');
        }
        const exact = '别当欧尼酱了！(2023)【TV动画】from renren';
        final hit = await probe([exact, '别当欧尼酱了！(2022)【TV动画】from dandan'],
            title: '别当欧尼酱了！', year: 2023, headings: {
              1: (n) => '第$n话 1080p $first',
              2: (n) => '第$n话 1080p $second',
            });
        expect(hit?.bangumiTitle, exact);
        expect(hit?.episodeId, 103);
      });
    }
    test('P1-03 keep complete prose', () {
      for (final body in ['真寻与奇怪的早晨', '中文课的秘密', '无字幕的电影', '简体中文课', '中文 的秘密']) {
        expect(DanmuSearchTerms.episodeBody('第1话 $body'), body);
      }
    });
    for (final (title, row, complete) in [
      (name, '正片 · 1/2 - 2022-12-31', false),
      (name, '正片 · 2/2 - 2022-12-31', false),
      (name, '正片 · 1/2 - 2022', false),
      (name, '正片 (2024-1/2) · 1/2', false),
      (name, '正片 (2024/1/2)', true),
      (name, '正片 (2024/01/02)', true),
      ('乱马1/2', '乱马1/2', true),
      ('乱马1/2', '亂馬1/2', true),
      ('乱马1/2 中国昆仑大决战', '亂馬1/2 中國崑崙大決戰', true),
      ('Ranma 1/2', 'Ranma1/2', true),
      ('Ranma1/2', 'Ranma 1/2', true),
      ('乱马1/2', '亂馬1/2 · 1/2', false),
      ('乱马1/2 中国昆仑大决战', '亂馬1/2・中國崑崙大決戰 · 1/2', false),
      ('Ranma1/2', 'Ranma 1/2 · 02/02', false),
    ]) {
      test('P1-R8-01 R7-P1-01 restore and select $title / $row', () async {
        final film = '$title(2022)【电影】from dandan';
        final context = DanmuSearchContext([title], year: 2022, isMovie: true);
        final client = catalogue();
        final run = DanmuMatchRun();
        DanmuMatchService.guardAutomaticLookup(run, context, 1);
        final restored = await client.fetchBinding(binding(client, film, row), execution: run);
        expect(restored?.verifiedFeature, complete);
        for (final extras in [<String>[], ['PV', 'CM', '特典']]) {
          final hit = await probe([film], title: title, type: '电影', film: [...extras, row],
              seconds: 5400, episode: 1, context: context);
          if (complete) {
            expect(hit?.episodeId, 101 + extras.length);
            expect(hit?.trusted, isTrue);
            expect(hit?.verifiedFeature, isTrue);
          } else {
            expect(hit, isNull);
          }
        }
      });
    }
    test('P1-R9-01 R9-P1-01 P1-11 one series with distinct season and episode keys', () {
      final ids = <String>{};
      for (final (stem, key) in [
        ('【我推的孩子 第三季】 EP07 【生日】', 's03e07'),
        ('【我推的孩子 第三季】 EP08 【重逢】', 's03e08'),
        ('【我推的孩子】 [第三季] [EP07] 生日', 's03e07'),
        ('【我推的孩子】 [S03] [EP07] 生日', 's03e07'),
        ('【我推的孩子】 第三季 [07] 生日', 's03e07'),
        ('【我推的孩子】 第三季 [08] 重逢', 's03e08'),
        ('【我推的孩子】 第三季 【07】 生日', 's03e07'),
        ('【我推的孩子】 第一季 [EP07] 初见', 's01e07'),
      ]) {
        final media = LocalMediaClassifier.classify(rootPath: '/library', filePath: '/library/$stem.mkv');
        expect(media.episodeKey, key, reason: stem);
        expect(media.conflictReasons, isEmpty, reason: stem);
        ids.add(media.seriesCanonicalId);
      }
      expect(ids, hasLength(1));
    });
  });
}
