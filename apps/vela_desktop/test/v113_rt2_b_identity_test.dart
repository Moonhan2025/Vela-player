import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/danmu_request_policy.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/sidecar_process_lifecycle.dart';

import 'package:vela_core/vela_core.dart';
import 'v113_danmu_partial_trust_test.dart' show probe;

void main() {
  for (final suffix in ['第1集','第1话','第1話','第1回','第一话']) {
    test('B11 complete title with $suffix', () {
      for (final prefix in ['', '【字幕组】']) {
        final title = MediaTitleSanitizer.parseFilename('$prefix【我推的孩子】 第三季 $suffix.mkv');
        expect(title.cleanSeriesTitle, '我推的孩子');
        expect((title.seasonNumber, title.episodeNumber), (3, 1));
      }
    });
  }
  test('detail title and veto survive the same catalogue cache', () async {
      const server = (url: 'http://localhost', label: 'A');
      var calls = 0;
      const raw = '莉兹与青鸟(2018) from dandan';
      const detail = '莉兹与青鸟(2018)【TV动画】from dandan';
      final client = MockClient((r) async {
        final search = r.url.path.endsWith('/anime');
        if (!search) calls++;
        return http.Response.bytes(utf8.encode(jsonEncode(search ? {
          'animes': [{'animeId': 1, 'animeTitle': raw, 'episodeCount': 1, 'typeDescription': '电影'}],
        } : {
          'bangumi': {'animeTitle': detail, 'episodes': [
            {'episodeId': 101, 'episodeNumber': 1, 'episodeTitle': '第1话'},
          ]},
        })), 200);
      });
      final transport = DanmuApiTransport(client);
      final lifecycle = SidecarProcessLifecycle(
        primary: server.url,
        launcherPath: '',
        transport: transport,
        clock: DateTime.now,
        idleTimer: Timer.new,
        startProcess: null,
        probePort: null,
        resetBreaker: (_) {},
        clearBreakers: () {},
        closeClient: client.close,
      );
      addTearDown(lifecycle.dispose);
      const budget = Duration(seconds: 5);
      final policy = DanmuRequestPolicy(
        lifecycle: lifecycle,
        clock: DateTime.now,
        searchRequestTimeout: budget,
        searchDeadline: budget,
        matchRequestTimeout: budget,
        matchDeadline: budget,
        episodeRequestTimeout: budget,
        commentRequestTimeout: budget,
        circuitFailureThreshold: 1,
        circuitCooldown: budget,
      );
      final search = DanmuSearchService([server], transport, policy);
      final cache = <(String, String), DanmuCatalogue>{};
      for (var i = 0; i < 2; i++) {
        final hits = await search.resolveViaSearch(generation: policy.generation,
            titles: ['莉兹与青鸟'], singleMovie: true, movieYear: 2018, episodeNumber: 1,
            startedAt: DateTime.now(), deadline: budget, episodeDeadline: budget,
            episodeCache: cache);
        expect(hits, isEmpty);
        expect(cache.values.single.title, detail);
      }
      expect(calls, 1);
  });
  const name = '别当欧尼酱了！';
  const old = '$name(2022)【TV动画】from dandan';
  const exact = '$name(2023)【TV动画】from renren';
  for (final style in ['S01E0#', '1x0#', 'EP. #', '第#集 EP #', '第@话']) {
    test('B03 $style neither proves nor contradicts', () async {
      String label(int n) => style.replaceAll('#', '$n').replaceAll('@', '一二三'[n-1]);
      final hit = await probe([exact, old], title: name, year: 2023,
          headings: {1: label, 2: label});
      expect(hit?.bangumiTitle, exact);
      final mixed = await probe([exact, old, exact.replaceFirst('renren', 'animeko')],
          title: name, year: 2023, headings: {1: label});
      expect(mixed?.bangumiTitle, old);
    });
  }
  for (final tag in ['仅音频', '僅音頻', 'Audio Only', 'Audio-Only']) {
    test('B06 $tag excludes positive row', () async {
      expect(await probe(['莉兹与青鸟(2018) from dandan'], title: '莉兹与青鸟',
          type: '电影', film: ['PV', 'CM', '特典', '正片 · $tag'], seconds: 5400,
          episode: 1, context: DanmuSearchContext(['莉兹与青鸟'], year: 2018, isMovie: true)), isNull);
    });
  }
  for (final version in ['BD版', '无修版', '国语版']) {
    test('B3 $version cannot promote or supplement', () async {
      final hit = await probe(['星之旅(2022)【TV动画】from renren',
          '星之旅 $version(2022)【TV动画】from animeko'],
          title: '星之旅', counts: {1: 60, 2: 178});
      expect(hit?.episodeId, 103);
      expect(await hit?.fetchSupplement?.call(), isNull);
    });
  }

  for (final tag in ['国语版', '无修版', 'BD版', 'TV动画', 'OVA', 'SP', '真人']) {
    final film = !tag.endsWith('版');
    test('B02 B07 raw detail $tag across independent matches', () async {
      final name = film ? '莉兹与青鸟' : '至高之力';
      final raw = '$name(2022) from dandan';
      final detail = film ? '$name(2022)【$tag】from dandan' : '$name $tag(2022) from dandan';
      http.Response json(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
      var catalogues = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost', launcherPath: 'managed',
        parentEnvironmentOverride: const {},
        httpClient: MockClient((r) async {
          if (r.url.path.endsWith('/search/anime')) {
            return json({
              if (!film) ...{'partial': true, 'timedOutSources': ['youku']},
              'animes': [{'animeId': 1, 'animeTitle': raw, 'episodeCount': film ? 1 : 3,
                'typeDescription': film ? '剧场版' : 'TV动画'}],
            });
          }
          if (r.url.path.contains('/bangumi/')) {
            catalogues++;
            return json({'bangumi': {'animeTitle': detail, 'episodes': [
              for (var n = 1; n <= (film ? 1 : 3); n++)
                {'episodeId': 100+n, 'episodeNumber': n, 'episodeTitle': '第$n话'},
            ]}});
          }
          return json({'comments': [
            for (var n = 0; n < 360; n++) {'p': '$n,1,16777215', 'm': 'line-$n'},
          ]});
        }),
      );
      addTearDown(client.dispose);
      for (var i = 0; i < 2; i++) {
        final hit = await client.matchAndFetch(sourceId: 'danmu_api', fileName: name,
            fallbackTitle: name, fallbackEpisodeNumber: film ? 1 : 3,
            videoDurationSeconds: film ? 5400 : 1440,
            context: DanmuSearchContext([name], year: 2022, isMovie: film));
        if (film) {
          expect(hit, isNull);
        } else {
          expect(hit?.episodeId, 103);
          expect(hit?.trusted, isFalse);
        }
      }
      // Each match owns a fresh catalogue cache.
      expect(catalogues, 2);
    });
  }
}
