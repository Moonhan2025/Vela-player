import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/storage/stream_repository/validation.dart';

import '../../stream_k1_v112_test.dart' show Http, Sniffer, imported, importer, origin;
import 'delimited_chapters_test.dart' show chapterRule, parseRoads, resolveChapter;

const _selector = {'urlPath': 'data.media'};
const _url = '/resolve/@source/@episodeUrl';
const _page = {'url': _url};
const _data = {
  'names': 'empty|same|same',
  'episodes': ['', '01:/wrong#02:/chosen', '01:/other#02:/other'],
};
const _media = {
  'data': {'media': 'https://media.example.invalid/final.m3u8'},
};

Map<String, Object?> _dual(Object page, Object play) =>
    chapterRule({'episodePage': page, 'play': play});

void main() {
  for (final flat in [true, false]) {
    Map<String, Object?> payload([String? protocol]) => {
      if (flat) ..._dual(_page, _selector) else ...{
        'baseUrl': origin,
        'chapter': {'url': '/chapters', 'list': '//li', 'name': './a', 'result': './a/@href'},
        'play': {'url': '/play', 'list': '//source', 'name': './@label', 'result': './@src'},
      },
      'name': 'protobuf sample',
      'description': 'protobufHttp text',
      'search': {
        'request': {'url': '/find', 'protocol': ?protocol},
        'list': '//article',
        'name': './a/text()',
        'result': './a/@href',
      },
    };
    test('protocol words in metadata are harmless (flat=$flat)', () {
      expect(imported(payload()).compiled!.canResolve, isTrue);
    });
    for (final value in ['protobuf', 'protobufHttp', 'ProToBuF', 'PROTOBUFHTTP']) {
      for (final nested in [true, false]) {
        test('reject $value config (flat=$flat, nested=$nested)', () {
          final entry = imported(nested ? payload(value) : {...payload(), value: <String, Object?>{}});
          expect(entry.compiled, isNull);
          expect(entry.diagnostics.map((e) => e.code), contains('unsupported_protocol'));
        });
      }
    }
  }
  test('expanded payload and unsafe headers fail before transport', () async {
    for (final page in [
      {..._page, 'method': 'POST', 'bodyType': 'text', 'body': '{episodeUrl}' * 100},
      {
        ..._page,
        'headers': {'X-Video': '{vid}'},
      },
    ]) {
      final compiled = imported(_dual(page, _selector)).compiled!;
      final http = Http([]);
      final sniff = Sniffer();
      final raw = page.containsKey('body') ? '/${'a' * 800}' : '/watch?vid=unsafe%0d%0a';
      final roads = [
        StreamRuleChapterRoad(
          index: 1,
          number: 2,
          name: 'same',
          episodes: [StreamRuleChapter(name: '02', rawUrl: raw, url: Uri.parse(origin + raw))],
        ),
      ];
      final result = await resolveChapter(compiled, http, sniff, roads: roads, episode: 0);
      expect(result.ok, isFalse);
      expect(http.calls, isEmpty);
      expect(sniff.calls, isEmpty);
      expect(sniff.captures, 0);
    }
  });

  test('inline query values cannot silently override conflicting maps', () {
    final entry = imported(
      _dual(
        {'url': '/watch?episode=1'},
        {
          'request': {
            'query': {'episode': '2'},
          },
          ..._selector,
        },
      ),
    );
    expect(entry.compiled, isNull);
    expect(entry.diagnostics.first.code, 'invalid_play_api');
  });

  test('single play and explicit steps still make only declared calls', () async {
    for (final steps in [false, true]) {
      final compiled = imported(
        chapterRule({
          'play': steps
              ? {
                  'steps': [
                    {
                      'url': '/first',
                      'extract': {'keyId': 'value'},
                    },
                    {'url': '/second/{keyId}', ..._selector},
                  ],
                }
              : {'url': '/single', ..._selector},
        }),
      ).compiled!;
      final http = Http([
        if (steps) {'value': 'selected'},
        _media,
      ]);
      final sniff = Sniffer();
      final result = await resolveChapter(
        compiled,
        http,
        sniff,
        roads: parseRoads(compiled, _data),
      );
      expect(result.status, StreamRuleResolutionStatus.ok);
      expect(
        http.calls.map((r) => r.uri.path),
        steps ? ['/first', '/second/selected'] : ['/single'],
      );
      expect(sniff.calls, isEmpty);
    }
  });

  test('bad request keys, mismatched media types and combined limits are rejected', () {
    for (final request in <Map<Object, Object?>>[
      {1: 'ignored'},
      {
        'query': {1: 'ignored'},
      },
      {
        'headers': {1: 'ignored'},
      },
      {
        'method': 'POST',
        'bodyType': 'json',
        'body': {'x': 1},
        'headers': {'Content-Type': 'text/plain'},
      },
      {
        'headers': {for (var i = 0; i < 24; i++) 'X-$i': 'value'},
      },
      {
        'query': {for (var i = 0; i < 32; i++) 'p$i': i},
      },
    ]) {
      final page = {
        ..._page,
        'query': {'lang': 'zh'},
        'headers': {'Accept': 'application/json'},
      };
      expect(
        imported(_dual(page, {'request': request, ..._selector})).compiled,
        isNull,
        reason: '$request',
      );
    }
  });

  test('one GET for matching, empty, omitted or flat URL and selector-only forms', () async {
    for (final play in <Map<String, Object?>>[
      _selector,
      {
        'response': {'mediaUrlPath': 'data.media'},
      },
      {
        'request': {'url': '', ..._selector},
      },
      {
        'request': {'url': null},
        ..._selector,
      },
      {
        'request': {'url': _url},
        ..._selector,
      },
      {'url': _url, 'method': 'get', ..._selector},
      {
        'url': _url,
        'request': {'url': _url},
        ..._selector,
      },
    ]) {
      final entry = imported(_dual(_page, play));
      expect(entry.compiled, isNotNull, reason: '$play');
      final compiled = entry.compiled!;
      expect(compiled.preferHttpApi, isTrue);
      expect(compiled.requiresWebview, isFalse);
      final http = Http([_media]);
      final sniff = Sniffer();
      final result = await resolveChapter(
        compiled,
        http,
        sniff,
        roads: parseRoads(compiled, _data),
      );
      expect(result.status, StreamRuleResolutionStatus.ok);
      final request = http.calls.single;
      expect(request.method, 'GET');
      expect(request.uri.toString(), '$origin/resolve/s2/%2Fchosen');
      expect(request.body, isNull);
      expect(request.headers, isEmpty);
      expect(sniff.calls, isEmpty);
      expect(sniff.captures, 0);
      final grant = result.lease!.consume().grant!;
      expect(grant.kind, StreamMediaKind.hls);
      expect(grant.mediaUri.toString(), 'https://media.example.invalid/final.m3u8');
    }
  });

  test(
    'search selects the correct season, repeated road and episode after snapshot round trip',
    () async {
      final entry = imported({
        ..._dual(
          {
            ..._page,
            'method': 'get',
            'headers': {'X-Bangumi-App': 'client'},
            'query': {'lang': 'zh', 'episode': '@episodeNumber'},
          },
          {
            'request': {
              'method': 'GET',
              'query': {'lang': 'zh', 'road': '@roadNumber'},
              'headers': {'x-bangumi-app': 'client', 'Accept': 'application/json'},
            },
            'response': _selector,
          },
        ),
        'searchMode': 'api',
        'searchApiConfig': {
          'request': {
            'url': '/search',
            'query': {'q': '@keyword'},
          },
          'listPath': 'rows',
          'namePath': 'name',
          'sourcePath': 'id',
        },
      });
      expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
      final saved = streamValidatedTemplate(entry.rule!.toJson());
      final restored = importer.importPersistedJson(jsonEncode(saved)).entries.single;
      expect(restored.rule!.id, entry.rule!.id);
      for (final compiled in [entry.compiled!, restored.compiled!]) {
        final http = Http([
          {
            'rows': [
              {'name': 'Season 1', 'id': 's1'},
              {'name': 'Season 2', 'id': 's2'},
            ],
          },
          _data,
          _media,
        ]);
        final sniff = Sniffer();
        final result = await resolveChapter(compiled, http, sniff, search: true);
        expect(result.status, StreamRuleResolutionStatus.ok);
        expect(http.calls.map((r) => r.stage), [
          StreamRuleStageKind.search,
          StreamRuleStageKind.chapter,
          StreamRuleStageKind.play,
        ]);
        expect(http.calls[1].uri.toString(), '$origin/episodes?id=s2');
        final request = http.calls.last;
        expect(request.method, 'GET');
        expect(request.uri.toString(), '$origin/resolve/s2/%2Fchosen?lang=zh&episode=2&road=2');
        expect(request.headers.map((k, v) => MapEntry(k.toLowerCase(), v)), {
          'x-bangumi-app': 'client',
          'accept': 'application/json',
        });
        expect(request.headers, hasLength(2));
        expect(request.body, isNull);
        expect(sniff.calls, isEmpty);
        expect(sniff.captures, 0);
        final lease = result.lease!;
        expect((lease.workName, lease.roadName, lease.chapterName), ('Season 2', 'same', '02'));
        expect(
          lease.consume().grant!.mediaUri.toString(),
          'https://media.example.invalid/final.m3u8',
        );
      }
    },
  );

  test('POST inherits method, compares structured aliases and does not replay GET', () async {
    final entry = imported(
      _dual(
        {
          ..._page,
          'method': 'post',
          'bodyType': 'json',
          'charset': 'utf8',
          'headers': {'Content-Type': 'application/json'},
          'body': {
            'episode': '@episodeNumber',
            'ids': ['@source', 2],
          },
        },
        {
          ..._selector,
          'request': {
            'url': '',
            'contentType': 'application/json; charset=UTF-8',
            'requestCharset': 'UTF-8',
            'data': {
              'ids': ['@source', 2],
              'episode': '@episodeNumber',
            },
          },
        },
      ),
    );
    expect(entry.compiled, isNotNull, reason: entry.diagnostics.toString());
    final compiled = entry.compiled!;
    final sniff = Sniffer();
    final http = Http([_media]);
    final result = await resolveChapter(
      compiled,
      http,
      sniff,
      roads: StreamRuleAdapter.indexedRoads(parseRoads(compiled, _data)),
    );
    expect(result.status, StreamRuleResolutionStatus.ok);
    final request = http.calls.single;
    expect(request.method, 'POST');
    expect(request.uri.toString(), '$origin/resolve/s2/%2Fchosen');
    expect(request.headers, {'Content-Type': 'application/json'});
    expect(jsonDecode(request.bodyText!), {
      'episode': '2',
      'ids': ['s2', 2],
    });
    expect(sniff.calls, isEmpty);
    expect(sniff.captures, 0);
  });

  test('standalone POST page inherits chapter headers and remains a static page', () async {
    final entry = imported(
      chapterRule({
        'headers': {'Accept': 'text/html'},
        'request': {
          'url': '/episodes',
          'headers': {'X-Bangumi-App': 'client'},
        },
        'episodePage': {
          'url': '/watch/@source-@episodeNumber-@roadNumber.html',
          'method': 'POST',
          'bodyType': 'form',
          'body': {'episode': '@episodeUrl'},
        },
      }),
    ).compiled!;
    expect(entry.preferHttpApi, isFalse);
    final http = Http(['<video src="/chosen.mp4"></video>']);
    final sniff = Sniffer();
    final result = await resolveChapter(entry, http, sniff, roads: parseRoads(entry, _data));
    expect(result.status, StreamRuleResolutionStatus.ok);
    final request = http.calls.single;
    expect(request.uri.path, '/watch/s2-2-2.html');
    expect(request.method, 'POST');
    expect(request.headers['X-Bangumi-App'], 'client');
    expect(request.headers['Accept'], 'text/html');
    expect(request.bodyText, 'episode=%2Fchosen');
    expect(sniff.calls, isEmpty);
    expect(result.lease!.consume().grant!.mediaUri.path, '/chosen.mp4');
  });

  test('conflicting endpoints, execution fields and selectors are never guessed', () {
    for (final play in <Map<String, Object?>>[
      {'url': '/different'},
      {
        'url': _url,
        'request': {'url': '/other'},
      },
      {
        'request': {'url': '/other'},
      },
      {
        'request': {'timeout': 3},
      },
      {'request': null},
      {'steps': []},
      {'requests': []},
      {'timeout': 3},
      {
        'extract': {'foo': 'bar'},
      },
      {
        'response': {'path': 'different'},
      },
      {
        'response': {'unused': true},
      },
      {'response': []},
      {
        'method': 'GET',
        'request': {'method': 'POST'},
      },
      {
        'request': {'method': 'POST', 'bodyType': 'json', 'contentType': 'text'},
      },
      {
        'request': {
          'method': 'POST',
          'body': {'a': 1},
          'data': {'a': 2},
        },
      },
    ]) {
      final entry = imported(_dual(_page, {'request': <String, Object?>{}, ..._selector, ...play}));
      expect(entry.compiled, isNull, reason: '$play');
      expect(entry.diagnostics.first.code, 'invalid_play_api', reason: '$play');
    }
    final dupHeaderEntry = imported(_dual(_page, {
      ..._selector,
      'request': {
        'headers': {'Accept': 'a', 'accept': 'b'},
      },
    }));
    expect(dupHeaderEntry.compiled, isNull);
    expect(dupHeaderEntry.diagnostics.first.code, 'invalid_header');
    for (final (a, b) in <(Map<String, Object?>, Map<String, Object?>)>[
      ({'method': 'POST'}, {'method': 'GET'}),
      (
        {
          'query': {'id': 1},
        },
        {
          'query': {'id': '1'},
        },
      ),
      (
        {
          'headers': {'Accept': 'a'},
        },
        {
          'headers': {'accept': 'b'},
        },
      ),
      (
        {
          'method': 'POST',
          'body': {'x': 1},
        },
        {
          'data': {'x': 2},
        },
      ),
      ({'bodyType': 'json'}, {'contentType': 'form'}),
      ({'unused': true}, {}),
    ]) {
      expect(
        imported(_dual({..._page, ...a}, {..._selector, 'request': b})).diagnostics.first.code,
        'invalid_play_api',
      );
    }
    for (final key in ['playApi', 'playApiConfig']) {
      expect(
        imported({
          ..._dual(_page, _selector),
          key: {..._page, ..._selector},
        }).diagnostics.first.code,
        'invalid_play_api',
      );
    }
    expect(imported(_dual({}, _selector)).diagnostics.first.code, 'missing_request_url');
    expect(imported(_dual(_page, {})).diagnostics.first.code, 'missing_selector');
  });

  test('unsafe template authorities, encodings and unknown protocols fail at import', () {
    for (final url in [
      '@chapterUrl',
      '{episodeUrl}',
      '//evil.invalid/a',
      'http://example.invalid/a',
      'https://127.1/a',
      'https://2130706433/a',
      'https://@source/path',
      'https://x.invalid:@id/a',
      '@source://x.invalid/a',
      'https://user@x.invalid/a',
      '/p#@id',
      '/p%0a@id',
      '/%5cpath',
      '/%xx',
      '/p?token=bad',
    ]) {
      expect(
        imported(_dual({'url': url}, {'request': <String, Object?>{}, ..._selector})).compiled,
        isNull,
        reason: url,
      );
    }
    for (final value in ['protobuf', 'protobufHttp']) {
      for (final change in <Map<String, Object?>>[
        {value: <String, Object?>{}},
        {'playMode': value},
        {'chapterMode': value},
        {
          'chapterApiConfig': {
            'request': {'url': '/x', value: <String, Object?>{}},
            ...const {
              'format': 'nested',
              'episodesPath': 'rows',
              'episodeNamePath': 'name',
              'episodeUrlPath': 'url',
            },
          },
        },
        {
          'chapterApiConfig': {
            'request': {'url': '/x'},
            'format': 'nested',
            'episodesPath': 'rows',
            'episodeNamePath': 'name',
            'episodeUrlPath': 'url',
            'play': {
              'url': '/api',
              ..._selector,
              'response': {'format': value},
            },
          },
        },
      ]) {
        expect(
          imported({..._dual(_page, _selector), ...change}).compiled,
          isNull,
          reason: '$change',
        );
      }
      expect(
        imported(
          _dual(_page, {
            ..._selector,
            'request': {'bodyType': value},
          }),
        ).compiled,
        isNull,
      );
    }
  });

  test('header, selector, step and body budgets reject before dispatch', () {
    for (final header in ['Cookie', 'Authorization', 'X-API-Key', 'Host', 'X-Forwarded-For']) {
      expect(
        imported(
          _dual(_page, {
            ..._selector,
            'request': {
              'headers': {header: 'bad'},
            },
          }),
        ).compiled,
        isNull,
      );
    }
    for (final path in ['', 'a' * 513, 'a[', 'javascript:alert(1)']) {
      expect(imported(_dual(_page, {'urlPath': path})).compiled, isNull);
    }
    expect(
      imported(
        _dual(_page, {
          'request': {
            'query': {'secret_field': 'x'},
          },
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        _dual(_page, {
          'request': {
            'query': {'signature': 'x'},
          },
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        _dual(_page, {
          'request': {
            'body': {
              'nested': {'script': 'x'},
            },
          },
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        _dual(_page, {
          'request': {
            'body': {'x': 1},
          },
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        _dual(_page, {
          'request': {'charset': 'gbk'},
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        _dual(_page, {
          'request': {
            'headers': {for (var i = 0; i < 25; i++) 'X-$i': 'a'},
          },
          ..._selector,
        }),
      ).compiled,
      isNull,
    );
    expect(
      imported(
        chapterRule({
          'play': {
            'steps': List.filled(7, {..._page, ..._selector}),
          },
        }),
      ).compiled,
      isNull,
    );
  });
}
