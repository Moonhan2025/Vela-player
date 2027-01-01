import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/session.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/episodes.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

http.Response json(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);

HttpBangumiSearchClient clientFor(
  Map<String, Object> episodes, {
  String title = 'Test',
  DateTime Function()? clock,
  void Function()? onZip,
  List<Map<String, Object>> Function(String)? search,
}) => HttpBangumiSearchClient(
  clock: clock ?? DateTime.now,
  client: MockClient((r) async {
    if (r.url.host == 'api.ani.zip') {
      onZip?.call();
      return json({'episodes': episodes});
    }
    final q = jsonDecode(r.body)['variables']['title'] as String;
    return json({
      'data': {
        'Page': {
          'media':
              search?.call(q) ??
              [
                {
                  'id': 1,
                  'title': {'native': title},
                },
              ],
        },
      },
    });
  }),
);

Map<String, Object> image(int n) => {'image': 'https://images.example/$n'};

final class _Frames implements ThumbnailFrameDecoder {
  int opens = 0;
  @override
  bool isOpen = false;
  @override
  Future<bool> open(String locator) async {
    opens++;
    return isOpen = true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async {
    expect(width * 9, height * 16);
    return Uint8List(width * height * 4)
      ..fillRange(0, width * height * 2, 40)
      ..fillRange(width * height * 2, width * height * 4, 210);
  }

  @override
  Future<void> close() async {
    isOpen = false;
  }

  @override
  Future<void> dispose() => close();
}

void main() {
  test('a missing image cannot displace a unique same-season date, in either order', () async {
    for (final order in [[1, 2], [2, 1]]) {
      for (final other in ['2026-01-08', '2026-01-02', null]) {
        var requests = 0;
        final client = HttpBangumiSearchClient(client: MockClient((request) async {
          if (request.url.host == 'api.bgm.tv') {
            return json({'id': 1, 'infobox': [
              {'key': 'MyAnimeList', 'value': 'https://myanimelist.net/anime/290'},
            ]});
          }
          requests++;
          return json({'mappings': {'mal_id': 290}, 'episodes': {
            for (final n in order)
              '$n': {
                'seasonNumber': 2, 'episodeNumber': 1,
                if (n == 1) ...image(1),
                'airDate': n == 1 ? '2026-01-01' : other,
              },
            '3': {...image(3), 'seasonNumber': 2, 'episodeNumber': 3},
          }});
        }));
        addTearDown(client.close);
        await client.fetchSubjectDetail(1);
        for (final (season, withDate) in [(1, true), (2, true), (2, false), (2, true)]) {
          final mapped = await client.fetchEpisodeStills(1, name: 'Test', seasonNumber: season,
              episodeCount: 3, catalogComplete: true,
              airDates: {1: withDate ? DateTime.utc(2026) : null, 2: DateTime.utc(2026, 1, 8), 3: null});
          expect(mapped[1], season == 2 && withDate && other == '2026-01-08' ? image(1)['image'] : null,
              reason: '$order $other dated=$withDate calls=$requests');
          expect(mapped[2], isNull);
        }
        expect(requests, 1);
      }
    }
  });

  for (final field in ['episodeNumber', 'absoluteEpisodeNumber']) {
    test('ambiguous $field never prefers the first API row', () async {
      for (final order in [[1, 2], [2, 1]]) {
        final client = clientFor({
          for (final i in [...order, 3])
            '$i': {
              ...image(i),
              'seasonNumber': 1,
              'episodeNumber': i,
              'absoluteEpisodeNumber': i,
              if (i == 2) field: 1,
            },
        });
        addTearDown(client.close);
        final mapped = await client.fetchEpisodeStills(1, name: 'Test', seasonNumber: 1);
        expect(mapped, {3: image(3)['image']}, reason: '$order');
      }
    });
  }

  test('nine public season-one schedules keep regular rows through projection', () async {
    // Anonymous first-ten directory observations. Synthetic subject and image
    // paths deliberately avoid fetching artwork or storing the public payload.
    const schedules = {
      39535: '2021-01-11', 12189: '2012-04-23', 9756: '2011-01-07',
      47917: '2022-10-09', 9253: '2011-04-06', 5680: '2009-04-03',
      54959: '2023-06-29', 14741: '2012-10-04', 61578: '2026-10-04',
    };
    var total = 0;
    for (final MapEntry(key: id, value: start) in schedules.entries) {
      final subject = id + 1000000;
      DateTime day(int n) {
        final slot = switch (id) {
          54959 => n < 3 ? 0 : n - 3,
          61578 when n >= 9 => n,
          _ => n - 1,
        };
        return DateTime.parse('${start}T00:00:00Z').add(Duration(days: 7 * slot));
      }
      String url(int n) => 'https://artworks.thetvdb.com/banners/episodes/$id/$n.jpg';
      final requests = <String>[];
      final client = HttpBangumiSearchClient(client: MockClient((request) async {
        if (request.url.host == 'api.bgm.tv') {
          return json({'id': subject, 'infobox': [
            {'key': 'MyAnimeList', 'value': 'https://myanimelist.net/anime/$id'},
          ]});
        }
        requests.add(request.url.query);
        return json({
          'mappings': {'mal_id': id},
          'episodes': {
            'S1': {...image(91), 'episodeType': 'SPECIAL'},
            for (var i = 1; i <= 10; i++)
              '$i': {
                'image': url(i), 'episodeNumber': i, 'seasonNumber': 1,
                'absoluteEpisodeNumber': i,
                'airDate': day(i).toIso8601String().substring(0, 10),
              },
          },
        });
      }));
      addTearDown(client.close);
      await client.fetchSubjectDetail(subject);
      final mapped = await client.fetchEpisodeStills(
        subject, seasonNumber: 1,
        airDates: {for (var i = 1; i <= 10; i++) i: day(i)},
      );
      final chapters = applyStreamEpisodeStills([
        WorkSeasonViewData(
          seasonKey: 's1', label: '1',
          chapters: [
            for (var i = 1; i <= 10; i++)
              WorkChapterViewData(
                chapterKey: 'ep$i', title: 'Episode $i', seasonNumber: 1, episodeNumber: i,
              ),
          ],
        ),
      ], mapped, targetSeason: 1).single.chapters;
      expect(requests, ['mal_id=$id']);
      expect(chapters.map((c) => c.stillUrl), [for (var i = 1; i <= 10; i++) url(i)]);
      total += chapters.length;
    }
    expect(total, 90);
  });

  test(
    'verified MAL link outranks search and replaces a negative cache entry',
    () async {
      final queries = <Object?>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          if (r.url.host == 'api.bgm.tv') {
            return json({
              'id': 90001,
              'infobox': [
                {
                  'key': 'MyAnimeList',
                  'value': 'https://myanimelist.net/anime/123',
                },
              ],
            });
          }
          if (r.url.host == 'api.ani.zip') {
            return json({
              'episodes': {'1': image(1)},
            });
          }
          final variables = jsonDecode(r.body)['variables'];
          queries.add(variables);
          return json({
            'data': {
              'Page': {
                'media': [
                  if (variables['mal'] == 123) {'id': 22, 'idMal': 123},
                ],
              },
            },
          });
        }),
      );
      expect(await client.fetchEpisodeStills(90001, name: 'Test'), isEmpty);
      await client.fetchSubjectDetail(90001);
      expect(
        await client.fetchEpisodeStills(90001, name: 'Test'),
        hasLength(1),
      );
      expect(queries, [
        {'title': 'Test'},
      ]);
    },
  );
  test('near tied same-name TV and ONA candidates remain unresolved', () async {
    final client = clientFor(
      {'1': image(1)},
      search: (_) => [
        for (final id in [1, 2])
          {
            'id': id,
            'title': {'native': 'Test'},
            'format': id == 1 ? 'TV' : 'ONA',
            'seasonYear': 2026,
          },
      ],
    );
    expect(
      await client.fetchEpisodeStills(
        2,
        name: 'Test',
        year: 2026,
        format: 'TV',
      ),
      isEmpty,
    );
  });

  test('装备我最强 657656 matches ONA 212888 with early web dates, rejects films and music', () async {
    const title = 'テムパル～アイテムの力～';
    for (final format in ['ONA', 'TV_SHORT', 'MOVIE', 'MUSIC']) {
      final client = clientFor(
        {
          '1': {...image(1), 'airDate': '2026-01-01'},
        },
        search: (_) => [
          {
            'id': 212888,
            'title': {'native': title},
            'seasonYear': 2026,
            'episodes': 12,
            'format': format,
          },
        ],
      );
      final rows = await client.fetchEpisodeStills(
        657656,
        name: title,
        year: 2026,
        episodeCount: 12,
        format: 'TV',
        airDates: {1: DateTime.utc(2026, 1, 5)},
      );
      expect(
        rows[1],
        ['ONA', 'TV_SHORT'].contains(format) ? image(1)['image'] : null,
      );
    }
  });
  test('a shared alias cannot override an explicit season conflict', () async {
    final client = clientFor({'1': image(1)}, title: 'Series S2');
    final rows = await client.fetchEpisodeStills(
      101,
      name: 'Series S3',
      aliases: ['Series S2'],
    );
    expect(rows, isEmpty);
  });

  test('a stable week of web lead does not shift every episode', () async {
    DateTime day(int n) => DateTime.utc(2026, 1, 1 + 7 * n);
    final client = clientFor({
      for (var n = 1; n <= 12; n++)
        '$n': {...image(n), 'airDate': day(n).toIso8601String()},
    });
    final rows = await client.fetchEpisodeStills(
      101,
      name: 'Test',
      airDates: {for (var n = 1; n <= 12; n++) n: day(n + 1)},
    );
    for (var n = 1; n <= 12; n++) {
      expect(rows[n], image(n)['image']);
    }
  });

  test('weekly 3000 episode index preserves unique date alignment', () async {
    DateTime day(int n) => DateTime.utc(2000, 1, 1 + 7 * n);
    final client = clientFor({
      for (var i = 1; i <= 3000; i++)
        '$i': {...image(i), 'airDate': day(i).toIso8601String()},
    });
    final rows = await client.fetchEpisodeStills(
      1,
      name: 'Test',
      airDates: {for (var i = 3000; i > 0; i--) i + 1: day(i)},
    );
    expect(rows.length, 3000);
    expect(rows[3001], image(3000)['image']);
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  test('resolver reuses one still and invalidates on source, chapter or file change', () async {
    final temp = await Directory.systemTemp.createTemp('episode-frames-');
    addTearDown(() => temp.delete(recursive: true));
    final file = await File('${temp.path}/episode.mkv').writeAsBytes([1]);
    final decoder = _Frames();
    final resolver = LibraryCoverResolver(
      thumbCache: RecentThumbCache(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp.path}),
      ),
      frameDecoder: decoder,
    );
    addTearDown(resolver.dispose);
    final model = WorkDetailViewModel(
      workId: 'w',
      title: 'Test',
      gradientPlaceholder: CoverGradientSpec.fromTitle('Test'),
    );
    Future<File?> read({
      String key = 'ep',
      String source = 'a',
      bool eligible = true,
    }) => StreamSessionState.resolveLocalStill(
      path: file.path,
      model: model,
      chapter: WorkChapterViewData(chapterKey: key, title: 'episode'),
      source: WorkPlaySourceViewData(
        sourceId: source,
        displayName: 'local',
        isLocal: true,
      ),
      eligible: () => eligible,
      resolver: resolver,
    );
    expect(await read(eligible: false), isNull);
    expect(decoder.opens, 0);
    final first = await read();
    expect(first, isNotNull);
    expect((await read())?.path, first!.path);
    expect(decoder.opens, 1);
    expect((await read(key: 'ep2'))?.path, isNot(first.path));
    expect((await read(source: 'b'))?.path, isNot(first.path));
    await file.writeAsBytes([1, 2]);
    final resized = await read();
    expect(resized?.path, isNot(first.path));
    await file.setLastModified(DateTime.utc(2020));
    expect((await read())?.path, isNot(resized!.path));
    expect(decoder.opens, 5);
  });
  test(
    '药屋 49–60 isolates S keys, season zero and absolute collisions',
    () async {
      final rows = <String, Object>{
        for (var i = 1; i <= 12; i++) '$i': image(i),
        for (var i = 52; i <= 60; i++) 'S$i': {...image(i), 'episodeNumber': i},
        '52': {...image(52), 'seasonNumber': 0},
        '53': {...image(53), 'seasonNumber': '0'},
        ' 54': image(54),
        '+55': image(55),
        '0': image(0),
      };
      final stills = await clientFor(rows).fetchEpisodeStills(1, name: 'Test');
      expect(stills.length, 12);
      final chapters = applyStreamEpisodeStills(
        [
          WorkSeasonViewData(
            seasonKey: 's3',
            label: 'S3',
            chapters: [
              for (var i = 1; i <= 12; i++)
                WorkChapterViewData(
                  chapterKey: 'ep$i',
                  title: '',
                  episodeNumber: i + 48,
                  seasonEpisodeNumber: i,
                  absoluteEpisodeNumber: i + 48,
                ),
              WorkChapterViewData(
                chapterKey: 'unknown',
                title: '',
                episodeNumber: 99,
              ),
            ],
          ),
        ],
        {...stills, for (var i = 52; i <= 60; i++) i: 'wrong', 13: 'index'},
      ).single.chapters;
      for (var i = 1; i <= 12; i++) {
        expect(chapters[i - 1].stillUrl, image(i)['image']);
        expect(chapters[i - 1].absoluteEpisodeNumber, i + 48);
      }
      expect(chapters.last.stillUrl, isNull);
    },
  );

  test('美好世界 full width and traditional script normalize', () async {
    final client = clientFor({'1': image(1)}, title: '為美好的世界獻上祝福！３');
    expect(
      await client.fetchEpisodeStills(1, name: '为美好的世界献上祝福!3'),
      isNotEmpty,
    );
  });

  test(
    '凶乱令嬢 cleaned title and alias follow weak results, year and format veto',
    () async {
      final queries = <String>[];
      const short = '凶乱令嬢ニア・リストン';
      final client = clientFor(
        {'1': image(1)},
        search: (q) {
          queries.add(q);
          return [
            {
              'id': 1,
              'title': {'native': 'unrelated'},
            },
            {
              'id': 2,
              'seasonYear': 2001,
              'title': {'native': short},
            },
            {
              'id': 3,
              'format': 'MOVIE',
              'title': {'native': short},
            },
            if (q == 'Alias')
              {
                'id': 4,
                'synonyms': ['Alias'],
                'startDate': {'year': 2026},
                'format': 'TV',
              },
          ];
        },
      );
      expect(
        await client.fetchEpisodeStills(
          1,
          name: '$short ～副題～',
          nameCn: '中文',
          aliases: ['Alias'],
          year: 2026,
          format: 'TV',
        ),
        isNotEmpty,
      );
      expect(queries, ['$short ～副題～', '$short 副題', '中文', 'Alias']);
      expect(
        await client.fetchEpisodeStills(
          2,
          name: short,
          year: 2026,
          format: 'TV',
        ),
        isEmpty,
      );
    },
  );

  test('狼与香辛料 13 vs 12 realigns only with unique dates', () async {
    String day(int n) => DateTime.utc(
      2008,
      1,
      1,
    ).add(Duration(days: 7 * n)).toIso8601String().substring(0, 10);
    final catalog = await HttpBangumiSearchClient(
      client: MockClient(
        (_) async => json({
          'total': 13,
          'data': [
            for (var i = 1; i <= 13; i++)
              {
                'id': i,
                'sort': i,
                'type': 0,
                'name': 'ep$i',
                'airdate': day(i),
              },
          ],
        }),
      ),
    ).fetchEpisodeCatalog(1);
    final dates = {
      for (final e in catalog.episodes) e.rawSort.toInt(): e.airDate,
    };
    expect(dates[8], DateTime.parse('${day(8)}T00:00:00Z'));
    final client = clientFor({
      for (var i = 1; i <= 12; i++)
        '$i': {...image(i), 'airDate': day(i >= 7 ? i + 1 : i)},
    });
    final result = await client.fetchEpisodeStills(
      1,
      name: 'Test',
      airDates: dates,
    );
    expect(result[7], isNull);
    for (var n = 1; n <= 12; n++) {
      expect(result[n >= 7 ? n + 1 : n], image(n)['image']);
    }
  });

  test(
    'empty TTL 15 min, partial 1 h, explicit refresh and transport errors',
    () async {
      var now = DateTime.utc(2026);
      var calls = 0;
      final rows = <String, Object>{};
      final client = clientFor(
        rows,
        clock: () => now,
        onZip: () {
          calls++;
        },
      );
      Future<Map<int, String>> read() =>
          client.fetchEpisodeStills(1, name: 'Test');
      await read();
      rows['1'] = image(1);
      now = now.add(const Duration(minutes: 14));
      expect(await read(), isEmpty);
      now = now.add(const Duration(minutes: 1));
      expect(await read(), hasLength(1));
      rows['2'] = image(2);
      now = now.add(const Duration(minutes: 59));
      expect(await read(), hasLength(1));
      now = now.add(const Duration(minutes: 1));
      expect(await read(), hasLength(2));
      client.clearEpisodeStillsCache(1);
      await read();
      expect(calls, 4);
      final offline = HttpBangumiSearchClient(
        client: MockClient((_) async {
          calls++;
          throw const SocketException('offline');
        }),
      );
      for (var i = 0; i < 2; i++) {
        expect(await offline.fetchEpisodeStills(2, name: 'Test'), isEmpty);
      }
      expect(calls, 6);
    },
  );

  test('finished coverage lasts seven days and a short undated sequence cannot shift the catalogue', () async {
    var now = DateTime.utc(2026);
    var calls = 0;
    final rows = <String, Object>{for (var i = 1; i <= 13; i++) '$i': image(i)};
    final client = clientFor(
      rows,
      clock: () => now,
      onZip: () => calls++,
      search: (_) => [
        {
          'id': 1,
          'status': 'FINISHED',
          'episodes': 13,
          'title': {'native': 'Test'},
        },
      ],
    );
    Future<Map<int, String>> read() => client.fetchEpisodeStills(
      1,
      name: 'Test',
      airDates: {for (var i = 1; i <= 13; i++) i: null},
    );
    expect(await read(), hasLength(13));
    now = now.add(const Duration(days: 6));
    rows.remove('13');
    expect(await read(), hasLength(13));
    now = now.add(const Duration(days: 1));
    expect(await read(), isEmpty);
    expect(calls, 2);
  });

  testWidgets(
    'corrupt file is evicted and redownloaded only once via rewritten URI',
    (tester) async {
      final original = StreamCoverCache.instance;
      final temp = Directory.systemTemp.createTempSync('stills-');
      const url = 'https://example.org/still.jpg';
      final requests = <Uri>[];
      final cache = StreamCoverCache.instance = StreamCoverCache(
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': temp.path}),
        urlRewriter: (uri) => uri.replace(host: 'mirror.example.org'),
        clientFactory: () async => MockClient((request) async {
          requests.add(request.url);
          return http.Response(
            'not an image',
            200,
            headers: const {'content-type': 'image/jpeg'},
          );
        }),
      );
      addTearDown(() {
        StreamCoverCache.instance = original;
        temp.deleteSync(recursive: true);
      });
      await tester.runAsync(() => cache.resolve(url));
      expect(cache.peek(url), isNotNull);
      var failed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: StreamCoverImage(url: url, onFailure: () => failed++),
        ),
      );
      for (var i = 0; i < 100 && failed == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(failed, 1);
      expect(requests.map((uri) => uri.host), [
        'mirror.example.org',
        'mirror.example.org',
      ]);
      expect(cache.peek(url), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'only visible missing local cards extract serially and exit discards work',
    (tester) async {
      tester.view.physicalSize = const Size(1300, 950);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final pending = Completer<File?>();
      final requested = <String>[];
      final file = File('fake-still.png');
      final model = WorkDetailViewModel(
        workId: 'w',
        title: 'Test',
        gradientPlaceholder: CoverGradientSpec.fromTitle('Test'),
        seasons: [
          WorkSeasonViewData(
            seasonKey: 's',
            label: 'Season',
            chapters: [
              for (var i = 1; i <= 80; i++)
                WorkChapterViewData(
                  chapterKey: 'ep$i',
                  title: 'Test',
                  episodeNumber: i,
                  thumbnailFile: i == 1 ? file : null,
                  sources: const [
                    WorkPlaySourceViewData(
                      sourceId: 'source',
                      displayName: 'Local',
                      isLocal: true,
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
      bool Function()? current;
      await tester.pumpWidget(
        MaterialApp(
          home: WorkDetailView(
            model: model,
            resolveLocalFrame: (chapter, source, visible) async {
              requested.add(chapter.chapterKey);
              current = visible;
              return requested.length == 1 ? file : pending.future;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(requested, ['ep2', 'ep3']);
      expect(
        find.byKey(const ValueKey('work-detail-chapter-still-ep2')),
        findsOneWidget,
      );
      expect(current!(), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(current!(), isFalse);
      pending.complete(file);
      await tester.pumpAndSettle();
      expect(requested, hasLength(2));
      expect(tester.binding.transientCallbackCount, 0);
    },
  );
}
