import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_local_binding.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeMediaProvider;
import 'stream_session_binding_test.dart' show streamFixtures;
import 'v113_danmu_partial_trust_test.dart' show probe;

import 'v113_rt3_fix_b_test.dart' show Rt3MockSidecar, json, match, name, tv, film;

Rt3MockSidecar catalogue({
  List<String> shows = const [tv],
  Map<int, String> details = const {},
  String description = '',
  String type = '',
  String searchType = '',
  String? row,
  int? duration,
  int target = 1,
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
                if (i+1 == target) 'type': searchType,
                'typeDescription': show == film || show.endsWith(') from dandan') ? '电影' : 'TV动画'},
          ],
        });
      }
      final id = int.tryParse(r.url.pathSegments.last) ?? 0;
      if (path.contains('/bangumi/')) {
        if (id == 99) return http.Response('', 500);
        return json({'bangumi': {
          'animeTitle': ?details[id], if (id == target) ...{'typeDescription': description, 'type': type},
          'episodes': [
            for (var n = 1; n <= (single ? 1 : 3); n++)
              {'episodeId': id*100+n, 'episodeNumber': n,
                if (duration != null && shows[id-1] == film) 'durationMs': duration * 1000,
                'episodeTitle': id == target && row != null && (single || n == 3) ? row :
                    shows[id-1] == film ? '正片' : '第$n话 星海篇章$n'},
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

DanmakuEpisodeBinding binding(DanmuApiSidecarClient client, String title, String row,
    {bool manual = false, String? catalogId}) => DanmakuEpisodeBinding(
  mediaCanonicalId: 'bangumi:8', episodeKey: 's01e01', episodeId: 101,
  bangumiTitle: title, label: '$title · $row', providerEpisodeNumber: 1,
  sidecarSessionId: client.sidecarSessionId, isManual: manual, catalogId: catalogId,
  serverUrl: 'http://localhost', serverLabel: 'fixture', updatedAt: DateTime.now(),
);

void main() {
  test('P1-03 technical tails do not change real body', () {
    for (final tag in ['1080P', 'HDR10 HEVC', '[2160p 10bit AAC]', 'WEB-DL v2 END']) {
      expect(DanmuSearchTerms.episodeBody('第1话 真寻与奇怪的早晨 $tag'), '真寻与奇怪的早晨');
    }
  });
  for (final (desc, type, search, row) in [
    ('', 'TV动画【英配版】', '', null), ('   ', '法语版', '', null),
    ('电视动画', 'TV动画 德语版', '', null), ('英配版', '电视动画', '', null),
    ('', '', 'French Audio', null), ('', '', '', '第3话【WEB】'),
    ('', '', '', '第3话 【新音源】'), ('', '', '', '第3话 Spanish Version'),
    ('', '', '', '第3话 葡萄牙语版'), ('', '', '', '第3话 英配版 1080P'),
    ('', '', '', '第3话 WEB-DL v2 END'),
  ]) {
    test('P1-02 partial evidence $desc/$type/$search/$row', () async {
      final hit = await match(catalogue(partial: true, description: desc,
          type: type, searchType: search, row: row));
      expect(hit?.trusted, isNot(true));
    });
  }
  for (final type in ['电视动画', 'テレビシリーズ', '电视连续剧', '電視連續劇', 'TV Series']) {
    test('P1-07 conflicting movie field $type', () async {
      for (final desc in ['', '电影']) {
        expect(await match(catalogue(single: true, shows: [film],
            description: desc, type: type), movie: true), isNull);
      }
    });
  }
  for (final type in ['OVA', 'SP', '真人', '动画电影', '総集編', 'Recap', '番外', '电视动画']) {
    test('NEW-P1-01 direct automatic $type', () async {
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], mainEpisodeCount: 11), 1);
      final hit = await catalogue(type: type).fetchEpisodeByBangumiId(
          sourceId: 'qa', bangumiId: 1, episodeNumber: 1, bangumiTitle: tv, execution: run);
      expect(hit?.trusted == true, type == '电视动画');
    });
  }
  for (final version in ['法语版', 'WEB-DL', '限定重混']) {
    test('NEW-P1-01 automatic lookup respects requested edition $version', () async {
      final title = '$name(2022)【TV动画】【$version】from dandan';
      for (final exact in [true, false]) {
        final run = DanmuMatchRun();
        final query = exact ? '$name【$version】' : name;
        DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([query],
            title: query, mainEpisodeCount: 11), 3);
        final hit = await catalogue().fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: 1,
            episodeNumber: 3, bangumiTitle: title, execution: run);
        expect(hit?.trusted == true, exact);
      }
    });
  }
  for (final (type, row) in [('TV动画【英配版】', null), ('', '第3话【英配版】')]) {
    for (final count in [178, 92]) {
      test('NEW-P1-03 density and supplement $count $type $row', () async {
        final hit = await match(catalogue(density: count, target: 2, row: row, type: type,
            shows: ['$name(2022)【TV动画】from renren', '$name(2022)【TV动画】from animeko']));
        expect(hit?.episodeId, 103);
        expect(await hit?.fetchSupplement?.call(), isNull);
      });
    }
  }
  for (final (desc, row) in [('TV动画 法语版', null), ('', '第3集【BD版】'), ('', '第3话 电影之夜')]) {
    test('R3-P1-01 relocation $desc $row', () async {
      final hit = await catalogue(description: desc, row: row).fetchEpisodeByBangumiId(
          sourceId: 'qa', bangumiId: 99, episodeNumber: 3, bangumiTitle: tv);
      expect(hit?.episodeId, row == '第3话 电影之夜' ? 103 : null);
    });
  }
  for (final text in ['一起去看电影吧！', '电影之夜', '一起看动画吧！', '真人秀与美剧', '剧场里的电影',
      'Movie Night with Friends', '一起去看 电影 吧', 'The Live Action Club']) {
    test('R4-P1-02 narrative $text', () async {
      final hit = await match(catalogue(row: '第3话 $text'));
      expect(hit?.episodeId, 103);
      expect(hit?.trusted, isTrue);
    });
  }
  for (final title in ['电影少女', '真人秀的一天', '美剧社团']) {
    test('R4-P1-02 work name is not a type field $title', () async {
      final hit = await probe(['$title(2022)【TV动画】from dandan'], title: title);
      expect(hit?.episodeId, 103);
      expect(hit?.trusted, isTrue);
    });
  }
  for (final label in ['第3话【电影】', '第3话 [OVA]', '第3话（总集篇）', 'SP01', 'PV1', '预告']) {
    test('R4-P1-02 structural $label', () {
      expect(DanmuSearchTerms.nonTvEpisode(label, season: 1), isTrue);
    });
  }
  for (final style in ['Episode No. @', 'Ep. No.@', 'No @', '#@', '第@话 1080P',
      '第@话 [2160p HDR10 HEVC 10bit AAC] v2 END', '第@话 4K WEBRip H.265 FLAC']) {
    test('P1-03 winter body $style', () async {
      String heading(int n) => style.replaceFirst('@', '$n');
      const exact = '$name(2023)【TV动画】from renren';
      final hit = await probe([exact, tv], title: name, year: 2023, headings: {1: heading, 2: heading});
      expect(hit?.bangumiTitle, exact);
      expect(DanmuSearchTerms.episodeBody(heading(1)), isEmpty);
      expect(DanmuSearchTerms.episodeBody('第1话 真寻与奇怪的早晨'), '真寻与奇怪的早晨');
    });
  }
  for (final tag in ['副音声', '音声解説', '片尾曲', '主题曲', '无视频', '插曲', '上集',
      '中集', '下集', '分段版', '前篇', '後篇', 'Pt. 3', 'Part 2', '第三部', '後半']) {
    test('P1-06 film veto $tag', () async {
      expect(await probe([film], title: name, type: '电影', film: ['PV', 'CM', '特典', '正片 · $tag'],
          seconds: 5400, episode: 1, context: DanmuSearchContext([name], year: 2022, isMovie: true)), isNull);
    });
    test('R4-P1-04 binding veto $tag', () async {
      final client = catalogue();
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([name], isMovie: true), 1);
      final result = await client.fetchBinding(binding(client, film, '正片 · $tag'), execution: run);
      expect(result?.verifiedFeature, isFalse);
    });
  }
  for (final year in [2001, 2019]) {
    test('R3-P1-02 undated direct $year', () async {
      const title = '水果篮子';
      final run = DanmuMatchRun();
      DanmuMatchService.guardAutomaticLookup(run, DanmuSearchContext([title], year: 2019), 3);
      final result = await catalogue(details: {1: '$title($year)【TV动画】from dandan'})
          .fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: 1, episodeNumber: 3,
              bangumiTitle: '$title【TV动画】from dandan', execution: run);
      expect(result?.episodeId, year == 2019 ? 103 : null);
    });
  }
  test('P2-01 catalogue failure cannot authorize the other feed', () async {
    final hit = await probe([tv, '$name(2022)【TV动画】from animeko'],
        title: name, failedCatalogue: 2);
    expect(hit?.trusted, isFalse);
    expect(hit, isNot(isA<VerifiedSeriesMatch>()));
  });
  test('P2-01 dense partial still needs live corroboration', () async {
    for (final count in [0, 360]) {
      final calls = <int>[];
      final hit = await probe([tv, '$name(2022)【TV动画】from bahamut'],
          title: name, timeouts: ['youku'], counts: {2: count}, calls: calls);
      expect(calls, containsAll([103, 203]));
      expect(hit?.trusted, isTrue);
      expect(hit is VerifiedSeriesMatch, count > 0);
    }
  });
  for (final partial in [false, true]) {
    for (final count in [-429, -500, 0, 180]) {
      test('P2-01 independent comments $count partial=$partial', () async {
        final hit = await probe([tv, '$name(2022)【TV动画】from animeko'], title: name,
            timeouts: partial ? ['youku'] : null, counts: {1: 60, 2: count});
        expect(hit, isNotNull);
        expect(hit is VerifiedSeriesMatch, count > 0);
        if (count < 0) expect(hit?.trusted, isFalse);
      });
    }
  }
  test('R3-P2-01 untrusted competitor cannot erase proof', () async {
    const raw = '$name(2022) from dandan';
    final client = catalogue(shows: [raw], single: true, description: '映画', row: '第1话', partial: true);
    final first = (await client.fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: 1,
        episodeNumber: 1, bangumiTitle: raw))!;
    expect(first.verifiedFeature, isTrue);
    final other = await match(client, movie: true);
    expect(other?.label, first.label);
    expect(other?.trusted, isFalse);
    final restored = await client.fetchBinding(binding(client, raw, '第1话', catalogId: first.catalogId),
        execution: DanmuMatchRun());
    expect(restored?.verifiedFeature, isTrue);
  });
  for (final short in [false, true]) {
    test(short ? 'NEW-P1-04 same season outlier' : 'P1-10 missing image divergence', () async {
      final count = short ? 13 : 3;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.url.path == '/v0/subjects/1') {
          return json({'id': 1, 'infobox': [
            {'key':'MyAnimeList', 'value':'https://myanimelist.net/anime/290'},
          ]});
        }
        return json({'mappings': {'mal_id':290}, 'episodes': {
          for (var n = 1; n <= count + 1; n++) if (!short || n != count) '$n': {
            if (short || n != 2) 'image': 'https://images.example/$n',
            'seasonNumber': 2,
            if (!short && n <= 2) 'absoluteEpisodeNumber': n == 1 ? 13 : 15,
            if (n == 1) 'airDate': '2026-01-01',
          },
        }});
      }));
      await client.fetchSubjectDetail(1);
      final alignment = EpisodeAlignment(isCatalogComplete: true, targetSeasonNumber: 2,
          catalog: [for (var n=1; n<=count; n++) (externalEpisodeId:n, rawSort:n+12, kind:0)]);
      // Prime the raw cache without target absolute numbers.
      await client.fetchEpisodeStills(1, seasonNumber: 2, episodeCount: count);
      final rows = await client.fetchEpisodeStills(1, seasonNumber: 2, episodeCount: count,
          catalogComplete: true, airDates: EpisodeStillTargets({
            for (var n = 1; n <= count; n++) n: n == 1 ? DateTime.utc(2026) : null,
          }, alignment));
      expect(rows.keys, [1]);
    });
  }
  test('P1-05 reverse refresh carries authoritative count to detail', () async {
    final h = await streamFixtures.start();
    addTearDown(h.close);
    final local = StreamLocalBinding.repository(h.repo);
    const old = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 1);
    const fresh = BangumiSubjectCandidate(id: 8, name: name, nameCn: '', episodeCount: 11);
    final saved = StreamEpisodeCatalog([
      BangumiEpisodeEntry(externalId: 801, type: 0, rawSort: 1,
          displayNumber: '1', order: 1, title: '第1集'),
    ], subject: fresh, year: '2019', complete: true, season: 1);
    await local.localChaptersLoader(fresh, saved, null);
    final client = HttpBangumiSearchClient(client: MockClient((r) async =>
        json({'total': 1, 'data': [
          {'id': 801, 'subject_id': 8, 'type': 0, 'sort': 1, 'name': '第1集'},
        ]})));
    final model = await loadStreamWorkDetail(store: BangumiDiscoveryStore(client: client),
        subject: old, previousCatalog: local.cachedCatalog(8),
        localChaptersLoader: local.localChaptersLoader,
        subjectDetail: BangumiSubjectDetail(subjectId: 8, name: name, eps: 1));
    expect(local.cachedCatalog(8)?.subject?.episodeCount, 11);
    expect(resolveStreamSubject(old, model.subjectDetail).episodeCount, 11);
    final resolved = local.resolveSubject(old, BangumiSubjectDetail(subjectId: 8, eps: 1));
    expect(resolved.episodeCount, 11);
    expect(streamSingleFeature(model, resolved.episodeCount, movie: false), isFalse);
    expect(streamSingleFeature(model, resolved.episodeCount, movie: true), isFalse);
    expect(streamSingleFeature(model, 1, movie: false), isTrue);
    expect(local.resolveSubject(const BangumiSubjectCandidate(
        id: 9, name: name, nameCn: '', episodeCount: 1), null).episodeCount, 1);
  });
  for (final (movie, seconds, bound, manual) in [
    (false, 5400, true, false), (false, 2699, true, false), (false, 5400, true, true),
    (true, 3000, false, false), (true, 5400, false, false),
  ]) {
    final scenario = movie ? 'R4-P1-03 film duration' : 'R3-P1-03 bound TV';
    for (final delayed in [false, if (!manual) true]) {
      test('$scenario $seconds manual=$manual delayed=$delayed', () async {
        final remote = catalogue(shows: [tv, film], single: true, duration: movie ? 3000 : null);
        final pipeline = VelaDanmakuPipeline(sidecarClient: remote);
        addTearDown(pipeline.dispose);
        final cache = InMemoryDanmakuBindingCacheStore();
        if (bound) await cache.put(binding(remote, tv, '第1话', manual: manual));
        final identity = MediaEpisodeIdentity(episodeKey: 's01e01', episodeIndex: 1,
            episodeNumber: 1, series: const MediaIdentity(canonicalId: 'bangumi:8', title: name, bangumiId: 8));
        final item = MediaItem(id: 'bangumi:8', providerId: 'stream-rule:queue',
            kind: MediaSourceKind.communityExtension, displayTitle: name, locator: 'vela-stream://work/1',
            episodeIdentity: identity, metadata: {'originalTitle': name, 'year': '2022',
              'mainEpisodeCount': '1', 'isMovie': '$movie', 'singleFeature': 'true', 'catalogComplete': 'true'});
        final video = PlaybackState(status: PlaybackStatus.playing,
            currentUri: item.locator, duration: Duration(seconds: seconds));
        final opening = PlaybackState(status: PlaybackStatus.playing,
            currentUri: item.locator, duration: Duration.zero);
        var missed = false;
        final coordinator = DanmakuSessionCoordinator(danmakuPipeline: pipeline,
            mediaProvider: ControlCenterFakeMediaProvider(), bindingCache: cache, persistToDisk: false,
            readSession: () => (generation: 3, item: item, identity: identity, playback: delayed ? opening : video, visible: true),
            readDisplayInfo: (_, _) => null, readInterpolatedPosition: () => Duration.zero, seekTo: (_) async {},
            publishToast: (title, {subtitle, Object? kind}) {
              if (title == '未自动匹配到弹幕') missed = true;
            }, onChanged: () {});
        addTearDown(coordinator.dispose);
        coordinator.attach();
        coordinator.preloadStream(item, () => true);
        if (!bound) {
          final first = await remote.firstMatch.future.timeout(const Duration(seconds: 5));
          expect(first?.verifiedFeature, isTrue);
          expect(first?.episodeId, 201);
        }
        coordinator.onMediaOpening();
        if (!delayed) coordinator.onPlaybackSample(video);
        coordinator.loadForCurrent(item, 3);
        if (delayed) {
          await streamFixtures.wait(() => bound ? pipeline.lastRestoreDecision != null : coordinator.firstScreenRemoteRequestCount > 0);
          coordinator.onPlaybackSample(video, generation: 2);
          expect(pipeline.lastMatchedEpisodeId, isNull);
          coordinator.onPlaybackSample(video, generation: 3);
        }
        await streamFixtures.wait(() => pipeline.lastMatchedEpisodeId != null || missed);
        final expected = movie && seconds == 5400 ? null : manual || seconds < 2700 ? 101 : 201;
        expect(pipeline.lastMatchedEpisodeId, expected);
        if (manual) expect(remote.durations, isEmpty);
      });
    }
  }
}
