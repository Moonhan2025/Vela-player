import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

const _tmdb = 'https://image.tmdb.org/t/p';
const _poster = '$_tmdb/w500/cover.jpg';
const _still = 'https://static.example/ep2.jpg';

http.Response _reply(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);

Future<Map<int, String>> _read(HttpBangumiSearchClient client, {
  int id = 1,
  int season = 2,
  Future<void>? abort,
}) => client.fetchEpisodeStills(
  id,
  seasonNumber: season,
  episodeCount: 12,
  catalogComplete: true,
  airDates: {for (var i = 1; i <= 12; i++) i: null},
  abortTrigger: abort,
);

Map<String, Object> _rows(String? Function(int) url, {int season = 2}) => {
  for (var n = 1; n <= 12; n++)
    '$n': {'episodeNumber': n, 'seasonNumber': season, 'image': url(n)},
};

void main() {
  late Directory directory;
  late BangumiDataFallbackClient fallback;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('still-identity-');
    final file = File.fromUri(directory.uri.resolve('data.json'));
    file.writeAsStringSync(jsonEncode({
      'items': [
        for (final id in [1, 2])
          {
            'type': 'tv',
            'title': 'Work $id',
            'sites': [
              {'site': 'bangumi', 'id': id},
              {'site': id == 1 ? 'mal' : 'anidb', 'id': '290'},
            ],
          },
      ],
    }));
    fallback = BangumiDataFallbackClient(cache: file);
  });
  tearDown(() => directory.deleteSync(recursive: true));

  for (final mode in ['cover', 'variants', 'unique', 'none', 'wrong', 'single', 'mixed', 'poster']) {
    test('12 undated episodes / $mode', () async {
      final calls = <String>[];
      String? image(int n) => switch (mode) {
        'cover' => _poster,
        'variants' => '$_tmdb/${n.isEven ? "original" : "w300"}/cover.jpg?v=$n#x',
        'none' => null,
        'single' => n == 2 ? _still : null,
        'mixed' => n == 2 ? _still : _poster,
        'poster' => n == 2 ? _poster : null,
        _ => 'https://static.example/ep$n.jpg',
      };
      final episodes = _rows(image, season: mode == 'wrong' ? 1 : 2);
      final client = HttpBangumiSearchClient(fallback: fallback, client: MockClient((request) async {
        calls.add(request.url.query);
        return _reply({
          'mappings': {'mal_id': 290, 'anidb_id': 290},
          if (mode == 'poster') 'images': [{'coverType': 'Poster', 'url': _poster}],
          'episodes': episodes,
        });
      }));
      final id = ['variants', 'single', 'wrong'].contains(mode) ? 2 : 1;
      final expected = {
        for (var n = 1; n <= 12; n++)
          if (mode == 'unique' || (['mixed', 'single'].contains(mode) && n == 2))
            n: 'https://static.example/ep$n.jpg',
      };
      final timer = Stopwatch()..start();
      final result = await _read(client, id: id);
      timer.stop();
      final hits = result.entries.where((e) => expected[e.key] == e.value).length;
      final keys = result.values.map((url) => url.contains('/cover.jpg') ? _poster : url).toSet();
      // ignore: avoid_print
      print('$mode total=12 available=${expected.length} hits=$hits output=${result.length} '
          'repeated=${result.length - keys.length} mismatch=${result.length - hits} '
          'requests=$calls mockUs=${timer.elapsedMicroseconds}');
      expect(calls, [id == 1 ? 'mal_id=290' : 'anidb_id=290']);
      expect(result, expected);
      expect(await _read(client, id: id), expected);
      expect(calls, hasLength(1));
    });
  }

  for (final special in ['SPECIAL', 'OVA']) {
    test('a TV catalogue cannot use a same-title $special', () async {
      var gets = 0;
      final client = HttpBangumiSearchClient(client: MockClient((request) async {
        if (request.method == 'GET') {
          gets++;
          return _reply({'episodes': _rows((n) => 'https://static.example/$n')});
        }
        return _reply({'data': {'Page': {'media': [
          {'id': 7, 'title': {'native': 'Work'}, 'format': special},
        ]}}});
      }));
      final result = await client.fetchEpisodeStills(7, name: 'Work', format: 'TV');
      expect(result, isEmpty);
      expect(gets, 0);
    });
  }

  test('one cancelled caller leaves a shared load alive, with independent projections', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final cancel = Completer<void>();
    var calls = 0;
    final client = HttpBangumiSearchClient(client: MockClient((request) async {
      if (request.url.host == 'api.bgm.tv') {
        return _reply({'id': 1, 'infobox': [
          {'key': 'MyAnimeList', 'value': 'https://myanimelist.net/anime/290'},
        ]});
      }
      calls++;
      if (!started.isCompleted) started.complete();
      await release.future;
      return _reply({'episodes': _rows((n) => 'https://static.example/ep$n.jpg')});
    }));
    await client.fetchSubjectDetail(1);
    final first = _read(client, abort: cancel.future);
    final second = _read(client);
    final third = _read(client, season: 3);
    await started.future;
    await Future<void>.delayed(Duration.zero);
    cancel.complete();
    release.complete();
    expect(await first, isEmpty);
    expect((await second)[2], _still);
    expect(await third, isEmpty);
    // ignore: avoid_print
    print('equivalent raw MAL lookups=3 requests=$calls');
    expect(calls, 1);
  });

  test('retiring a pending catalogue cannot publish its results', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    final client = HttpBangumiSearchClient(fallback: fallback, client: MockClient((request) async {
      final version = ++calls;
      if (!started.isCompleted) started.complete();
      await release.future;
      return _reply({
        'mappings': {'mal_id': 290},
        'episodes': _rows((n) => 'https://static.example/v$version/$n'),
      });
    }));
    final old = _read(client);
    await started.future;
    fallback.replaceOfflineEvidence(identityVersion: 2);
    release.complete();
    expect(await old, isEmpty);
    expect((await _read(client))[2], 'https://static.example/v2/2');
    expect(calls, 2);
  });

  test('repeated upstream stills stay excluded on disk replay', () async {
    var calls = 0;
    HttpBangumiSearchClient create() => HttpBangumiSearchClient(
      fallback: fallback,
      stillDirectory: Directory.fromUri(directory.uri.resolve('stills/')),
      client: MockClient((request) async {
        calls++;
        return _reply({
          'mappings': {'mal_id': 290},
          'episodes': _rows((n) => n == 2 ? _still : '$_poster#$n'),
        });
      }),
    );
    for (var i = 0; i < 2; i++) {
      expect(await _read(create()), {2: _still});
    }
    expect(calls, 1);
  });

  test('failure is retriable and a genuinely different image query survives', () async {
    var calls = 0;
    final client = HttpBangumiSearchClient(fallback: fallback, client: MockClient((request) async {
      if (++calls == 1) return http.Response('', 503);
      return _reply({
        'mappings': {'mal_id': 290},
        'episodes': _rows((n) => 'https://static.example/image?id=$n'),
      });
    }));
    expect(await _read(client), isEmpty);
    expect((await _read(client))[2], 'https://static.example/image?id=2');
    expect(calls, 2);
  });

  test('a cancelled last reader cannot poison the next request', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final cancel = Completer<void>();
    var calls = 0;
    final client = HttpBangumiSearchClient(fallback: fallback, client: MockClient((request) async {
      final version = ++calls;
      if (version == 1) {
        started.complete();
        await release.future;
      }
      return _reply({
        'mappings': {'mal_id': 290},
        'episodes': _rows((n) => 'https://static.example/v$version/$n'),
      });
    }));
    final old = _read(client, abort: cancel.future);
    await started.future;
    cancel.complete();
    try {
      expect(await old, isEmpty);
      expect((await _read(client))[2], 'https://static.example/v2/2');
    } finally {
      release.complete();
    }
    expect((await _read(client))[2], 'https://static.example/v2/2');
    expect(calls, 2);
  });

  test('numeric keys cannot turn explicit SP or OVA rows into main episodes', () async {
    final client = HttpBangumiSearchClient(fallback: fallback, client: MockClient((request) async {
      return _reply({
        'mappings': {'mal_id': 290},
        'episodes': {
          '1': {'image': _still, 'seasonNumber': 2, 'episodeType': 'SP'},
          '2': {'image': _poster, 'seasonNumber': 2, 'type': 'OVA'},
        },
      });
    }));
    expect(await client.fetchEpisodeStills(1, seasonNumber: 2), isEmpty);
  });
}
