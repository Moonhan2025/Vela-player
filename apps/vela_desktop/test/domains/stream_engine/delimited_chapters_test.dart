import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import '../../stream_k1_v112_test.dart' show Http, imported, origin, rule;

const delimited = <String, Object?>{
  'request': {
    'url': '/episodes',
    'query': {'id': '@source'},
  },
  'format': 'delimited',
  'roadNamesPath': 'names',
  'roadEpisodesPath': 'episodes',
  'roadSeparator': '|',
  'episodeSeparator': '#',
  'fieldSeparator': ':',
};

Map<String, Object?> chapterRule(Map<String, Object?> changes, {bool browser = true}) => {
  ...rule(),
  'useWebview': browser,
  'chapterMode': 'api',
  'chapterApiConfig': {...delimited, ...changes},
};

final class _Browser extends StreamWebViewSniffer {
  final pages = <Uri>[];
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    pages.add(request.url);
    return const WebViewSniffResult.found(
      mediaUrl: '$origin/browser.mp4',
      mediaKind: StreamMediaKind.mp4,
    );
  }

  @override
  Future<void> cancelSession(String sessionId) async {}
  @override
  Future<bool> showChallengeWindow(String sessionId) async => false;
  @override
  Future<void> hideChallengeWindow(String sessionId) async {}
}

Future<StreamRuleResolutionResult> resolveChapter(
  CompiledStreamRule compiled,
  Http http,
  StreamWebViewSniffer browser, {
  List<StreamRuleChapterRoad>? roads,
  int road = 1,
  int episode = 1,
  bool search = false,
}) =>
    StreamRuleResolver(
      transport: http,
      approvedHosts: const ['example.invalid'],
      webViewSniffer: browser,
    ).resolve(
      rule: compiled,
      keyword: 'Season 2',
      workMatchIndex: StreamRuleCallbackWorkMatchIndex(
        (items) => items.indexWhere((item) => item.name == 'Season 2'),
      ),
      chapterSelection: StreamRuleChapterSelection(roadIndex: road, episodeIndex: episode),
      preloadedWorkItem: search ? null : const StreamRuleSearchItem(name: 'Season 2', source: 's2'),
      preloadedChapterRoads: roads,
    );

List<StreamRuleChapterRoad> parseRoads(
  CompiledStreamRule compiled,
  Object data, {
  StreamRuleAdapter adapter = const StreamRuleAdapter(),
}) => adapter.parseChapterRoadsResponse(
  compiled,
  StreamRuleTransportResponse(statusCode: 200, bodyText: jsonEncode(data)),
);

