import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

const DanmuServer endpoint = (url: 'https://first.invalid', label: 'first');

void main() {
  test('old import exposes all models and preserves partial vs final order', () async {
    const episode = DanmuEpisodeInfo(
      episodeId: 7, episodeTitle: 'Seven', episodeNumber: '7',
    );
    const match = DanmuMatchFetchResult(
      label: 'Seven',
      episodeId: 7,
      comments: [],
      serverUrl: 'https://second.invalid',
      serverLabel: 'second',
    );
    expect(match.episodeId, episode.episodeId);
    final first = Completer<http.Response>();
    http.Response response() => http.Response(
      '{"animes":[{"animeId":7,"animeTitle":"Seven"}]}', 200,
    );
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint.url,
      serverEndpoints: [(url: match.serverUrl, label: match.serverLabel)],
      httpClient: MockClient((request) async {
        if (request.url.host == 'first.invalid') return first.future;
        return response();
      }),
    );
    addTearDown(client.dispose);
    final batches = <DanmuAnimeSearchResult>[];
    final results = await client.searchAnime('Seven', onPartialResults: (batch) {
      batches.addAll(batch);
      if (!first.isCompleted) first.complete(response());
    });
    expect(batches.map((e) => e.serverUrl), [match.serverUrl, endpoint.url]);
    expect(results.map((e) => e.serverUrl), [endpoint.url, match.serverUrl]);
  });

  for (final (status, body, opens) in [
    (200, '{"animes":{}}', false),
    (200, 'broken-json', true),
    (404, 'broken-json', false),
    (503, 'broken-json', true),
  ]) {
    test('search $status $body returns no batch, circuit open = $opens', () async {
      final client = DanmuApiSidecarClient(
        baseEndpoint: endpoint.url,
        circuitFailureThreshold: 1,
        httpClient: MockClient((_) async => http.Response(body, status)),
      );
      addTearDown(client.dispose);
      final batches = <List<DanmuAnimeSearchResult>>[];
      expect(await client.searchAnime('Seven', onPartialResults: batches.add), isEmpty);
      expect(batches, isEmpty);
      expect(client.isServerCircuitOpen(endpoint.url), opens);
    });
  }

  test('transport strips request and response details from failures', () async {
    const marker = 'private-sentinel';
    for (final (failure, expected) in <(Object, Matcher)>[
      (http.Response(marker, 503), isA<http.ClientException>()
          .having((e) => e.message, 'status', 'HTTP 503')),
      (http.Response(marker, 200), isA<FormatException>()),
      (http.ClientException(marker), isA<http.ClientException>()),
      (const SocketException(marker), isA<http.ClientException>()),
      (TimeoutException(marker), isA<TimeoutException>()),
    ]) {
      final client = MockClient((_) async {
        if (failure is http.Response) return failure;
        throw failure;
      });
      addTearDown(client.close);
      await expectLater(
        DanmuApiTransport(client).searchAnimeOn(
          endpoint, marker, timeout: const Duration(seconds: 1),
        ),
        throwsA(allOf(
          expected,
          predicate<Object>((e) => !e.toString().contains(marker)),
        )),
      );
    }
  });

  test('match POST keeps JSON headers, hash evidence and two-result limit', () async {
    late http.Request sent;
    final client = MockClient((request) async {
      sent = request;
      return http.Response(
        '{"isMatched":true,"matches":['
        '{"episodeId":1,"animeId":" 42 ","matchType":"hash"},'
        '{"episodeId":2},{"episodeId":3}]}', 200,
      );
    });
    addTearDown(client.close);
    const body = {'matchMode': 'hashAndFileName'};
    final matches = await DanmuApiTransport(client).matchOnServer(
      endpoint, body, timeout: const Duration(seconds: 1),
    );
    expect(sent.method, 'POST');
    expect(sent.url.path, '/api/v2/match');
    expect(sent.headers['content-type'], startsWith('application/json'));
    expect(jsonDecode(sent.body), body);
    expect(matches.map((e) => e.episodeId), [1, 2]);
    expect(matches.first.bangumiId, 42);
    expect(matches.first.hasHashMatch, isTrue);
  });

  test('keyword cap preserves aliases and season hints for scoring', () {
    final plan = DanmuSearchTerms.buildSearchPlan(
      'Orbit', 'Orbit S02E03.mkv', ['  ', 'Alpha', 'ALPHA', 'Beta', 'Gamma', 'Delta'],
    );
    expect(plan.tier1, ['Alpha', 'Orbit', 'Beta', 'Gamma']);
    expect(plan.tier2, isEmpty);
    expect(plan.queryAliases, ['Alpha', 'Beta', 'Gamma', 'Delta', 'Orbit']);
    expect(plan.scoringQueryTitle, 'Orbit S2');
    expect(DanmuSearchTerms.seasonOf('Orbit 第二十一季'), 21);
    expect(DanmuSearchTerms.baseTitleOf('【HD】 Orbit 第二季（字幕）'), 'orbit');
  });
}
