import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  const name = '石纪元 科学与未来 第3部分';
  final calls = <int>[];
  final twelve = [for (var n = 1; n <= 12; n++) '【dandan】 第$n话'];
  final withCredits = [...twelve, '【dandan】 C1 Opening', '【dandan】 C2 Ending'];

  Future<int?> absolute(
    int number,
    List<(String, int, List<String>)> catalog, {
    String? fileName,
  }) async {
    calls.clear();
    http.Response json(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://catalog.invalid',
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final id = int.tryParse(request.url.pathSegments.last);
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              for (final (i, (title, count, _)) in catalog.indexed)
                {
                  'animeId': i + 1,
                  'animeTitle': 'Show $title【TV动画】from dandan',
                  'episodeCount': count,
                },
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          return json({
            'bangumi': {
              'episodes': [
                for (final (i, label) in catalog[id! - 1].$3.indexed)
                  {
                    'episodeId': id * 100 + i + 1,
                    'episodeNumber': '${i + 1}',
                    'episodeTitle': label,
                  },
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          calls.add(id!);
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': 'ok'},
            ],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    final hit = await client.matchAndFetch(
      sourceId: 'qa',
      fileName: fileName ?? 'Show [$number].mkv',
      fallbackTitle: 'Show',
      fallbackEpisodeNumber: number,
    );
    return hit?.episodeId;
  }

  for (final (episode, expected) in [(25, 301), (29, 305)]) {
    test('absolute E$episode skips credits in both preceding parts', () async {
      expect(await absolute(episode, [
        ('Part 1', 14, withCredits),
        ('Part 2', 14, withCredits),
        ('Part 3', 12, twelve),
      ]), expected);
      expect(calls, [expected]);
    });
  }

  test('season offsets and direct matches exclude credits and specials', () async {
    for (final declared in [12, 16]) {
      expect(await absolute(13, [
        ('S1', declared, [...withCredits, 'SP1 Bonus', '【dandan】 S2 Extra']),
        ('S2', 12, twelve),
      ]), 201);
      expect(calls, [201]);
    }
  });

  test('missing or contradictory earlier parts cannot justify an offset', () async {
    for (final labels in [
      <String>[],
      twelve.take(11).toList(),
      [...twelve.take(11), '【dandan】 第1话'],
    ]) {
      expect(await absolute(25, [
        ('Part 1', 12, labels),
        ('Part 2', 12, twelve),
        ('Part 3', 12, twelve),
      ]), isNull);
      expect(calls, isEmpty);
    }
  });

  test('different verified lengths of a previous part block the offset', () async {
    expect(await absolute(25, [
      ('Part 1', 14, withCredits),
      ('Part 1', 11, twelve.take(11).toList()),
      ('Part 2', 12, twelve),
      ('Part 3', 12, twelve),
    ]), isNull);
    expect(calls, isEmpty);
  });

  test('a missing first season cannot make local S2E01 absolute', () async {
    expect(await absolute(1, [('S2', 12, twelve)]), isNull);
    expect(calls, isEmpty);
    expect(await absolute(1, [('S2', 12, twelve)], fileName: 'Show S02E01.mkv'), 101);
  });

  test('S2 alone can identify a unique absolute label in a longer season', () async {
    expect(await absolute(13, [
      ('S2', 13, [for (var n = 13; n <= 25; n++) '第$n话']),
    ]), 101);
    expect(calls, [101]);
  });

  const releaseFile = '[orion origin] Dr.Stone Science Future [25] [1080p] [H265 AAC] [CHS_JPN].mp4';
  const mirror = 'Ｄｒ．ＳＴＯＮＥ 石纪元 第4季(2025)【动漫】from 360';
  Future<int?> load({
    int year = 2026,
    String title = name,
    int count = 13,
    bool gap = false,
    bool custom = false,
    bool duplicate = false,
    bool misplaced = false,
    bool missingAbsolute = false,
    bool prior = false,
    bool emptyPeer = false,
    bool bareFile = false,
    bool noPeer = false,
    bool repeatLabel = false,
    bool release = false,
    bool seriesBound = false,
    bool englishOnly = false,
    String first = 'STONE TO SPACE',
    String second = 'UNKNOWN KNOWN',
  }) async {
    calls.clear();
    http.Response json(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://localhost',
      launcherPath: 'managed',
      parentEnvironmentOverride: {if (custom) 'SOURCE_ORDER': 'animeko,dandan'},
      httpClient: MockClient((req) async {
        final p = req.url.path;
        final id = req.url.pathSegments.last;
        if (p.endsWith('/search/anime')) {
          return json({
            'animes': [
              if (release)
                {
                  'animeId': 256125,
                  'episodeCount': 48,
                  'animeTitle': mirror,
                  'aliases': ['Dr.Stone Science Future', '石纪元 科学与未来'],
                },
              {
                'animeId': 1,
                'episodeCount': 13,
                'animeTitle': '$name(2026)【TV动画】from animeko',
                if (release)
                  'aliases': ['Dr. STONE: SCIENCE FUTURE Part 3', '石纪元 第四季 第3部分']
                else if (bareFile) 'aliases': ['Dr.Stone Science Future'],
              },
              for (var n in [if (!noPeer) 2, if (duplicate) 3])
                {
                  'animeId': n,
                  'episodeCount': count + 2,
                  'animeTitle': '$title($year)【TV动画】from dandan',
                  if (release) 'aliases': ['Dr. Stone: Science Future (2026)'],
                },
              if (prior)
                {
                  'animeId': 'ss80512',
                  'episodeCount': 24,
                  'animeTitle': '石纪元 第四季(2025)【日番】from bilibili',
                },
            ],
          });
        }
        if (p.contains('/bangumi/')) {
          if (id == '256125') {
            return json({
              'bangumi': {
                'episodes': [
                  for (var i = 1; i <= 48; i++)
                    {
                      'episodeId': 10622 + i,
                      'episodeNumber': '$i',
                      'episodeTitle': '【bilibili1】 第${(i - 1) % 24 + 1}集',
                    },
                ],
              },
            });
          }
          if (id == 'ss80512') {
            return json({
              'bangumi': {
                'episodes': [
                  for (var i = 1; i <= 24; i++)
                    {'episodeId': 300 + i, 'episodeNumber': '$i'},
                ],
              },
            });
          }
          final anchor = id == '1';
          final feed = anchor ? 'animeko' : 'dandan';
          String sub(int i) {
            if (i == 6) return first;
            if (i == 7 && (!misplaced || anchor)) return second;
            if (i == 8 && misplaced && !anchor) return second;
            return anchor ? '未来引擎$i' : 'FUTURE ENGINE $i';
          }

          return json({
            'bangumi': {
              'episodes': [
                for (var i = 1; i <= (anchor ? 13 : count); i++)
                  {
                    'episodeId': int.parse(id) * 100 + i,
                    'episodeNumber': '$i',
                    'episodeTitle':
                        '【$feed】 第${anchor && !missingAbsolute
                            ? repeatLabel ? 25 : i + 24
                            : gap && i == 10
                            ? 11
                            : i}话 ${sub(i)}',
                  },
                if (!anchor) ...[
                  {
                    'episodeId': 214,
                    'episodeNumber': '14',
                    'episodeTitle': '【dandan】 C1 Opening',
                  },
                  {
                    'episodeId': 215,
                    'episodeNumber': '15',
                    'episodeTitle': '【dandan】 C2 Ending',
                  },
                ],
              ],
            },
          });
        }
        if (bareFile && p.endsWith('/match')) {
          return json({
            'isMatched': true,
            'matches': [
              {
                'episodeId': 901,
                'episodeTitle': '【bilibili1】 第1集',
                'animeTitle': 'Ｄｒ．ＳＴＯＮＥ 石纪元 第4季(2025)【动漫】from 360',
              },
            ],
          });
        }
        if (p.contains('/comment/')) {
          calls.add(int.parse(id));
          return json({
            'comments': [
              if (!emptyPeer || id != '201') {'p': '1,1,16777215', 'm': 'ok'},
            ],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    if (seriesBound) {
      return (await client.fetchEpisodeByBangumiId(
        sourceId: 'qa', bangumiId: 256125, episodeNumber: 25, bangumiTitle: mirror,
      ))?.episodeId;
    }
    final hit = await client.matchAndFetch(
      sourceId: 'qa',
      fileName: release ? releaseFile : 'Dr.Stone Science Future [25].mp4',
      fallbackTitle: release && !englishOnly ? '石纪元 科学与未来' : bareFile ? 'Dr.Stone Science Future' : name,
      extraTitles: release && !englishOnly ? const ['石纪元 科学与未来', 'Ｄｒ．ＳＴＯＮＥ 石纪元 第四季']
          : bareFile ? const [] : const [name, '石纪元 第四季 第3部分'],
      fallbackSeasonNumber: bareFile || release ? null : 4,
      fallbackEpisodeNumber: 25,
    );
    return hit?.episodeId;
  }

  test('release E25 rejects a mirrored catalogue index and uses verified Part 3', () async {
    expect(await load(release: true, bareFile: true), 201);
    expect(calls, [201]);
  });
  test('release E25 requires evidence even when the series was bound', () async {
    expect(await load(release: true, seriesBound: true), isNull);
    expect(calls, isEmpty);
  });
  test('release E25 accepts a full Part 3 alias without its peer', () async {
    expect(await load(release: true, bareFile: true, englishOnly: true, noPeer: true), 101);
    expect(calls, [101]);
  });
  test('release E25 never falls back to the repeated E01 when evidence is missing', () async {
    expect(await load(release: true, bareFile: true, missingAbsolute: true), isNull);
    expect(calls, isEmpty);
  });
  test(
    'a filename alone cannot bind a conflicting episode from /match',
    () async {
      expect(await load(bareFile: true, missingAbsolute: true), isNull);
      expect(calls, isEmpty);
      expect(await load(bareFile: true), 201);
      expect(calls, [201]);
    },
  );
  test('a unique absolute label on an exact alias survives a missing peer', () async {
    expect(await load(bareFile: true, noPeer: true), 101);
    expect(await load(bareFile: true, noPeer: true, repeatLabel: true), isNull);
  });
  test('two unambiguous subtitles corroborate the local Dandan cour', () async {
    expect(await load(), 201);
    expect(calls, [201]);
    expect(await load(custom: true), 101);
  });
  test('a prior 24-episode run already added the same Dandan peer', () async {
    expect(await load(prior: true), 201);
    expect(calls, [201]);
    expect(await load(prior: true, emptyPeer: true), 101);
    expect(calls, [201, 101]);
    expect(await load(prior: true, custom: true), 101);
    expect(await load(prior: true, misplaced: true), 101);
  });
  test(
    'incomplete, mismatched or ambiguous catalogues never establish an offset',
    () async {
      expect(await load(year: 2025), 101);
      expect(await load(title: '石纪元 科学与未来 第2部分'), 101);
      expect(await load(count: 12), 101);
      expect(await load(gap: true), 101);
      expect(await load(duplicate: true), 101);
      expect(await load(misplaced: true), 101);
      expect(await load(second: 'STONE TO SPACE'), 101);
      expect(await load(first: 'Opening', second: 'Ending'), 101);
      expect(await load(missingAbsolute: true), isNull);
      expect(calls, isEmpty);
    },
  );
}
