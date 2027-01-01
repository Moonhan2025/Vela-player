import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

void main() {
  test('context snapshots aliases and retains explicit identity and budget', () {
    final names = ['Alias'];
    final context = DanmuSearchContext(names, title: 'Orbit', originalTitle: '軌道',
        absolute: 29, seasonEpisode: 1, season: 2, bangumiId: 42,
        year: 2026, complete: true, budget: const Duration(seconds: 3));
    names.clear();
    expect(context, isNot(isA<List<String>>()));
    expect(context.title, 'Orbit');
    expect(context.aliases, ['Alias', '軌道']);
    expect(() => context.aliases.clear(), throwsUnsupportedError);
    expect((context.absolute, context.seasonEpisode, context.bangumiId,
        context.budget?.inSeconds), (29, 1, 42, 3));
  });

  test('concurrent current and preload matches keep independent 429 outcomes', () async {
    final both = Completer<void>();
    final release = Completer<void>();
    final waiting = <String>{};
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://mock.invalid',
      httpClient: MockClient((req) async {
        final path = req.url.path;
        if (path.contains('/search/')) {
          return http.Response('{"animes":[{"animeId":2,"animeTitle":"Orbit","episodeCount":2}]}', 200);
        }
        if (path.contains('/bangumi/')) {
          return http.Response('{"bangumi":{"episodes":[{"episodeId":1,"episodeNumber":1},{"episodeId":2,"episodeNumber":2}]}}', 200);
        }
        if (path.contains('/comment/')) {
          waiting.add(path);
          if (waiting.length == 2) both.complete();
          if (path.endsWith('/2')) return http.Response('', 429);
          await release.future;
          return http.Response('[{"timestampMs":1,"text":"ok"}]', 200);
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.dispose);
    final current = DanmuMatchRun(), preload = DanmuMatchRun();
    Future<DanmuMatchFetchResult?> match(int number, DanmuMatchRun run) =>
        client.matchAndFetch(sourceId: 'qa', execution: run,
            fileName: 'Orbit [0$number].mkv', fallbackTitle: 'Orbit',
            fallbackEpisodeNumber: number);
    final first = match(1, current);
    final second = match(2, preload);
    await both.future.timeout(const Duration(seconds: 3));
    expect(await second, isNull);
    release.complete();
    expect((await first)?.episodeId, 1);
    expect(current.rateLimited, isFalse);
    expect(preload.rateLimited, isTrue);
  });

  test('Frieren primary wins without dispatching slow aliases', () async {
    const title = '葬送的芙莉莲 第二季';
    const original = '葬送のフリーレン 第2期';
    final searches = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://localhost',
      httpClient: MockClient((req) async {
        http.Response json(Object body) =>
            http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        if (req.url.path.contains('/search/')) {
          final keyword = req.url.queryParameters['keyword']!;
          searches.add(keyword);
          if (keyword == original) {
            await Future<void>.delayed(const Duration(seconds: 10));
          }
          return json({
            'animes': [
              if (keyword == title)
                {
                  'animeId': 2,
                  'animeTitle': '葬送的芙莉莲 第二季(2026)【TV动画】from bahamut',
                  'episodeCount': 10,
                },
            ],
          });
        }
        if (req.url.path.contains('/bangumi/')) {
          return json({
            'bangumi': {
              'episodes': [
                for (var i = 29; i <= 38; i++)
                  {'episodeId': i, 'episodeNumber': i, 'episodeTitle': '第$i话'},
              ],
            },
          });
        }
        if (req.url.path.endsWith('/comment/29')) {
          return json([{'timestampMs': 1, 'text': 'ok'}]);
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    final result = await client.matchAndFetch(
      sourceId: 'test',
      fileName: 'Sousou no Frieren S2 - 29.mkv',
      fallbackTitle: title,
      fallbackEpisodeNumber: 29,
      context: DanmuSearchContext(
        [title, original, 'Sousou no Frieren 2nd Season', 'Sousou no Frieren S2'],
        absolute: 29,
        seasonEpisode: 1,
        season: 2,
        complete: true,
      ),
    ).timeout(const Duration(seconds: 2));
    expect(searches, [title]);
    expect(result?.episodeId, 29);
    expect(result?.trusted, isTrue);
    expect(result?.comments, isNotEmpty);
  });

  for (final (title, start, label, count, complete, want) in [
    ('Orbit S2', 1, 1, 10, true, 1),
    ('Orbit S2', 29, 29, 10, true, 29),
    ('Orbit S2', 1, 29, 10, false, 1),
    ('Orbit', 1, 1, 38, true, 29),
    ('Orbit', 1, 1, 38, false, null),
    ('Orbit S2', 1, 1, 10, false, null),
  ]) {
    test('$title starts $start labelled $label complete $complete', () async {
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://mock.invalid',
        httpClient: MockClient((req) async {
          final path = req.url.path;
          final body = path.contains('/search/')
              ? {
                  'animes': [
                    {'animeId': 2, 'animeTitle': title, 'episodeCount': count},
                  ],
                }
              : path.contains('/bangumi/')
              ? {
                  'bangumi': {
                    'episodes': [
                      for (int i = 0; i < count; i++)
                        {
                          'episodeId': start + i,
                          'episodeNumber': start + i,
                          'episodeTitle': '第${label + i}话',
                        },
                    ],
                  },
                }
              : [
                  {'timestampMs': 1, 'text': 'ok'},
                ];
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      );
      addTearDown(client.dispose);
      final result = await client.matchAndFetch(
        sourceId: 'test',
        fileName: 'Orbit',
        fallbackTitle: 'Orbit S2',
        fallbackEpisodeNumber: 29,
        context: DanmuSearchContext(
          ['Orbit S2'],
          absolute: 29,
          seasonEpisode: 1,
          season: 2,
          complete: complete,
        ),
      );
      expect(result?.episodeId, want);
    });
  }

  test('local number requires proven offset or unique season anchor', () {
    DanmuEpisodeInfo? resolve(int? before, String title, {int? absolute}) =>
        DanmuEpisodeInfo.resolveNumbering(
          episodes: [
            const DanmuEpisodeInfo(
              episodeId: 1,
              episodeTitle: '第1话',
              episodeNumber: '1',
              parsedEpisodeNumber: 1,
            ),
            DanmuEpisodeInfo(
              episodeId: 29,
              episodeTitle: title,
              episodeNumber: '29',
              parsedEpisodeNumber: 29,
            ),
          ],
          season: 2,
          local: 1,
          absolute: absolute,
          preceding: before,
          complete: true,
          merged: true,
        );
    expect(resolve(null, '第29话'), isNull);
    expect(resolve(28, '第29话')?.episodeId, 29);
    expect(resolve(null, 'S02E01')?.episodeId, 29);
    expect(resolve(27, 'S02E01'), isNull);
    expect(resolve(27, '第29话', absolute: 29), isNull);
    expect(resolve(28, 'OVA 第29话'), isNull);
  });
  test('release year separates remakes, string IDs and mixed valid comments survive', () async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://mock.invalid',
      httpClient: MockClient((req) async {
        final path = req.url.path;
        final id = req.url.pathSegments.last;
        final body = path.contains('/search/')
            ? {
                'animes': [
                  for (final year in [2008, 2024])
                    {
                      'animeId': year,
                      'animeTitle': '狼與香辛料($year)',
                      'episodeCount': '1',
                    },
                ],
              }
            : path.contains('/bangumi/')
            ? {
                'bangumi': {
                  'episodes': [
                    {
                      'episodeId': id,
                      'episodeNumber': '1',
                      'episodeTitle': '第1话',
                    },
                  ],
                },
              }
            : {
                'comments': [
                  {'p': 5, 'm': 3},
                  {'p': '1,1,16777215', 'm': 'ok'},
                ],
              };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      }),
    );
    addTearDown(client.dispose);
    Future<DanmuMatchFetchResult?> find(int? year) => client.matchAndFetch(
      sourceId: 'qa',
      fileName: '狼与香辛料',
      fallbackEpisodeNumber: 1,
      fallbackTitle: '狼与香辛料',
      context: DanmuSearchContext(['狼与香辛料'], year: year),
    );
    expect(await find(null), isNull);
    for (final year in [2008, 2024]) {
      final match = await find(year);
      expect(match?.episodeId, year);
      expect(match?.comments.single.text, 'ok');
      expect(match?.trusted, isTrue);
    }
  });

  test(
    'a failed catalogue is retried and confirmed ordinal uses label offset',
    () async {
      var attempts = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://mock.invalid',
        httpClient: MockClient((req) async {
          final path = req.url.path;
          if (path.contains('/bangumi/') && ++attempts == 1) {
            throw TimeoutException('transient');
          }
          final body = path.contains('/search/')
              ? {
                  'animes': [
                    {
                      'animeId': 7,
                      'animeTitle': 'Orbit S2',
                      'episodeCount': '2',
                    },
                  ],
                }
              : path.contains('/bangumi/')
              ? {
                  'bangumi': {
                    'episodes': [
                      for (final ordinal in [1, 2])
                        {
                          'episodeId': '$ordinal',
                          'episodeNumber': ordinal,
                          'episodeTitle': '第${ordinal + 28}话',
                        },
                    ],
                  },
                }
              : [
                  {'timestampMs': 1, 'text': 'ok'},
                ];
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      );
      addTearDown(client.dispose);
      final hit = await client.matchAndFetch(
        sourceId: 'qa',
        fileName: 'Orbit S2',
        fallbackTitle: 'Orbit S2',
        fallbackEpisodeNumber: 29,
        context: DanmuSearchContext(
          ['Orbit S2'],
          season: 2,
          absolute: 29,
          seasonEpisode: 1,
        ),
      );
      expect(hit?.episodeId, 1);
      expect(attempts, 2);
      final next = await client.fetchEpisodeByBangumiId(
        sourceId: 'qa',
        bangumiId: 7,
        episodeNumber: 2,
        labelOffset: 28,
        bangumiTitle: 'Orbit S2',
      );
      expect(next?.episodeId, 2);
    },
  );

  test('trusted hash can rescue dual numbering without a catalogue', () async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://mock.invalid',
      httpClient: MockClient((req) async {
        final path = req.url.path;
        final body = path.endsWith('/match')
            ? {
                'isMatched': true,
                'matches': [
                  {
                    'episodeId': '8',
                    'animeTitle': 'Orbit S2',
                    'episodeTitle': '第1话',
                    'matchType': 'hash',
                  },
                ],
              }
            : path.contains('/search/')
            ? {'animes': <Object>[]}
            : [
                {'timestampMs': 1, 'text': 'ok'},
              ];
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      }),
    );
    addTearDown(client.dispose);
    final result = await client.matchAndFetch(
      sourceId: 'qa',
      fileName: 'Orbit S2',
      fallbackTitle: 'Orbit S2',
      fileHash16Mb: 'ab0123456789ab0123456789abcdef12',
      fallbackEpisodeNumber: 29,
      context: DanmuSearchContext(
        ['Orbit S2'],
        season: 2,
        absolute: 29,
        seasonEpisode: 1,
      ),
    );
    expect(result?.episodeId, 8);
    expect(result?.trusted, isTrue);
  });

  test('script conversion and matching season suffixes', () {
    for (final suffix in [' II', ' III', 'Ⅱ', '第2期']) {
      final title = '狼與香辛料$suffix';
      expect(DanmuSearchTerms.seasonOf(title), suffix == ' III' ? 3 : 2);
      expect(
        DanmuSearchTerms.similarTitle(
          '狼与香辛料',
          DanmuSearchTerms.baseTitleOf(title),
          [],
        ),
        isTrue,
      );
    }
  });
  test(
    'same episode key in two works is never a reset selector alone',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final store = DiskDanmakuBindingStore(
        filePath: '${root.path}/bindings.json',
      );
      await store.load();
      for (final id in ['A', 'B']) {
        await store.put(
          DanmakuEpisodeBinding(
            mediaCanonicalId: id,
            episodeKey: 's01e01',
            episodeId: 1,
            label: 'test',
            serverUrl: '',
            serverLabel: '',
            updatedAt: DateTime.now(),
          ),
        );
      }
      expect(
        await store.invalidateAutoBindingsForSeries(episodeKeys: ['s01e01']),
        0,
      );
      expect(await store.invalidateAutoBindingsForSeries(seriesKeys: ['A']), 1);
      expect(
        store.get(
          const DanmakuBindingKey(mediaCanonicalId: 'B', episodeKey: 's01e01'),
        ),
        isNotNull,
      );
    },
  );
}
