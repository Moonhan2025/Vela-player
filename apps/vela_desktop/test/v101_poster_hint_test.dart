import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  const prefix = 'https://assets.anixplayer.net/image/poster';
  const hash = '0123456789abcdef0123456789abcdef';
  const poster = '$prefix/medium/42-$hash.jpg';
  const title = 'Orbit(2025)【TV动画】from dandan';

  Future<DanmuMatchFetchResult?> resolve({
    Object? imageUrl = poster,
    String endpoint = 'http://localhost',
    String provider = 'dandan',
    String catalogueTitle = title,
    int animeId = 42,
    int number = 3,
    bool direct = false,
    bool empty = false,
  }) async {
    final calls = <String>[];
    final anime = {
      'animeId': animeId,
      'animeTitle': catalogueTitle,
      'imageUrl': imageUrl,
      if (!direct) ...{
        'bangumiId': '42',
        'episodeCount': 12,
        'source': provider,
      },
    };
    final episode = {
      'episodeId': 10009,
      'episodeNumber': number,
      'episodeTitle': '第$number话',
    };
    http.Response json(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      httpClient: MockClient((request) async {
        final path = request.url.path;
        calls.add(path);
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [if (!direct) anime],
          });
        }
        if (path.endsWith('/bangumi/42')) {
          return json({
            'bangumi': {
              'episodes': [episode],
            },
          });
        }
        if (path.endsWith('/match')) {
          return json({
            'isMatched': direct,
            'matches': [
              if (direct) {...anime, ...episode},
            ],
          });
        }
        if (path.endsWith('/comment/10009')) {
          return json({
            'comments': [
              if (!empty) {'p': '1,1,16777215', 'm': 'hello'},
            ],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    final result = await client.matchAndFetch(
      sourceId: 'qa',
      fileName: 'Orbit.mkv',
      fallbackTitle: 'Orbit',
      fallbackEpisodeNumber: 3,
    );
    expect(calls.where((path) => path.contains('/image/')), isEmpty);
    expect(
      calls.where((path) => path.contains('/comment/')).length,
      number == 3 ? 1 : 0,
    );
    return result;
  }

  for (final direct in [false, true]) {
    test('verified primary passes its own poster (direct $direct)', () async {
      final result = await resolve(direct: direct);
      expect(result?.episodeId, 10009);
      expect(result?.posterHintUrl, poster);
    });

    test(
      'no hint from a remote, empty or wrong episode (direct $direct)',
      () async {
        final remote = await resolve(
          direct: direct,
          endpoint: 'https://catalog.invalid',
        );
        expect(remote?.episodeId, 10009);
        expect(remote?.posterHintUrl, isNull);
        expect(await resolve(direct: direct, empty: true), isNull);
        expect(await resolve(direct: direct, number: 4), isNull);
      },
    );
  }

  test('untrusted poster cannot alter a valid comment match', () async {
    for (final url in [
      null,
      12,
      '$prefix/medium/99-$hash.jpg',
      '$prefix/medium/42-abc.jpg',
      '$prefix/avatar/42-$hash.jpg',
      '$poster?sig=private',
      '$poster#fragment',
      '$poster\n',
      poster.replaceFirst('https:', 'http:'),
      poster.replaceFirst('net/', 'net:443/'),
      poster.replaceFirst('net/', 'net.example.com/'),
      poster.replaceFirst('net/', 'net@localhost/'),
      poster.replaceFirst('net/', 'net/auth/../'),
    ]) {
      final result = await resolve(imageUrl: url);
      expect(result?.episodeId, 10009);
      expect(result?.posterHintUrl, isNull, reason: '$url');
    }
    for (final result in [
      await resolve(animeId: 43),
      await resolve(provider: 'other'),
      await resolve(catalogueTitle: 'Orbit(2025)【TV动画】from other'),
    ]) {
      expect(result?.episodeId, 10009);
      expect(result?.posterHintUrl, isNull);
    }
  });
}
