import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

http.Response _jsonUtf8(String body) => http.Response.bytes(
      utf8.encode(body),
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    );

void main() {
  group('HttpBangumiSearchClient', () {
    test('chooses the first valid cover in common, medium, large, grid order', () async {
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
        'https://images.example/common.jpg',
        'http://images.example/medium.jpg',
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
  });
}