void main() {
  final compiled = imported(chapterRule({})).compiled!;
  Matcher code(String value) =>
      throwsA(isA<StreamRuleFormatException>().having((e) => e.code, 'code', value));
  test('reject ambiguous layouts, non-string methods and invalid separators', () {
    for (final fields in <Map<String, Object?>>[
      {'episodeSeparator': '|'},
      {'roadSeparator': ':'},
      {'fieldSeparator': '#'},
      {'roadSeparator': ''},
      {'fieldSeparator': 3},
      {'episodeSeparator': 'a' * 17},
      {'episodesPath': 'rows'},
      {'episodeUrlTemplate': '/p/{id}'},
      {
        'format': 'nested',
        'episodesPath': 'rows',
        'episodeNamePath': 'name',
        'episodeUrlPath': 'url',
      },
      {
        'request': {'url': '/ep', 'method': 1},
      },
      {
        'request': {'url': '/ep', 'method': 'PATCH'},
      },
      {
        'request': {
          'url': '/ep',
          'query': {'k': <Object>[]},
        },
      },
      {
        'request': {
          'url': '/ep',
          'query': {for (var i = 0; i < 33; i++) 'k$i': i},
        },
      },
    ]) {
      expect(imported(chapterRule(fields)).compiled, isNull, reason: '$fields');
    }
  });

  test('arrays stay ordered and repetitions, empty roads and URL colons survive', () {
    final roads = parseRoads(compiled, {
      'names': [null, 'same', 'same'],
      'episodes': ['', '01:/a#01:https://example.invalid/b:c', '01:/c', '01:/d'],
    });
    expect(roads.map((r) => r.index), [1, 2, 3]);
    expect(roads.map((r) => r.name), ['same', 'same', '']);
    expect(roads.first.episodes.map((e) => e.name), ['01', '01']);
    final episode = roads.first.episodes.last;
    expect((episode.roadIndex, episode.roadNumber, episode.episodeIndex), (1, 2, 1));
    expect(episode.url.toString(), '$origin/b:c');
    expect(StreamRuleAdapter.indexedRoads(roads).first.episodes, isEmpty);
    final legacy = imported(chapterRule({'roadSeparator': r'$$$', 'fieldSeparator': r'$'}))
        .compiled!;
    expect(parseRoads(legacy, {'episodes': r'1$/a$$$2$/b'}).last.episodes.single.rawUrl, '/b');
  });

  test('a JSON array field differs from a selector yielding multiple values', () {
    final many = imported(chapterRule({'roadEpisodesPath': 'rows[*].episodes'})).compiled!;
    expect(
      () => parseRoads(many, {
        'rows': [
          {'episodes': '1:/a'},
          {'episodes': '1:/b'},
        ],
      }),
      code('invalid_field'),
    );
    expect(() => parseRoads(compiled, {}), code('missing_field'));
    for (final value in <Object>[
      {},
      42,
      false,
      [
        {'x': '1:/a'},
      ],
      [
        ['1:/a'],
      ],
      [1],
    ]) {
      expect(() => parseRoads(compiled, {'episodes': value}), code('invalid_field'));
      expect(
        () => parseRoads(compiled, {'names': value, 'episodes': '1:/a'}),
        code('invalid_field'),
      );
    }
    expect(
      () => parseRoads(compiled, {
        'episodes': [null],
      }),
      code('invalid_field'),
    );
  });

  test('only standalone paths or URLs may omit the field separator', () {
    for (final value in ['/watch/1', './watch/1', 'https://example.invalid/watch/1']) {
      final ep = parseRoads(compiled, {'episodes': value}).single.episodes.single;
      expect(ep.rawUrl, value);
      expect(ep.url, Uri.parse('$origin/watch/1'));
    }
    for (final value in ['Episode 2', 'title', '01', ':/watch', '01:', 'javascript:alert(1)']) {
      expect(() => parseRoads(compiled, {'episodes': value}), throwsFormatException, reason: value);
    }
  });

  test('reject credentials, fragments, malformed encodings and unsafe destinations', () {
    final entry = imported(chapterRule({'episodeSeparator': ';'})).compiled!;
    for (final value in [
      '/p#frag',
      '/?token=bad',
      '/%0a',
      '/%5c',
      '/%xx',
      '//other.invalid/a',
      'https://user@example.invalid/p',
      'http://example.invalid/a',
      'https://127.1/x',
      'https://2130706433/p',
    ]) {
      expect(() => parseRoads(entry, {'episodes': '01:$value'}), code('unsafe_url'), reason: value);
    }
  });

  test('bounded literal splitting refuses dense empty segments and partial lists', () {
    for (final value in [
      '|' * 100000,
      '#' * 100000,
      List.filled(1001, '1:/a'),
      List.filled(1001, '1:/a').join('#'),
    ]) {
      expect(() => parseRoads(compiled, {'episodes': value}), code('too_many_chapters'));
    }
    expect(
      () => parseRoads(compiled, {
        'episodes': '1:/a#2:/b|3:/c',
      }, adapter: const StreamRuleAdapter(maxChapters: 2)),
      code('too_many_chapters'),
    );
    expect(() => parseRoads(compiled, {'episodes': '${'x' * 2049}:/a'}), code('text_too_long'));
    expect(
      parseRoads(compiled, {'episodes': List.filled(1000, '1:/a').join('#')}).single.episodes,
      hasLength(1000),
    );
  });

  test('the response limits are enforced before chapter splitting', () {
    const data = {'episodes': '01:/a'};
    expect(
      () => parseRoads(compiled, data, adapter: const StreamRuleAdapter(maxResponseBytes: 8)),
      throwsFormatException,
    );
    expect(
      () => parseRoads(compiled, data, adapter: const StreamRuleAdapter(maxJsonDepth: 1)),
      code('json_depth_exceeded'),
    );
    expect(
      () => parseRoads(compiled, data, adapter: const StreamRuleAdapter(maxResponseNodes: 1)),
      code('json_node_limit'),
    );
  });

  test('preload never falls through a filtered road or an absent episode', () async {
    final roads = parseRoads(compiled, {'episodes': '|01:/first|01:/second#02:/other'});
    final http = Http([]);
    final sniff = _Browser();
    for (final (road, episode) in [(0, 0), (1, 1)]) {
      final result = await resolveChapter(
        compiled,
        http,
        sniff,
        roads: roads,
        road: road,
        episode: episode,
      );
      expect(result.status, StreamRuleResolutionStatus.invalidSelection);
    }
    expect(http.calls, isEmpty);
    expect(sniff.pages, isEmpty);
  });

  for (final (target, browser, expected, kind) in [
    ('/chosen.mp4', true, '/chosen.mp4', StreamMediaKind.mp4),
    ('/chosen.m3u8', false, '/chosen.m3u8', StreamMediaKind.hls),
    ('/page', true, '/browser.mp4', StreamMediaKind.mp4),
    ('/page', false, '/static.mp4', StreamMediaKind.mp4),
  ]) {
    test('default chapter stage resolves $target with WebView=$browser', () async {
      final entry = imported(chapterRule({}, browser: browser)).compiled!;
      expect(entry.stages[StreamRuleStageKind.play]!.urlTemplate, '{chapterUrl}');
      expect(entry.requiresWebview, browser);
      final http = Http([
        {'names': 'empty|same|same', 'episodes': '|01:/wrong#02:$target|02:/other'},
        '<video src="/static.mp4"></video>',
      ]);
      final sniff = _Browser();
      final result = await resolveChapter(entry, http, sniff);
      expect(result.status, StreamRuleResolutionStatus.ok);
      expect(result.lease!.chapterName, '02');
      final grant = result.lease!.consume().grant!;
      expect(grant.mediaUri, Uri.parse('$origin$expected'));
      expect(grant.kind, kind);
      expect(http.calls.map((r) => r.uri.toString()), [
        '$origin/episodes?id=s2',
        if (expected == '/static.mp4') '$origin/page',
      ]);
      expect(sniff.pages, [if (expected == '/browser.mp4') Uri.parse('$origin/page')]);
    });
  }

  test('preloaded unapproved direct media never reaches HTTP or browser', () async {
    final http = Http([]);
    final sniff = _Browser();
    final roads = parseRoads(compiled, {'episodes': '|1:/a#2:https://other.invalid/foreign.mp4'});
    final result = await resolveChapter(compiled, http, sniff, roads: roads);
    expect(result.ok, isFalse);
    expect(result.lease, isNull);
    expect(http.calls, isEmpty);
    expect(sniff.pages, isEmpty);
  });
}
