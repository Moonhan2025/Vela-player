import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  final catalog = <String>[];
  final types = <int, String>{};
  final labels = <int, String>{};
  final labelOffsets = <int, int>{};
  final incomplete = <int>{};
  final matches = <Map<String, Object>>[];
  final calls = <int>[];
  final lists = <int>[];
  final contacted = <String>{};
  final pools = <int, List<Map<String, String>>>{};
  final lengths = <int, int>{};
  final delayed = <int, Completer<void>>{};
  final started = <int, Completer<void>>{};
  var now = DateTime.utc(2026);
  var inflight = 0;
  var peak = 0;
  http.Response json(Object data) =>
      http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
  Map<String, String> comment(int t, String m) => {
    'p': '$t,1,16777215',
    'm': m,
  };
  DanmuApiSidecarClient create({bool local = false, int endpoints = 0}) {
    final client = DanmuApiSidecarClient(
      baseEndpoint: local ? 'http://localhost' : 'https://catalog.invalid',
      clock: () => now,
      serverEndpoints: [
        for (var i = 0; i < endpoints; i++)
          (url: 'https://node$i.invalid', label: 'node$i'),
      ],
      httpClient: MockClient((request) async {
        contacted.add(request.url.host);
        final path = request.url.path;
        final id = int.tryParse(request.url.pathSegments.last) ?? 0;
        if (path.endsWith('/match')) {
          return json({'isMatched': true, 'matches': matches});
        }
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              for (final (i, title) in catalog.indexed)
                {
                  'animeId': i + 1,
                  'animeTitle': title,
                  'episodeCount': lengths[i + 1] ?? 12,
                  'typeDescription': types[i + 1] ?? '',
                },
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          lists.add(id);
          if (++inflight > peak) peak = inflight;
          await Future<void>.delayed(Duration.zero);
          inflight--;
          return json({
            'bangumi': {
              'episodes': [
                for (int n = 1; n <= (lengths[id] ?? 12); n++)
                  if (!incomplete.contains(id) || n != 2)
                    {
                      'episodeId': id * 100 + n,
                      'episodeNumber': n,
                      'episodeTitle': labels[id] ?? '第${n + (labelOffsets[id] ?? 0)}话',
                    },
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          calls.add(id);
          started[id]?.complete();
          if (delayed.containsKey(id)) await delayed[id]!.future;
          return json({
            'comments': pools[id] ?? [comment(1, 'pool $id')],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    return client;
  }

  setUp(() {
    for (final list in [catalog, calls, lists]) {
      list.clear();
    }
    for (final map in [types, labels, pools, lengths, delayed, started]) {
      map.clear();
    }
    matches.clear();
    labelOffsets.clear();
    incomplete.clear();
    contacted.clear();
    peak = inflight = 0;
    now = DateTime.utc(2026);
  });
  Future<DanmuMatchFetchResult?> load(
    DanmuApiSidecarClient client, {
    DanmuMatchRun? execution,
    String name = '来自深渊',
    String? file,
    int? number = 12,
    int? season = 1,
    List<String> aliases = const [],
    String? hash,
  }) => client.matchAndFetch(
    execution: execution,
    sourceId: 'qa',
    fileName: file ?? '$name.mkv',
    fallbackTitle: name,
    fallbackEpisodeNumber: number,
    fallbackSeasonNumber: season,
    fileHash16Mb: hash,
    videoDurationSeconds: 1200,
    extraTitles: aliases,
  );

  const feature = 'Orbit(2020)【剧场版】from animeko';
  const alternate = 'Orbit(2020)【剧场版】from dandan';
  Future<DanmuMatchFetchResult?> film() => load(
    create(local: true), name: 'Orbit', number: null, season: null,
    file: 'Orbit 剧场版.mkv',
  );
  for (final (label, valid) in [
    ('SP1', false),
    ('【SP】 第1话', false),
    ('第1话 总集篇', false),
    ('第1话 总结篇', false),
    ('第1话 OVA · 正片', false),
    ('【OVA】 正片', false),
    ('第1话 特别篇', false),
    ('【A】 特典 · 第1话', false),
    ('第1话 · 特典', false),
    ('第2话', false),
    ('【TV动画】第1话', false),
    ('【TV】 第1话', false),
    ('【TV版】 第1话', false),
    ('【TV动画】第2话', false),
    ('【续篇】 第1话', false),
    ('正片 · [續篇]', false),
    ('正片（続編）', false),
    ('正片［ＴＶ版］', false),
    ('正片 · ＴＶ动画', false),
    ('【animeko】第2话', false),
    ('【animeko】 第2话', false),
    ('【A】第２集', false),
    ('[A]第二話', false),
    ('【A】ＥＰ０２', false),
    ('第1话 · 【A】第2话', false),
    ('第1话【A】第2集', false),
    ('第1话 · EP2', false),
    ('第1话 · S01E02', false),
    ('【animeko】第1话', true),
    ('［Ａ］第１集', true),
    ('第1话 剧场版 Orbit 2025', true),
    ('第1话 剧场版 Orbit 第2部', true),
    ('正片', true),
    ('第1话', true),
    ('【animeko】 剧场版', true),
    ('第1话 剧场版 Orbit', true),
  ]) {
    for (final direct in [false, true]) {
      test('feature identity for "$label" (direct $direct)', () async {
        if (direct) {
          matches.add({'episodeId': 909, 'animeTitle': feature, 'episodeTitle': label});
        } else {
          catalog.add(feature);
          lengths[1] = 1;
          labels[1] = label;
        }
        final id = direct ? 909 : 101;
        expect((await film())?.episodeId, valid ? id : null);
        expect(calls, valid ? [id] : isEmpty);
      });
    }
    for (final reserve in [false, true]) {
      test('feature supplement for "$label" (reserve $reserve)', () async {
        catalog.addAll([feature, if (reserve) alternate]);
        lengths.addAll({1: 1, 2: 1});
        labels.addAll({1: '正片', 2: label});
        final hit = await film();
        expect(hit?.episodeId, 101);
        expect(calls, [101]);
        if (!reserve) catalog.add(alternate);
        final extra = await hit!.fetchSupplement!();
        expect(extra?.episodeId, valid ? 201 : null);
        expect(calls, valid ? [101, 201] : [101]);
      });
    }
    test('bound feature identity for "$label"', () async {
      lengths[1] = 1;
      labels[1] = label;
      final hit = await create().fetchEpisodeByBangumiId(
        sourceId: 'qa', bangumiId: 1, episodeNumber: 1, bangumiTitle: feature,
      );
      expect(hit?.episodeId, valid ? 101 : null);
      expect(calls, valid ? [101] : isEmpty);
    });
  }

  for (final label in [
    '【animeko】第13话', '【A】第13集', '[A]第１３話', '第12话 · 第13集',
    '第12话 总集篇 · 星星', '【SP】 第12话 · 星星', '第12话 OVA · 星星',
    'S02E12', '第2季 第12话', '第11-12话', '第11~12话', 'EP12.5',
  ]) {
    test('TV catalogue cannot hide an ordinal conflict in "$label"', () async {
      catalog.add('Orbit');
      labels[1] = label;
      expect(await load(create(), name: 'Orbit'), isNull);
      expect(calls, isEmpty);
    });
    test('TV series binding rejects "$label"', () async {
      labels[1] = label;
      expect(await create().fetchEpisodeByBangumiId(
        sourceId: 'qa', bangumiId: 1, episodeNumber: 12, bangumiTitle: 'Orbit',
      ), isNull);
      expect(calls, isEmpty);
    });
    test('TV direct match rejects "$label"', () async {
      matches.add({'episodeId': 909, 'animeTitle': 'Orbit', 'episodeTitle': label});
      expect(await load(create(), name: 'Orbit'), isNull);
      expect(calls, isEmpty);
    });
    for (final reserve in [false, true]) {
      test('TV supplement rejects "$label" (reserve $reserve)', () async {
        const peer = 'Orbit(2020)【TV动画】from b';
        catalog.addAll(['Orbit(2020)【TV动画】from a', if (reserve) peer]);
        labels[2] = label;
        final hit = await load(create(local: true), name: 'Orbit');
        expect(hit?.episodeId, 112);
        if (!reserve) catalog.add(peer);
        expect(await hit!.fetchSupplement!(), isNull);
        expect(calls, [112]);
      });
    }
  }

  test('TV coalesces matching provider labels and preserves manual choices', () async {
    catalog.addAll(['Orbit(2020)【TV动画】from a', 'Orbit(2020)【TV动画】from b']);
    labels.addAll({1: '【A】第12话', 2: '【B】第１２集'});
    final client = create(local: true);
    final hit = await load(client, name: 'Orbit');
    expect(hit?.episodeId, 112);
    expect((await hit!.fetchSupplement!())?.episodeId, 212);
    expect(await client.fetchCommentsByEpisodeId(113, sourceId: 'qa'), isNotEmpty);
    expect(calls, [112, 212, 113]);
  });

  test('bound SP catalogue cannot supply a clean-looking feature episode', () async {
    lengths[1] = 1;
    labels[1] = '正片';
    final client = create();
    expect(await client.fetchEpisodeByBangumiId(
      sourceId: 'qa', bangumiId: 1, episodeNumber: 1,
      bangumiTitle: 'Orbit【SP】【剧场版】',
    ), isNull);
    expect(calls, isEmpty);
    expect(await client.fetchCommentsByEpisodeId(101, sourceId: 'qa'), isNotEmpty);
    expect(calls, [101]);
  });

  test('archived bonus episodes cannot trigger automatic feature supplements', () async {
    catalog.addAll([feature, alternate]);
    lengths[2] = 1;
    labels[2] = '正片';
    const primary = DanmuMatchFetchResult(
      label: '$feature · 【SP】 第1话 · 正片', episodeId: 101, comments: [],
      serverUrl: 'http://localhost', serverLabel: '', bangumiId: 1,
      bangumiTitle: feature,
    );
    expect(await create(local: true).fetchSupplementFor(
      primary, sourceId: 'qa', fileName: 'Orbit 剧场版.mkv',
      fallbackTitle: 'Orbit', episodeNumber: null, seasonNumber: null,
      extraTitles: const [],
    ), isNull);
    expect(calls, isEmpty);
  });

  test('on-demand movie lookup checks the alternate type description', () async {
    catalog.add(feature);
    lengths.addAll({1: 1, 2: 1});
    labels.addAll({1: '正片', 2: '正片'});
    final hit = await film();
    catalog.add(alternate);
    types[2] = 'OVA';
    expect(await hit!.fetchSupplement!(), isNull);
    expect(calls, [101]);
  });

  for (final file in ['Orbit 剧场版 - 01.mkv', 'Gekijouban Orbit - 01.mkv']) {
    test('numbered feature $file rejects TV and untyped filename matches', () async {
      catalog.add('Orbit【TV动画】from a');
      matches.add({'episodeId': 909, 'animeTitle': 'Orbit', 'episodeTitle': '第1话'});
      expect(await load(create(), name: 'Orbit', file: file, number: 1, season: null), isNull);
      expect(calls, isEmpty);
    });

    test('numbered feature $file can select a proven feature', () async {
      catalog.addAll(['Orbit【TV动画】from a', 'Orbit【剧场版】from b']);
      lengths[2] = 1;
      final hit = await load(create(), name: 'Orbit', file: file, number: 1, season: null);
      expect(hit?.episodeId, 201);
      expect(calls, [201]);
    });
  }

  for (final direct in [true, false]) {
    test('S01E09 conflicts with inferred E12 (direct $direct)', () async {
      if (direct) {
        matches.add({'episodeId': 909, 'animeTitle': 'Orbit', 'episodeTitle': '第12话'});
      } else {
        catalog.add('Orbit');
      }
      expect(await load(create(), name: 'Orbit', file: 'Orbit S01E09.mkv'), isNull);
      expect(calls, isEmpty);
    });
  }

  test('explicit ordinal conflict requires a verified part offset', () async {
    const title = '星轨 第二季 Part 2';
    catalog.add(title);
    Future<DanmuMatchFetchResult?> select() => load(
      create(), name: title, file: 'Orbit S02E13.mkv', season: 2, number: 1,
      aliases: ['星轨 南方', '星轨 第二季 第2部分'],
    );
    expect(await select(), isNull);
    expect(calls, isEmpty);
    catalog.insert(0, '星轨 第二季 Part 1');
    expect((await select())?.episodeId, 201);
    expect(calls, [201]);
  });

  for (final reversed in [false, true]) {
    test('later part requires one proven absolute release (reversed $reversed)', () async {
      const title = '星轨 第二季 Part 2';
      final entries = ['$title(2026)【TV动画】from a', '$title(2025)【TV动画】from b'];
      catalog.addAll(reversed ? entries.reversed : entries);
      final anchor = reversed ? 2 : 1;
      final peer = reversed ? 1 : 2;
      Future<DanmuMatchFetchResult?> select() => load(
        create(local: true), name: title, number: 13, season: 2,
        aliases: ['星轨 南方', '星轨 第二季 第2部分'],
      );
      labelOffsets[anchor] = 12;
      labelOffsets[peer] = 12;
      expect(await select(), isNull);
      labelOffsets.remove(peer);
      incomplete.add(peer);
      expect(await select(), isNull);
      incomplete
        ..clear()
        ..add(anchor);
      expect(await select(), isNull);
      expect(calls, isEmpty);
      incomplete.clear();
      expect((await select())?.episodeId, anchor * 100 + 1);
      expect(calls, [anchor * 100 + 1]);
    });
  }

  test('same-year local numbering does not hide a second absolute release', () async {
    const title = '星轨 第二季 Part 2';
    catalog.addAll([
      '$title(2026)【TV动画】from a',
      '$title(2026)【TV动画】from b',
      '$title(2025)【TV动画】from c',
    ]);
    labelOffsets.addAll({1: 12, 3: 12});
    expect(await load(
      create(local: true), name: title, number: 13, season: 2,
      aliases: ['星轨 南方', '星轨 第二季 第2部分'],
    ), isNull);
    expect(calls, isEmpty);
  });

  test('release beyond episode lookup cap still blocks selection and fallback', () async {
    catalog.addAll([...List.filled(12, 'Orbit(2002)【TV动画】from a'), 'Orbit(2025)【TV动画】from b']);
    matches.add({'episodeId': 909, 'animeTitle': 'Orbit', 'episodeTitle': '第12话'});
    expect(await load(create(local: true), name: 'Orbit'), isNull);
    expect(calls, isEmpty);
    expect(lists.length, lessThanOrEqualTo(12));
    lists.clear();
    final hit = await load(create(local: true), name: 'Orbit', file: 'Orbit (2025) S01E12.mkv');
    expect(hit?.episodeId, 1312);
    expect(calls, [1312]);
    expect(lists.length, lessThanOrEqualTo(12));
  });

  test('TV ignores identically named theatrical, special, recap and OVA catalogues', () async {
    catalog.addAll([
      '来自深渊【剧场版】',
      '来自深渊【SP】',
      '来自深渊【OVA】',
      '来自深渊(总集篇)',
      '来自深渊',
      '来自深渊【TV动画】',
    ]);
    types[5] = '电影';
    expect((await load(create()))?.episodeId, 612);
    expect(calls, [612]);
  });

  test(
    'an explicit season cannot select the bonus episode or its compilation',
    () async {
      catalog.addAll(['来自深渊', '来自深渊']);
      labels[1] = '【A】 SP12 特典';
      labels[2] = '【B】 总集篇';
      expect(await load(create()), isNull);
      expect(calls, isEmpty);
    },
  );

  test('number alone cannot make a fallback match valid', () async {
    matches.addAll([
      {'episodeId': 7, 'animeTitle': '另一部作品', 'episodeTitle': '第12话'},
      {'episodeId': 8, 'animeTitle': '来自深渊 第二季', 'episodeTitle': '第12话'},
    ]);
    expect(await load(create()), isNull);
    expect(calls, isEmpty);
  });

  test(
    'multiple remote remakes need a year before counting comments',
    () async {
      catalog.addAll(['Orbit(2002)【TV动画】from a', 'Orbit(2025)【TV动画】from b']);
      pools[212] = [for (int i = 0; i < 30; i++) comment(i, 'other $i')];
      expect(await load(create(), name: 'Orbit'), isNull);
      expect(calls, isEmpty);
      expect(
        (await load(
          create(),
          name: 'Orbit',
          file: 'Orbit (2002) S01E12.mkv',
        ))?.episodeId,
        112,
      );
      expect(calls, [112]);
    },
  );

  for (final reversed in [false, true]) {
    test(
      'local remakes need release evidence in either order ($reversed)',
      () async {
        final pair = ['Orbit(2002)【TV动画】from a', 'Orbit(2025)【TV动画】from b'];
        catalog.addAll(reversed ? pair.reversed : pair);
        expect(await load(create(local: true), name: 'Orbit'), isNull);
        expect(calls, isEmpty);
        final result = await load(
          create(local: true),
          name: 'Orbit',
          file: 'Orbit (2002) S01E12.mkv',
        );
        expect(result?.episodeId, reversed ? 212 : 112);
        expect(calls, [reversed ? 212 : 112]);
      },
    );
  }

  test('local remake ambiguity survives duplicate feeds and alternate movie prefixes', () async {
    catalog.addAll([
      'Orbit(2002)【TV动画】from a',
      'Orbit(2025)【TV动画】from b',
      'Orbit(2002)【TV动画】from c',
    ]);
    expect(await load(create(local: true), name: 'Orbit'), isNull);
    catalog
      ..clear()
      ..addAll(['剧场版 Orbit(2002)【电影】from a', 'Orbit(2025)【剧场版】from b']);
    lengths.addAll({1: 1, 2: 1});
    expect(
      await load(
        create(local: true),
        name: '剧场版 Orbit',
        number: null,
        season: null,
      ),
      isNull,
    );
    expect(calls, isEmpty);
  });

  test(
    'a stripped parenthetical sequel cannot stand in for the first season',
    () async {
      catalog.add('Orbit(续篇)【TV动画】from a');
      matches.add({
        'episodeId': 909,
        'animeTitle': 'Orbit（续篇）',
        'episodeTitle': '第12话',
      });
      expect(
        await load(create(), name: 'Orbit', file: 'Orbit S01E12.mkv'),
        isNull,
      );
      expect(calls, isEmpty);
    },
  );

  for (final marker in ['【续篇】', '[續篇]', '（続編）']) {
    test('catalogue edition $marker cannot stand in for S1', () async {
      catalog.add('Orbit$marker【TV动画】from a');
      expect(await load(create(), name: 'Orbit', file: 'Orbit S01E12.mkv'), isNull);
      expect(calls, isEmpty);
    });
    test('direct match rejects an episode marked $marker', () async {
      matches.add({
        'episodeId': 909,
        'animeTitle': 'Orbit',
        'episodeTitle': '$marker 第12话',
      });
      expect(await load(create(), name: 'Orbit', file: 'Orbit S01E12.mkv'), isNull);
      expect(calls, isEmpty);
    });
  }

  for (final label in [
    '第12话 总集篇', '【SP】 第12话', '剧场版', '【A】 第12话 OVA',
    '【续篇】第12话', '[續篇] 第12话', '第12话（続編）',
  ]) {
    test(
      'automatic TV selection rejects $label even on a bound series',
      () async {
        catalog.add('Orbit');
        labels[1] = label;
        matches.add({
          'episodeId': 909,
          'animeTitle': 'Orbit',
          'episodeTitle': label,
        });
        final client = create();
        expect(await load(client, name: 'Orbit'), isNull);
        expect(
          await client.fetchEpisodeByBangumiId(
            sourceId: 'qa',
            bangumiId: 1,
            episodeNumber: 12,
            bangumiTitle: 'Orbit',
          ),
          isNull,
        );
        expect(calls, isEmpty);
        expect(
          await client.fetchCommentsByEpisodeId(112, sourceId: 'qa'),
          hasLength(1),
        );
        expect(calls, [112]);
        catalog
          ..clear()
          ..addAll(['Orbit(2002)【TV动画】from a', 'Orbit(2002)【TV动画】from b']);
        labels
          ..clear()
          ..[2] = label;
        final primary = await load(create(local: true), name: 'Orbit');
        expect(primary?.episodeId, 112);
        expect(await primary!.fetchSupplement!(), isNull);
        expect(calls, [112, 112]);
      },
    );
  }

  test(
    'no ordinal and no supporting evidence cannot prove a release',
    () async {
      matches.add({
        'episodeId': 909,
        'animeTitle': 'Orbit',
        'episodeTitle': 'Unknown',
      });
      final client = create();
      expect(
        await load(client, name: 'Orbit', number: null, season: null),
        isNull,
      );
      expect(calls, isEmpty);
    },
  );

  test(
    'unmarked TV filename alone cannot authorize a numbered match',
    () async {
      matches.add({
        'episodeId': 909,
        'animeTitle': 'Orbit',
        'episodeTitle': '第9话',
      });
      const hash = '0123456789abcdef0123456789abcdef';
      final client = create();
      expect(
        await load(client, name: 'Orbit', number: null, season: null),
        isNull,
      );
      expect(
        await load(
          client,
          name: 'Orbit',
          number: null,
          season: null,
          hash: hash,
        ),
        isNull,
      );
      expect(calls, isEmpty);
      matches.single['matchType'] = 'hash';
      expect(
        (await load(
          client,
          name: 'Orbit',
          number: null,
          season: null,
          hash: hash,
        ))?.episodeId,
        909,
      );
      expect(calls, [909]);
    },
  );

  test('the same verified ordinal can supplement across translations', () async {
    catalog.addAll([
      '来自深渊(2017)【TV动画】from animeko',
      '来自深渊(2017)【TV动画】from dandan',
    ]);
    labels.addAll({1: '【animeko】 第12话 真实身份', 2: '【dandan】 第12话 True Identity'});
    final hit = (await load(create(local: true)))!;
    expect(hit.trusted, isTrue);
    expect((await hit.fetchSupplement!())?.episodeId, 212);
    expect(calls, [112, 212]);
  });

  test('a long endpoint list cannot trigger unlimited discovery', () async {
    expect(await load(create(endpoints: 32)), isNull);
    expect(contacted.length, lessThanOrEqualTo(4));
  });

  test(
    'quality compares actual useful coverage and preserves original payload',
    () async {
      catalog.addAll(['婚姻剧毒(2026)【TV动画】from a', '婚姻剧毒(2026)【TV动画】from b']);
      pools[103] = [
        for (int i = 0; i < 300; i++) comment(1, 'copy'),
        for (int i = 0; i < 200; i++) comment(1450, 'late $i'),
      ];
      pools[203] = [
        for (int i = 0; i < 12; i++) comment(i * 100 + 1, 'spread $i'),
        comment(1101, 'spread 11'),
        comment(1800, 'late'),
      ];
      final got = await load(
        create(),
        name: '婚姻剧毒',
        file: 'MARRIAGETOXIN - 03.mkv',
        number: 3,
      );
      expect(got?.episodeId, 203);
      expect(got?.comments, hasLength(14));
      expect(got?.quality?.rawCount, 14);
      expect(got?.quality?.effectiveCount, 12);
      expect(got?.quality?.duplicateCount, 1);
      expect(got?.quality?.invalidCount, 1);
      expect(got?.quality?.coverage, 1.0);
    },
  );

  test('more raw entries in one interval do not beat full coverage', () async {
    catalog.addAll(['来自深渊', '来自深渊']);
    pools[112] = [for (int i = 0; i < 26; i++) comment(i, 'burst $i')];
    pools[212] = [for (int i = 0; i < 24; i++) comment(i * 50, 'spread $i')];
    expect((await load(create()))?.episodeId, 212);
  });

  test('slow tied requests do not win on arrival order alone', () async {
    catalog.addAll(['来自深渊', '来自深渊']);
    delayed[112] = Completer<void>();
    started[212] = Completer<void>();
    final pending = load(create());
    await started[212]!.future;
    await Future<void>.delayed(Duration.zero);
    now = now.add(const Duration(milliseconds: 600));
    delayed[112]!.complete();
    expect((await pending)?.episodeId, 212);
  });

  test(
    'bounded episode probe and comment fan-out even on a flooded catalogue',
    () async {
      catalog.addAll(List.filled(100, '来自深渊'));
      await load(create());
      expect(lists.length, lessThanOrEqualTo(12));
      expect(peak, lessThanOrEqualTo(4));
      expect(calls.length, lessThanOrEqualTo(6));
    },
  );

  test(
    'switch during a local miss retires pending reserve and fallback requests',
    () async {
      catalog.addAll(['来自深渊(2017)【TV动画】from a', '来自深渊(2017)【TV动画】from b']);
      delayed[112] = Completer<void>();
      started[112] = Completer<void>();
      pools[112] = [];
      final client = create(local: true);
      var current = true;
      final old = load(client, execution: DanmuMatchRun(isCurrent: () => current));
      await started[112]!.future;
      current = false;
      expect((await load(client, number: 11))?.episodeId, 111);
      delayed[112]!.complete();
      expect(await old, isNull);
      expect(calls, [112, 111]);
    },
  );

  test('local sparse result is immediate with a single deferred same-release alternative', () async {
    catalog.addAll([
      '婚姻剧毒(2026)【TV动画】from animeko',
      '婚姻剧毒(2026)【TV动画】from dandan',
    ]);
    labels.addAll({1: '【animeko】 第3话 初次的对象', 2: '【dandan】 第3话 初次的对象'});
    pools[203] = [for (int i = 0; i < 1200; i++) comment(i, 'text $i')];
    final hit = (await load(create(local: true), name: '婚姻剧毒', number: 3))!;
    expect(calls, [103]);
    final supplement = await hit.fetchSupplement!();
    expect(supplement?.comments, hasLength(1200));
    expect(supplement?.quality?.coverage, 1.0);
    expect(supplement?.quality?.effectiveCount, 1200);
    expect(await hit.fetchSupplement!(), isNull);
    expect(calls, [103, 203]);
  });

  for (final (film, file) in [
    ('剧场版 OVERLORD 圣王国篇', 'Gekijouban Overlord Sei Oukoku Hen'),
    ('剧场版 来自深渊 深沉灵魂的黎明', 'Gekijouban Made in Abyss: Fukaki Tamashii no Reimei'),
  ]) {
    test('single theatrical feature $film', () async {
      catalog.addAll(['$film【TV动画】', '$film【剧场版】']);
      lengths.addAll({1: 1, 2: 1});
      final hit = await load(
        create(),
        name: film,
        file: '$file.mkv',
        number: null,
        season: null,
      );
      expect(hit?.episodeId, 201);
      expect(calls, [201]);
    });
  }

  for (final (name, part, n, expected) in [
    ('石纪元 科学与未来', 3, 25, 301),
    ('赛马娘 芦毛灰姑娘', 2, 13, 201),
  ]) {
    test('continuous number mapped only over verified parts $name', () async {
      for (int i = 1; i <= part; i++) {
        catalog.add('$name Part $i');
      }
      final got = await load(create(), name: name, number: n, season: null);
      expect(got?.episodeId, expected);
    });
  }

  test('Grand Blue S02E01 does not bind to season one', () async {
    catalog.addAll(['碧蓝之海 第一季', '碧蓝之海 第二季']);
    final hit = await load(
      create(),
      name: '碧蓝之海',
      file: 'Grand Blue 2025 S02E01.mkv',
      number: 1,
      season: 2,
    );
    expect(hit?.episodeId, 201);
  });
}
