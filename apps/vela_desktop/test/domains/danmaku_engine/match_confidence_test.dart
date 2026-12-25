import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_models.dart' show DanmuPartialEvidence;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

import 'fixtures/match_probe.dart' show cyber, probe;

void main() {
  group('danmu density', () {
    const raw = '星之旅(2022)【TV动画】from ';
    const shows = ['${raw}renren', '${raw}animeko'];
    const counts = {1: 60, 2: 178};
    test('B203 cross-endpoint competition uses score in either order', () async {
      for (final first in [true, false]) {
        final hit = await probe(['${raw}dandan', shows.first], title: '星之旅',
            counts: {1: 360, 2: 60}, duration: 720000, secondaryFirst: first);
        expect(hit?.episodeId, 103, reason: 'secondary first $first');
      }
    });
    test('B01 second endpoint cannot promote a sparse peer', () async {
      final hit = await probe(shows, title: '星之旅', counts: counts, secondaryOnly: true);
      expect(hit?.episodeId, 103);
    });
    for (final feed in ['animeko', 'dandan']) {
      test('sparse primary upgrades to $feed before publication', () async {
        final result = await probe([shows.first, '$raw$feed'], title: '星之旅', counts: counts);
        expect(result?.episodeId, 203);
        expect(result?.catalogId, '2');
        expect(result?.label, contains(feed));
        expect(result?.comments.length, 178);
        expect(result?.quality?.effectiveCount, 178);
      });
    }
    test('cancellation while probing a sparse peer cannot publish a stale result', () async {
      final run = DanmuMatchRun();
      final started = Completer<void>();
      final release = Completer<void>();
      final old = probe(shows, title: '星之旅', counts: counts, run: run,
        onProbe: (id) async {
          if (id == 203) {
            started.complete();
            await release.future;
          }
        });
      await started.future.timeout(const Duration(seconds: 2));
      run.cancel();
      expect(await old.timeout(const Duration(seconds: 2)), isNull);
      release.complete();
    });
    test('unknown duration supports strong identity and lazy reserve reuse', () async {
      final calls = <int>[];
      final result = await probe(shows, title: '星之旅', counts: counts, calls: calls, seconds: 0);
      expect(result?.episodeId, 203);
      expect((await result?.fetchSupplement?.call())?.episodeId, 103);
      expect(calls, [103, 203]);
    });
    test('density requires clean, broad, safe, same episode evidence', () async {
      for (final result in [
        await probe(shows, title: '星之旅', counts: counts, clustered: true),
        await probe(shows, title: '星之旅', counts: {1: 60, 2: 500}, duplicate: true),
        await probe(shows, title: '星之旅', counts: counts, duration: 720000),
        await probe(shows, title: '星之旅', counts: counts, labels: {2: '第4话'}),
        await probe(shows, title: '星之旅', counts: counts, custom: true),
        for (final n in [119, 0, -429, -504])
          await probe(shows, title: '星之旅', counts: {1: 60, 2: n}),
        for (final other in ['星之旅(2010)', '星之旅 第二季(2022)', '星之旅(2022)【WEB】'])
          await probe([shows.first, '$other from animeko'], title: '星之旅', counts: counts),
      ]) {
        expect(result?.episodeId, 103);
      }
    });
  });

  group('danmu feature', () {
    const name = '莉兹与青鸟';
    const raw = '$name(2018) from dandan';
    Future<DanmuMatchFetchResult?> movie(List<String> rows, {
      int seconds = 5406, int? count = 1, bool verified = true,
      bool special = false, String type = '剧场版', int episode = 1,
    }) => probe([raw], title: name, film: rows, type: type, seconds: seconds,
      episode: episode, context: DanmuSearchContext([name], year: 2018,
        isMovie: verified, online: true, singleFeature: true, nonMain: true,
        mainEpisodeCount: count, complete: true, isSpecial: special,
      ).withBudget(const Duration(seconds: 5)));
    for (final tag in ['番外', '原声音轨', '音轨', '纯音频']) {
      test('B06 raw exclusion $tag wins over positive markers', () async {
        expect(await movie(['PV', 'CM', '特典', '正片 · $tag']), isNull);
        expect((await movie(['正片', tag]))?.episodeId, 101);
      });
    }
    for (final type in ['TV动画', 'OVA', 'SP', '真人', '电影']) {
      test('B07 catalogue type $type survives matching and supplement cache', () async {
        final hit = await probe([raw, '$name(2018) from animeko'], title: name,
            type: type == '电影' ? '' : '剧场版', details: {1: type, 2: 'TV动画'},
            seconds: 5406, episode: 1, film: ['第1话'],
            context: DanmuSearchContext([name], year: 2018, isMovie: true));
        if (type == '电影') {
          expect(hit?.episodeId, 101);
          expect(await hit?.fetchSupplement?.call(), isNull);
        } else {
          expect(hit, isNull);
        }
      });
    }

    for (var i = 0; i < 4; i++) {
      test('structured movie feature at row $i', () async {
        final rows = ['PV', 'CM', '特典']..insert(i, name);
        final result = await movie(rows);
        expect(result?.episodeId, 101 + i);
        expect(result?.trusted, isTrue);
      });
    }
    test('TV and special veto, duration requires confirmed single', () async {
      for (final result in [
        await movie([name], count: 11), await movie([name], count: 12),
        await movie([name], special: true), await movie([name], episode: 2),
        await movie([name], verified: false, count: null),
        await movie([name], verified: false, seconds: 2699),
        for (final type in ['TV动画', 'OVA', 'SP', '真人电影', 'TV电影'])
          await movie([name], type: type),
      ]) {
        expect(result, isNull);
      }
      expect((await movie([name], verified: false, seconds: 2700))?.episodeId, 101);
    });
    test('rebind uses structured catalogue type and ignores PV in first row', () async {
      final result = await probe([raw], title: name, type: '映画',
          film: ['【PV】', name, 'CM'], rebind: 1);
      expect(result?.episodeId, 102);
      expect(result?.verifiedFeature, isTrue);
    });
    test('structured type alone cannot grant trust through generic aliases', () async {
      final result = await probe([raw], title: name, year: 2018, episode: null,
          film: [name], type: '电影', seconds: 5406);
      expect(result?.trusted, isNot(true));
    });
    test('structured film supplement uses the same unique row', () async {
      final result = await probe([raw, '$name(2018) from animeko'], title: name,
          type: '电影', seconds: 5406, episode: 1, film: ['PV', name, 'CM'],
          context: DanmuSearchContext([name], year: 2018, isMovie: true));
      expect(result?.episodeId, 102);
      final other = await result?.fetchSupplement?.call();
      expect(other?.episodeId, 202);
      expect(other?.verifiedFeature, isTrue);
    });
    test('long TV premiere stays episodic', () async {
      const title = '我推的孩子';
      final result = await probe(['$title(2023)【TV动画】from dandan'],
          title: title, seconds: 5400, episode: 1,
          context: DanmuSearchContext([title], year: 2023, mainEpisodeCount: 11,
              online: true, isMovie: true, singleFeature: true));
      expect(result?.episodeId, 101);
      expect(result?.verifiedFeature, isFalse);
    });
    test('feature type and full name are exact', () {
      for (final type in ['剧场版','劇場版','电影','電影','电影版','電影版','映画',' ＭＯＶＩＥ ']) {
        expect(DanmuSearchTerms.matchesFilm(raw, [name], year: 2018, typeDescription: type), isTrue);
        expect(DanmuSearchTerms.matchesFilm(raw, [name], year: 2019, typeDescription: type), isFalse);
        expect(DanmuSearchTerms.matchesFilm(raw, ['$name 后篇'], year: 2018, typeDescription: type), isFalse);
      }
    });
    test('reject extras, short cuts and ambiguous competitors', () {
      DanmuEpisodeInfo? select(List<String> rows, {int? ms}) =>
          DanmuSearchService.selectFeatureEpisode([
            for (final (i, row) in rows.indexed)
              DanmuEpisodeInfo(episodeId: i + 1, episodeTitle: row, episodeNumber: '1',
                parsedEpisodeNumber: 1, durationMs: ms),
          ], catalogueTitle: raw, matchTitles: [name], verifiedFilmType: true,
            videoDurationSeconds: 5406);
      for (final extra in '预告 預告 予告 特报 特報 番宣 宣传片 PV CM Trailer Teaser 特典 花絮 幕后 访谈 音频解说 副音轨 评论音轨 Commentary OP ED NCOP NCED Opening Ending MV SP OVA OAD Recap 总集篇 特别篇 番外篇'.split(' ')) {
        expect(select(['【$extra】正片', name])?.episodeId, 2, reason: extra);
      }
      for (final row in ['正片 · 音频解说', '【SP】正片', '第1话 PV', '第2话 正片']) {
        expect(select([row]), isNull);
      }
      expect(select(['第1话', 'PV']), isNull);
      expect(select(['第1话', 'PV'], ms: 5406000)?.episodeId, 1);
      expect(select(['正片', '【ＰＶ２】'])?.episodeId, 1);
      expect(DanmuSearchTerms.featureExtra('RED OPEN ROAD'), isFalse);
      expect(select([name, name]), isNull);
      expect(select([name, '未知正文']), isNull);
      expect(select([name], ms: 2600000), isNull);
      expect(select([name], ms: 3800000), isNull);
    });
  });

  group('danmu partial trust', () {
    test('B01 second loopback cannot inherit managed partial trust', () async {
      final hit = await probe(['$cyber(2022)【TV动画】from dandan'],
          secondaryOnly: true, timeouts: ['youku']);
      expect(hit?.serverUrl, contains('8101'));
      expect(hit?.trusted, isFalse);
    });
    for (final edition in ['国语版', '粤语版', '无修版', 'BD版', '导演剪辑版']) {
      test('B02 $edition cannot prove unmarked edition', () async {
        final hit = await probe(['至高之力 $edition(2022)【TV动画】from dandan'],
            title: '至高之力', timeouts: ['youku']);
        expect(hit?.trusted, isNot(true));
      });
    }
    test('pending observers share normalized immutable evidence per generation', () async {
      var calls = 0;
      final client = MockClient((r) async {
        calls++;
        return http.Response(jsonEncode({
          'timedOutSources': [' Bilibili1 ', 'qq', 'DANDANPLAY'], 'animes': <Object>[],
        }), 200);
      });
      addTearDown(client.close);
      final transport = DanmuApiTransport(client);
      final seen = <DanmuPartialEvidence>[];
      var partials = 0;
      await Future.wait([
        for (final generation in [1, 1, 2])
          transport.searchAnimeOn((url: 'http://localhost', label: ''), cyber,
            generation: generation, timeout: const Duration(seconds: 1),
            onPartial: (_) => partials++, onPartialEvidence: seen.add),
      ]);
      expect(calls, 2);
      expect(partials, 3);
      expect(seen.map((e) => e.generation), unorderedEquals([1, 1, 2]));
      expect(seen.first.keyword, cyber);
      expect(seen.first.timedOutSources, {'bilibili', 'tencent', 'dandan'});
      expect(() => seen.first.timedOutSources.clear(), throwsUnsupportedError);
    });
    const raw = '$cyber(2022)【TV动画】from ';
    test('partial conflicts outside cap and failed core never authorize', () async {
      for (final hits in [
        ['${raw}dandan', '$cyber(2021)【TV动画】from renren'],
        ['${raw}dandan', for (var i = 0; i < 12; i++) '${raw}renren'],
      ]) {
        expect((await probe(hits, timeouts: ['youku']))?.trusted, isNot(true));
      }
      expect((await probe(['${raw}renren'], timeouts: ['dandan', 'bahamut', 'bilibili']))?.trusted,
          isNot(true));
      expect((await probe(['${raw}dandan'], timeouts: ['youku'],
          context: DanmuSearchContext([cyber], year: 2022, seasonEpisode: 3,
            absolute: 15, season: 2)))?.trusted, isNot(true));
    });
    for (final feed in ['dandan', 'bahamut', 'bilibili']) {
      test('partial $feed independent timeout only trusts current episode', () async {
        final run = DanmuMatchRun();
        final result = await probe(['$raw$feed'], timeouts: ['youku'], run: run);
        expect(run.incompleteSearch, isTrue);
        expect(result?.trusted, isTrue);
        expect(result, isNot(isA<VerifiedSeriesMatch>()));
        expect((await probe(['$raw$feed'], year: null, timeouts: ['youku']))?.trusted, isNot(true));
      });
    }
    for (final failure in [<String>[], ['DandanPlay'], ['unknown'], ['youku', '??']]) {
      test('unproven failure $failure', () async {
        expect((await probe(['${raw}dandan'], timeouts: failure))?.trusted, isNot(true));
      });
    }
    test('partial requires exact identity and managed core', () async {
      for (final show in ['${raw}renren', '赛博朋克(2022)【TV动画】from dandan',
        '边缘行者(2022)【TV动画】from dandan', '$cyber(2023)【TV动画】from dandan']) {
        expect((await probe([show], timeouts: ['youku']))?.trusted, isNot(true));
      }
      const hits = ['${raw}dandan'];
      for (final result in [
        await probe(hits, custom: true, timeouts: ['youku']),
        await probe(hits, external: true, timeouts: ['youku']),
        await probe(hits, labels: {1: '第4集'}, timeouts: ['youku']),
        await probe(hits, episode: null, timeouts: ['youku']),
      ]) {
        expect(result?.trusted, isNot(true));
      }
      expect(await probe([...hits, '${raw}bahamut'], timeouts: ['youku']),
          isA<VerifiedSeriesMatch>());
    });
  });

  group('danmu release year', () {
    const name = '别当欧尼酱了！';
    const old = '$name(2022)【TV动画】from dandan';
    const exact = '$name(2023)【TV动画】from renren';
    for (final style in ['EP ', 'Episode ', '第#回', '第#话', '第#集', '0']) {
      test('B03 generic $style cannot prove release', () async {
        String label(int n) => style.contains('#') ? style.replaceFirst('#', '$n') : '$style$n';
        final hit = await probe([exact, old], title: name, year: 2023,
            headings: {1: label, 2: label});
        expect(hit?.bangumiTitle, exact);
      });
    }
    test('B03 punctuation distinguishes named seasons', () async {
      const current = '轻音少女!!(2023)【TV动画】from renren';
      final hit = await probe([current, '轻音少女!(2022)【TV动画】from dandan'],
          title: '轻音少女!!', year: 2023);
      expect(hit?.bangumiTitle, current);
    });
    test('B202 independent winter proof tolerates only missing information', () async {
      final shows = [exact, old, exact.replaceFirst('renren', 'animeko')];
      for (final mode in ['generic', 'conflict', 'length', 'secondary']) {
        final hit = await probe(shows, title: name, year: 2023,
            secondaryOnly: mode == 'secondary',
            lengths: {if (mode == 'length') 1: 4},
            headings: {1: (n) => mode == 'conflict' && n == 1 ? '第1集 异篇' : '第$n集'});
        expect(hit?.bangumiTitle, mode == 'generic' ? old : isNot(old), reason: mode);
      }
    });
    test('complete winter release keeps original year and first probe', () async {
      final calls = <int>[];
      final result = await probe([exact, old], title: name, year: 2023, calls: calls);
      expect(calls, [203]);
      expect(result?.bangumiTitle, old);
      expect(result?.trusted, isTrue);
    });
    test('missing exact catalogue or late conflicting year cannot prove a release', () async {
      expect(await probe([old, exact], title: name, year: 2023, failedCatalogue: 2), isNull);
      final result = await probe([old, exact,
        for (var i = 0; i < 10; i++) '$name(2023)【TV动画】from feed$i',
        '$name(2010)【TV动画】from dandan',
      ], title: name, year: 2023);
      expect(result?.bangumiTitle, exact);
    });
    test('no adjacent privilege with incomplete or conflicting evidence', () async {
      const shows = [exact, old];
      for (final result in [
        await probe(shows, title: name, year: 2023, custom: true),
        await probe(shows, title: name, year: 2023, external: true),
        await probe(shows, title: name, year: 2023, generic: true),
        await probe(shows, title: name, year: 2023, lengths: {1: 4}),
        await probe(shows, title: name, year: 2023, labels: {2: '第3集 另一篇'}),
        await probe(shows, title: name, year: 2023, timeouts: ['youku']),
        for (final other in ['2024', '2020'])
          await probe([exact, old.replaceFirst('2022', other)], title: name, year: 2023),
        for (final marker in ['第二季', 'Part 2', 'OVA', 'SP', '剧场版', '总集篇'])
          await probe([exact, old.replaceFirst(name, '$name $marker')], title: name, year: 2023),
      ]) {
        expect(result?.bangumiTitle, exact);
      }
      expect(await probe([old, exact.replaceFirst('2023', '2024')], title: name, year: 2023), isNull);
    });
    for (final (title, a, b) in [('水果篮子', 2001, 2019), ('钢之炼金术师', 2003, 2009),
      ('狼与香辛料', 2008, 2024)]) {
      test('remake $title', () async {
        final hits = ['$title($a)【TV动画】from dandan', '$title($b)【TV动画】from renren'];
        expect((await probe(hits, title: title, year: b))?.episodeId, 203);
        expect(await probe(hits, title: title, year: null), isNull);
      });
    }
  });
}
