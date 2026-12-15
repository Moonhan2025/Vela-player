import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

http.Response _jsonUtf8(String body) => http.Response.bytes(
      utf8.encode(body),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    );

void main() {
  group('HttpBangumiSearchClient', () {
    test('a failed cover lookup is not a definitive miss', () async {
      final client = HttpBangumiSearchClient(client: MockClient((_) async =>
          http.Response('', 429, headers: {'retry-after': '1'})));
      final matcher = BangumiTitleMatcher(client: client);
      final info = await matcher.resolve(identityKey: 'a', rawPathOrFileName: 'Title.mkv',
          coverInspection: Completer<void>());
      expect(info.failureReason, 'bangumi_search_failed');
    });
    // Relevant fields from POST /v0/search/subjects, with other hits omitted.
    const witchHat = '''
      {"id":377130,"type":2,"name":"とんがり帽子のアトリエ","name_cn":"尖帽子的魔法工房",
       "images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/27/ff/377130_wDU1x.jpg"},
       "infobox":[{"key":"中文名","value":"尖帽子的魔法工房"},
         {"key":"别名","value":[{"v":"魔法帽的工作室"},{"v":"Atelier of Witch Hat"},
           {"v":"Witch Hat Atelier"},{"v":"Tongari Boushi no Atelier"}]}]}
    ''';
    const witchHunter = '''
      {"id":1951,"type":2,"name":"Witch Hunter ROBIN","name_cn":"魔女猎人罗宾",
       "images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/6a/50/1951_CIE4I.jpg"}}
    ''';
    const iceWall = '''
      {"id":535669,"type":2,"name":"氷の城壁","name_cn":"冰之城墙",
       "images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/93/8f/535669_4zoHG.jpg"},
       "infobox":[{"key":"别名","value":[{"v":"Koori no Jouheki"},{"v":"The Ramparts of Ice"}]}]}
    ''';
    const maskedRider = '''
      {"id":542203,"type":2,"name":"東島丹三郎は仮面ライダーになりたい","name_cn":"东岛丹三郎想成为假面骑士",
       "images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/58/51/542203_YYfsF.jpg"},
       "infobox":[{"key":"别名","value":[{"v":"東島ライダー"},
         {"v":"Toujima Tanzaburou wa Kamen Rider ni Naritai"},
         {"v":"Tojima Tanzaburo Wants to Be a Masked Rider"}]}]}
    ''';
    const rezero = '''
      {"id":547888,"type":2,"name":"Re:ゼロから始める異世界生活 4th season 喪失編",
       "name_cn":"Re：从零开始的异世界生活 第四季 丧失篇",
       "images":{"common":"https://lain.bgm.tv/r/400/pic/cover/l/8e/70/547888_46dnk.jpg"},
       "infobox":[{"key":"别名","value":[{"v":"Re:Zero kara Hajimeru Isekai Seikatsu 4th Season"},
         {"v":"Re:ZERO -Starting Life in Another World- Season 4"}]}]}
    ''';

    for (final (file, subject, id) in [
      ('Witch Hat Atelier 01.mkv', witchHat, 377130),
      ('Koori no Jouheki 01.mkv', iceWall, 535669),
      ('Toujima Tanzaburou wa Kamen Rider ni Naritai 01.mkv', maskedRider, 542203),
      ('ReZERO Starting Life in Another World S04E09.mkv', rezero, 547888),
    ]) {
      test('matches $file via Bangumi infobox and returns its cover', () async {
        final matcher = BangumiTitleMatcher(
          client: HttpBangumiSearchClient(
            client: MockClient((_) async =>
                _jsonUtf8('{"data":[$witchHunter,$subject]}')),
          ),
        );
        final result = await matcher.resolve(identityKey: file, rawPathOrFileName: file);
        expect(result.bangumiSubjectId, id);
        expect(result.confidence, greaterThanOrEqualTo(0.78));
        final raw = jsonDecode(subject) as Map<String, dynamic>;
        expect(result.coverUrl, raw['images']['common']);
      });
    }

    test('rejects Witch Hunter ROBIN and ReZERO from a different season', () async {
      final matcher = BangumiTitleMatcher(
        client: HttpBangumiSearchClient(
          client: MockClient((_) async => _jsonUtf8('{"data":[$witchHunter,$rezero]}')),
        ),
        minRequestInterval: Duration.zero,
      );
      for (final file in [
        'Witch Hat Atelier 01.mkv',
        'ReZERO Starting Life in Another World S01E09.mkv',
        'ReZERO Starting Life in Another World S03E09.mkv',
      ]) {
        final result = await matcher.resolve(identityKey: file, rawPathOrFileName: file);
        expect(result.source, DisplayTitleSource.filenameFallback);
        expect(result.coverUrl, isNull);
      }
    });

    test('merges supported infobox values and legacy aliases in order', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _jsonUtf8('''
          {"data":[{"id":1,"name":"Anime","name_cn":"动画",
           "aliases":[" Old title ",null,"Old title",""],
           "infobox":[null,{"key":" 英文名 ","value":" English title "},
             {"key":"中文名","value":"中文译名"},
             {"key":"别名","value":["ignored",{},{"v":8},{"v":" "},
               {"v":"Old title"},{"v":"Romanized title"},{"v":"English title"}]},
             {"key":"官方网站","value":"ignored"}]}]}
        ''')),
      );
      final result = (await client.searchAnime('Anime')).single;
      expect(result.aliases, ['Old title', 'English title', '中文译名', 'Romanized title']);
    });

    test('chooses the first valid cover in large, medium, common, grid order', () async {
      final images = [
        {'common': 'https://images.example/common.jpg', 'medium': 'https://images.example/medium.jpg'},
        {'common': 'file:///bad.jpg', 'medium': 'http://images.example/medium.jpg', 'large': 'https://images.example/large.jpg'},
        {'common': 'https://', 'medium': 2, 'large': 'https://images.example/large.jpg', 'grid': 'https://images.example/grid.jpg'},
        {'grid': 'https://images.example/grid.jpg'},
        {'common': '', 'grid': 'data:image/jpeg,abc'},
        null,
      ];
      var requests = 0;
      final client = HttpBangumiSearchClient(client: MockClient((_) async {
        requests++;
        return _jsonUtf8(jsonEncode({
          'data': [
            for (var i = 0; i < images.length; i++)
              {'id': i + 1, 'name': 'Anime', 'name_cn': '动画', 'images': images[i]},
          ],
        }));
      }));
      final results = await client.searchAnime('Anime');
      expect(requests, 1);
      expect(results.map((result) => result.coverUrl), [
        'https://images.example/medium.jpg',
        'https://images.example/large.jpg',
        'https://images.example/large.jpg',
        'https://images.example/grid.jpg',
        null,
        null,
      ]);
    });

    test('POSTs the clean keyword to /v0/search/subjects with anime filter',
        () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _jsonUtf8(jsonEncode(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{
                'id': 400602,
                'type': 2,
                'name': 'Sousou no Frieren',
                'name_cn': '葬送的芙莉莲',
              },
              <String, Object?>{
                'id': 1,
                'type': 2,
                'name': 'No Chinese Name',
                'name_cn': '',
              },
            ],
          }));
        }),
      );

      final results = await client.searchAnime('Sousou no Frieren');

      expect(captured, isNotNull);
      expect(captured!.method, 'POST');
      expect(captured!.url.host, 'api.bgm.tv');
      expect(captured!.url.path, '/v0/search/subjects');
      expect(captured!.headers['User-Agent'], contains('VelaPlayer/'));
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], 'Sousou no Frieren');
      expect(
        (body['filter'] as Map<String, Object?>)['type'],
        <int>[2],
      );

      expect(results, hasLength(2));
      expect(results.first.id, 400602);
      expect(results.first.nameCn, '葬送的芙莉莲');
      expect(results.first.type, 2);
    });

    test('transmits only the clean keyword, never path segments', () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _jsonUtf8('{"data":[]}');
        }),
      );
      await client.searchAnime('Frieren');
      expect(captured!.body, isNot(contains('/')));
      expect(captured!.body, isNot(contains(r'\')));
    });

    test('empty keyword never hits the network', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          fail('must not issue a request for an empty keyword');
        }),
      );
      expect(await client.searchAnime('   '), isEmpty);
    });

    test('non-200 responses degrade silently to an empty list', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async => http.Response('rate limited', 429)),
      );
      expect(await client.searchAnime('Frieren'), isEmpty);
    });

    test('network errors degrade silently to an empty list', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          throw http.ClientException('offline');
        }),
      );
      expect(await client.searchAnime('Frieren'), isEmpty);
    });

    test('timeouts degrade silently to an empty list', () async {
      final client = HttpBangumiSearchClient(
        timeout: const Duration(milliseconds: 20),
        client: MockClient((request) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return _jsonUtf8('{"data":[]}');
        }),
      );
      expect(await client.searchAnime('Frieren'), isEmpty);
    });

    test('malformed JSON and shapes degrade silently', () async {
      final badBodies = <String>['{{{', '[]', '{"data":{}}', '{"data":[7]}'];
      for (final body in badBodies) {
        final client = HttpBangumiSearchClient(
          client: MockClient((request) async => _jsonUtf8(body)),
        );
        expect(await client.searchAnime('Frieren'), isEmpty, reason: body);
      }
    });

    test('default timeout stays within the 5s contract', () {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async => _jsonUtf8('{"data":[]}')),
      );
      expect(client.timeout, lessThanOrEqualTo(const Duration(seconds: 5)));
    });

    test('rejects a 302 chain as soon as redirect headers arrive', () async {
      final body = StreamController<List<int>>();
      addTearDown(() => unawaited(body.close()));
      final requests = <String>[];
      final client = HttpBangumiSearchClient(
        timeout: const Duration(milliseconds: 50),
        client: MockClient.streaming((request, _) async {
          requests.add(request.url.path);
          expect(request.followRedirects, isFalse);
          return http.StreamedResponse(body.stream, 302, headers: {
            'location': '/v0/subjects/3281',
          });
        }),
      );

      final lookup = await client.lookupAnimeSubject(17981);

      expect(lookup.invalid, isTrue);
      expect(lookup.failureReason, 'bangumi_subject_redirect');
      expect(lookup.subject, isNull);
      expect(requests, ['/v0/subjects/17981']);
    });

    test('rejects a successful detail response with an alien subject ID', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _jsonUtf8(
          '{"id":3281,"type":2,"name":"Another Anime","name_cn":"Another Anime"}',
        )),
      );
      final lookup = await client.lookupAnimeSubject(17981);
      expect(lookup.invalid, isTrue);
      expect(lookup.failureReason, 'bangumi_subject_id_mismatch');
      expect(lookup.subject, isNull);
    });
  });
}
