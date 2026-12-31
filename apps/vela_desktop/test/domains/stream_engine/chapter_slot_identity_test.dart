import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';

import '../../stream_k1_v112_test.dart' show Http, Sniffer, imported, origin, rule;
import 'delimited_chapters_test.dart' show chapterRule, parseRoads, resolveChapter;

// Fixture API addresses the original slots, including the inaccessible second one.
// The returned media depends only on the request received from the resolver.
final class _SlotHost implements StreamRuleHttpClient {
  final requests = <String>[];

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request.uri.path);
    final parts = request.uri.pathSegments;
    final number = int.parse(parts.last) + (parts.first == 'episodeIndex' ? 1 : 0);
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        finalUri: request.uri,
        bodyText: jsonEncode({
          'data': {'url': '/episode-$number.mp4'},
        }),
      ),
    );
  }
}

const _adapter = StreamRuleAdapter();
const _html = '<root><section><a href="/a">01</a><a>hidden</a>'
    '<a href="/third">03</a></section></root>';

void main() {
  for (final variable in ['episodeIndex', 'episodeNumber', 'nid']) {
    final api = {'url': '/$variable/{$variable}', 'urlPath': 'data.url'};
    for (final xpath in [true, false]) {
      final compiled = imported({
        ...rule(api),
        if (!xpath) ...chapterRule({}),
      }).compiled!;
      for (final gap in [false, true]) {
        test('$variable xpath=$xpath gap=$gap selects 03', () async {
          final roads = xpath
              ? _adapter.parseChapterRoadsResponse(
                  compiled,
                  StreamRuleTransportResponse(
                    statusCode: 200,
                    bodyText: gap ? _html : _html.replaceFirst('<a>hidden', '<a href="/b">02'),
                  ),
                )
              : parseRoads(compiled, {'episodes': gap ? '01:/a##03:/third' : '01:/a#02:/b#03:/third'});
          final selected = gap ? 1 : 2;
          final chapter = roads.single.episodes[selected];
          expect(chapter.name, '03');
          expect(chapter.episodeIndex, selected);
          final host = _SlotHost();
          final browser = Sniffer();
          final result = await StreamRuleResolver(
            transport: host,
            approvedHosts: const ['example.invalid'],
            webViewSniffer: browser,
          ).resolve(
            rule: compiled,
            keyword: 'Season 2',
            workMatchIndex: StreamRuleCallbackWorkMatchIndex((items) => 0),
            chapterSelection: StreamRuleChapterSelection(roadIndex: 0, episodeIndex: selected),
            preloadedWorkItem: const StreamRuleSearchItem(name: 'Season 2', source: 's2'),
            preloadedChapterRoads: roads,
          );
          final media = result.lease?.consume().grant?.mediaUri;
          // ignore: avoid_print
          print('selected=03 wire=${host.requests} grant=$media status=${result.status}');
          if (gap) {
            expect(result.status, StreamRuleResolutionStatus.invalidSelection);
            expect(result.lease, isNull);
            expect(host.requests, isEmpty);
          } else {
            expect(result.status, StreamRuleResolutionStatus.ok);
            expect(result.lease!.chapterName, '03');
            expect(media, Uri.parse('$origin/episode-3.mp4'));
            expect(host.requests, ['/$variable/${variable == 'episodeIndex' ? 2 : 3}']);
          }
          expect(browser.calls, isEmpty);
          expect(browser.captures, 0);
        });
      }
    }
  }

  test('explicit nid and direct media survive gaps, ordinals restart per road', () async {
    final compiled = imported({
      ...chapterRule({}),
      ...rule({'url': '/watch/{nid}', 'urlPath': 'data.url'}),
    }).compiled!;
    final roads = parseRoads(compiled, {'episodes': '01:/a##03:/third?nid=37|01:/a#02:/b'});
    for (final (road, target) in [(0, '37'), (1, '2')]) {
      final http = Http([
        {'data': {'url': '/episode-$target.mp4'}},
      ]);
      final result = await resolveChapter(compiled, http, Sniffer(), roads: roads, road: road);
      expect(http.calls.single.uri.path, '/watch/$target');
      expect(result.lease!.consume().grant!.mediaUri.path, '/episode-$target.mp4');
    }
    final direct = imported(chapterRule({})).compiled!;
    final http = Http([]);
    final result = await resolveChapter(
      direct, http, Sniffer(),
      roads: parseRoads(direct, {'episodes': '01:/a##03:/third.mp4'}),
      road: 0,
    );
    expect(result.lease!.consume().grant!.mediaUri.path, '/third.mp4');
    expect(http.calls, isEmpty);
  });

  test('legacy XPath skips one entry and retains explicit extra nid and ID', () {
    Map<String, Object?> stage(String path) => {
      'url': '$origin/$path',
      'list': '//a',
      'fields': {'name': './text()', 'url': './@href', 'id': './@data-id', 'nid': './@data-nid'},
    };
    final compiled = imported({
      'name': 'Offline fields',
      'baseUrl': origin,
      'search': stage('search?q={keyword}'),
      'chapter': stage('chapters{detailPath}'),
      'play': stage('play{chapterPath}'),
    }).compiled!;
    final chapters = _adapter.parseChapterRoadsResponse(
      compiled,
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: _html.replaceFirst('href="/third"', 'href="/third" data-id="A3" data-nid="37"'),
      ),
    ).single.episodes;
    expect(chapters.map((e) => e.episodeIndex), [0, 1]);
    final variables = _adapter.episodeVariables('season2', chapters.last);
    expect(variables['nid'], '37');
    expect(variables['id'], 'A3');
    expect(variables.containsKey('episodeNumber'), isFalse);
    expect(variables.containsKey('episodeIndex'), isFalse);
    final request = _adapter.buildEpisodePageRequest(compiled, source: 'season2', chapter: chapters.last);
    // Existing compound URL templates encode the inserted path as one component.
    expect(request.uri, Uri.parse('$origin/play%2Fthird'));
    expect(request.uri.pathSegments, ['play/third']);
  });

  test('shifted first entry rejects implicit query, form and JSON body positions', () async {
    for (final request in [
      {'query': {'n': '{nid}'}},
      {'method': 'POST', 'bodyType': 'form', 'body': 'n={episodeNumber}'},
      {'method': 'POST', 'bodyType': 'json', 'body': '{"n":"{episodeIndex}"}'},
    ]) {
      final compiled = imported(chapterRule({
        'episodePage': {'url': '/lookup', ...request},
        'play': {'urlPath': 'data.url'},
      })).compiled!;
      final http = Http([]);
      final sniff = Sniffer();
      final result = await resolveChapter(
        compiled, http, sniff,
        roads: parseRoads(compiled, {'episodes': '##03:/third?nid='}),
        road: 0,
        episode: 0,
      );
      expect(result.status, StreamRuleResolutionStatus.invalidSelection);
      expect(http.calls, isEmpty);
      expect(sniff.calls, isEmpty);
      expect(result.lease, isNull);
    }
  });

  test('a qualified first alias missing episode 10 reports a recoverable mismatch', () async {
    final compiled = imported(rule({'url': '/watch/{nid}', 'urlPath': 'data.url'})).compiled!;
    final http = Http([
      '<root><article><a href="/work">星海 第二季</a></article></root>',
      '<root><section><a href="/9">第9集</a><a href="/11">第11集</a></section></root>',
    ]);
    final input = StreamEpisodeProbeInput(
      rules: [compiled],
      work: const StreamEpisodeQuery(
        aliases: ['星海 第二季', '其他 第二季'],
        seasonNumber: 2,
        episodeNumber: 10,
      ),
      episode: LogicalEpisodeKey('work', 'ep:10'),
      httpClient: http,
    );
    final source = StreamProbeSource(input, compiled);
    addTearDown(source.session.closeOwnedOnce);
    final result = await StreamEpisodeProbe(input, null).runProbe(source, StreamRequestCancellation());
    expect(result.match, isNull);
    expect(result.probe.businessFailure, StreamOpenBusinessFailure.wrongEpisode);
    expect(http.calls.map((r) => r.uri.path), ['/find', '/work']);
  });
}
