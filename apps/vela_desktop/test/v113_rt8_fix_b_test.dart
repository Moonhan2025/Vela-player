import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart' show DanmuMatchRun;
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';

import 'v113_danmu_partial_trust_test.dart' show probe;
import 'v113_rt3_fix_b_test.dart' show match, name, tv;
import 'v113_rt4_fix_b_test.dart' show binding, catalogue;

void main() {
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
}
