import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart' show DanmuMatchRun;
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';

import 'v113_danmu_partial_trust_test.dart' show probe;
import 'v113_rt3_fix_b_test.dart' show match, name, tv;
import 'v113_rt4_fix_b_test.dart' show binding, catalogue;

void main() {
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
}
