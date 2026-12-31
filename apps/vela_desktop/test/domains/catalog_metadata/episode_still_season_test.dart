import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

http.Response _reply(Object body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);

String _image(int n) => 'https://images.example/scene-$n.jpg';

Map<String, Object> _row(
  int n, {
  int season = 2,
  String? kind,
  int? absolute,
}) => {
  'episodeNumber': n,
  'seasonNumber': season,
  'episodeType': ?kind,
  'absoluteEpisodeNumber': ?absolute,
  'image': _image(n),
};

Map<String, Object> _candidate(
  String title, {
  List<String> synonyms = const [],
  int year = 2026,
}) => {
  'id': 300,
  'title': {'native': title},
  'seasonYear': year,
  'synonyms': synonyms,
  'episodes': 13,
  'format': 'TV',
};

class _Directory {
  _Directory({
    this.search,
    this.fallback,
    this.mapping = const {'anilist_id': 300},
    required this.episodes,
    this.unavailable = false,
  });

  final List<Object> Function(String)? search;
  final BangumiDataFallbackClient? fallback;
  final Map<String, Object> mapping;
  final Map<String, Object> episodes;
  final bool unavailable;
  final titles = <String>[], ids = <String>[];
  late final client = HttpBangumiSearchClient(
    fallback: fallback,
    client: MockClient((request) async {
      if (request.method == 'POST') {
        final title = jsonDecode(request.body)['variables']['title'] as String;
        titles.add(title);
        if (unavailable) {
          return _reply({
            'errors': ['unavailable'],
          });
        }
        return _reply({
          'data': {
            'Page': {'media': search?.call(title) ?? []},
          },
        });
      }
      ids.add(request.url.query);
      return _reply({'mappings': mapping, 'episodes': episodes});
    }),
  );

  Future<Map<int, String>> fetch(
    String title, {
    String? chinese,
    List<String> aliases = const [],
    int? season,
    Map<int, DateTime?> dates = const {},
  }) => client.fetchEpisodeStills(
    501,
    name: title,
    nameCn: chinese,
    aliases: aliases,
    episodeCount: 13,
    year: 2026,
    format: 'TV',
    seasonNumber: season,
    airDates: dates,
    catalogComplete: dates.isNotEmpty,
  );
}

BangumiDataFallbackClient _offline(String site) {
  final dir = Directory.systemTemp.createTempSync();
  addTearDown(() => dir.deleteSync(recursive: true));
  final cache = File.fromUri(dir.uri.resolve('data.json'))
    ..writeAsStringSync(
      jsonEncode({
        'items': [
          {
            'type': 'tv',
            'title': 'Alpha 2',
            'sites': [
              {'site': 'bangumi', 'id': '501'},
              {'site': site, 'id': '700'},
            ],
          },
        ],
      }),
    );
  return BangumiDataFallbackClient(cache: cache);
}

void main() {
  test('only the catalogued short season spelling has a mapping, all 13 absolute rows agree', () async {
    const short = '边缘行者 第二季';
    final fixture = _Directory(
      search: (query) => query == short ? [_candidate(short)] : [],
      episodes: {
        for (var n = 13; n >= 1; n--) '$n': _row(n, absolute: 12 + n),
        'S1': _row(1, kind: 'SP'),
      },
    );
    final alignment = EpisodeAlignment(
      catalog: [
        for (var n = 1; n <= 13; n++)
          (externalEpisodeId: 100 + n, rawSort: 12 + n, kind: 0),
      ],
      isCatalogComplete: true,
      targetSeasonNumber: 2,
    );
    final rows = await fixture.fetch(
      '赛博朋克：边缘行者 2',
      dates: EpisodeStillTargets({
        for (var n = 1; n <= 13; n++) n: null,
      }, alignment),
    );
    expect(fixture.titles.first, '赛博朋克：边缘行者 2');
    expect(fixture.titles, contains(short));
    expect(fixture.titles, isNot(contains('边缘行者')));
    expect(fixture.titles.length, lessThanOrEqualTo(8));
    expect(fixture.ids, ['anilist_id=300']);
    expect(rows, {for (var n = 1; n <= 13; n++) n: _image(n)});
  });

  for (final (target, result) in [
    ('Alpha 2', 'Alpha 第二季'),
    ('Alpha Season 2', 'Alpha 2'),
    ('Alpha 2', 'Alpha S02'),
  ]) {
    test('numeric title equivalence $target -> $result', () async {
      final fixture = _Directory(
        search: (_) => [_candidate(result)],
        episodes: {'10': _row(10)},
      );
      expect(await fixture.fetch(target), {10: _image(10)});
      expect(fixture.titles, [target]);
      expect(fixture.ids, ['anilist_id=300']);
    });
  }

  for (final wrong in [
    'Alpha 1',
    'Alpha Part 2',
    'Alpha Cour 2',
    'Alpha OVA 2',
    'Alpha SP 2',
    'Alpha 重制版',
    'Alpha Remake',
    'Alpha S01',
  ]) {
    test('shared synonym cannot override primary $wrong', () async {
      final fixture = _Directory(
        search: (_) => [
          _candidate(wrong, synonyms: ['Alpha 第二季']),
        ],
        episodes: {'1': _row(1)},
      );
      expect(await fixture.fetch('Alpha 第二季'), isEmpty);
      expect(fixture.ids, isEmpty);
    });
  }

  for (final target in ['86', 'Alpha Part 2', 'Alpha Cour 2']) {
    test('$target remains a work or part, never a season suffix', () async {
      final fixture = _Directory(
        search: (_) => [_candidate(target)],
        episodes: {'1': _row(1, season: 1)},
      );
      expect(await fixture.fetch(target), {1: _image(1)});
      expect(fixture.titles, [target]);
    });
  }

  test(
    'Chinese name and supplied alias are queried after the original',
    () async {
      final fixture = _Directory(
        search: (query) =>
            query == 'Alias S02' ? [_candidate('Alias S02')] : [],
        episodes: {'1': _row(1)},
      );
      expect(
        await fixture.fetch(
          'Original S02',
          chinese: '中文 第二季',
          aliases: ['Alias S02'],
        ),
        {1: _image(1)},
      );
      expect(fixture.titles, ['Original S02', '中文 第二季', 'Alias S02']);
    },
  );

  for (final site in ['mal', 'anidb']) {
    test(
      '$site direct mapping is reprojected with numeric season evidence',
      () async {
        final fixture = _Directory(
          fallback: _offline(site),
          mapping: {'${site}_id': 700},
          episodes: {'1': _row(1, season: 1)},
        );
        expect(await fixture.fetch('Alpha', season: 1), {1: _image(1)});
        expect(await fixture.fetch('Alpha 2'), isEmpty);
        expect(await fixture.fetch('Alpha', chinese: '中文 2'), isEmpty);
        expect(fixture.ids, ['${site}_id=700']);
        expect(fixture.titles, isEmpty);
      },
    );

    test('$site does not override conflicting primary titles', () async {
      final fixture = _Directory(
        fallback: _offline(site),
        mapping: {'${site}_id': 700},
        episodes: {'1': _row(1, season: 1)},
      );
      expect(await fixture.fetch('Alpha 2', chinese: '中文 第一季'), isEmpty);
      expect(fixture.ids, isEmpty);
      expect(fixture.titles, isEmpty);
    });
  }

  test('numeric keys for specials, recaps and promotional material do not become main rows', () async {
    const labels = ['SP', ' ova ', 'OAD', 'RECAP', 'TRAILER', 'PV', 'Special'];
    final fixture = _Directory(
      search: (_) => [_candidate('Alpha 2')],
      episodes: {
        for (var n = 1; n <= labels.length; n++)
          '$n': _row(n, kind: labels[n - 1]),
        '10': _row(10, kind: 'REGULAR'),
      },
    );
    expect(await fixture.fetch('Alpha 2'), {10: _image(10)});
  });

  test('mismatched absolute episode number cannot borrow a still', () async {
    final fixture = _Directory(
      search: (_) => [_candidate('Alpha 第二季')],
      episodes: {
        for (var n = 1; n <= 13; n++)
          '$n': _row(n, absolute: n == 13 ? 26 : 12 + n),
      },
    );
    final dates = EpisodeStillTargets(
      {for (var n = 1; n <= 13; n++) n: null},
      EpisodeAlignment(
        catalog: [
          for (var n = 1; n <= 13; n++)
            (externalEpisodeId: n, rawSort: 12 + n, kind: 0),
        ],
        isCatalogComplete: true,
        targetSeasonNumber: 2,
      ),
    );
    final rows = await fixture.fetch('Alpha 第二季', dates: dates);
    expect(rows[13], isNull);
  });

  test('service failure retries, clean miss caches, mapped row without artwork never projects', () async {
    final unavailable = _Directory(episodes: {}, unavailable: true);
    final miss = _Directory(episodes: {});
    final noImage = _Directory(
      search: (_) => [_candidate('Alpha 2')],
      episodes: {'1': _row(1)..remove('image')},
    );
    for (final fixture in [unavailable, miss, noImage]) {
      expect(await fixture.fetch('Alpha 2'), isEmpty);
      expect(await fixture.fetch('Alpha 2'), isEmpty);
    }
    expect(unavailable.titles, ['Alpha 2', 'Alpha 2']);
    expect(unavailable.ids, isEmpty);
    expect(miss.titles, ['Alpha 2']);
    expect(miss.ids, isEmpty);
    expect(noImage.titles, ['Alpha 2']);
    expect(noImage.ids, ['anilist_id=300']);
  });

  for (final (target, result, allowed) in [
    ('Alpha', 'Alpha 2', false),
    ('Alpha', 'Alpha 第二季', false),
    ('Alpha', 'Alpha S01', true),
    ('Alpha 第二季', 'Alpha 第二季 Remake', false),
    ('Alpha 第二季 Remake', 'Alpha 第二季', false),
    ('Alpha 第二季 Part 1', 'Alpha 第二季 Part 2', false),
    ('Alpha 第二季 Part 2', 'Alpha 第二季 Part 2', true),
    ('Alpha 第二季', 'Alpha 第二季 OVA', false),
  ]) {
    test('primary evidence $target -> $result', () async {
      final fixture = _Directory(
        search: (_) => [
          _candidate(result, synonyms: [target]),
        ],
        episodes: {'1': _row(1, season: result.endsWith('S01') ? 1 : 2)},
      );
      final rows = await fixture.fetch(target);
      expect(rows, allowed ? {1: _image(1)} : isEmpty);
      expect(fixture.ids, allowed ? ['anilist_id=300'] : isEmpty);
    });
  }

  for (final (target, result, allowed) in [
    ('Alpha 2 Part 1', 'Alpha 第二季 Part 1', true),
    ('Alpha 第二季 Part 2', 'Alpha 2 Part 2', true),
    ('Alpha 第二季 Part 1', 'Alpha 2 Part 2', false),
    ('Alpha 2 Part 1', 'Alpha 1 Part 1', false),
    ('Alpha 第三季 Part 2', 'Alpha 3 Part 2', true),
  ]) {
    test('season and part remain independent in $target -> $result', () async {
      final fixture = _Directory(
        search: (_) => [_candidate(result)],
        episodes: {'1': _row(1, season: result.contains(' 3 ') ? 3 : 2)},
      );
      final rows = await fixture.fetch(target);
      expect(rows, allowed ? {1: _image(1)} : isEmpty);
      expect(fixture.ids, allowed ? ['anilist_id=300'] : isEmpty);
    });
  }

  for (final (target, native, allowed) in [
    ('Alpha 2', 'Alpha 2 Part-2', false),
    ('Alpha 2', 'Alpha 2 Cour.2', false),
    ('Alpha 第二季', 'Alpha 第二季 第一季', false),
    ('Alpha 第二季 第一季', 'Alpha 第二季', false),
    ('Alpha 第二季 Part 1', 'Alpha 第二季 Part 1 Part 2', false),
    ('Alpha 第二季 Part 1 Part 2', 'Alpha 第二季 Part 1', false),
    ('Alpha 2 Part 1', 'Alpha 2 Part-2', false),
    ('Alpha 2 Part 2', 'Alpha 第二季 Part-2', true),
    ('Alpha 2 Part 2', 'Alpha 第二季 Cour.2', true),
    ('Alpha 2', 'Alpha 2 Vol.2', true),
    ('Alpha 2 Part 2', 'Alpha 2 Vol.2', false),
    ('Alpha 2', 'Alpha 第二季 S02', true),
  ]) {
    test('internal title evidence $target -> $native', () async {
      final fixture = _Directory(
        search: (_) => [
          _candidate(native, synonyms: ['Alpha 第二季', target]),
        ],
        episodes: {'10': _row(10)},
      );
      final rows = await fixture.fetch(target);
      expect(rows, allowed ? {10: _image(10)} : isEmpty);
      expect(fixture.ids, allowed ? ['anilist_id=300'] : isEmpty);
    });
  }

  test('either episode type field can reject non-main artwork', () async {
    final fixture = _Directory(
      search: (_) => [_candidate('Alpha 2')],
      episodes: {
        '1': _row(1, kind: '')..['type'] = 'SP',
        '2': _row(2, kind: 'REGULAR')..['type'] = ' sp ',
        '3': _row(3, kind: 'SP')..['type'] = 'REGULAR',
        '4': _row(4, kind: 'REGULAR')..['type'] = 'REGULAR',
        '5': _row(5, kind: '')..['type'] = 'REGULAR',
      },
    );
    expect(await fixture.fetch('Alpha 2'), {4: _image(4), 5: _image(5)});
  });

  test('direct MAL also vetoes a contradictory work title', () async {
    final fixture = _Directory(
      fallback: _offline('mal'),
      mapping: {'mal_id': 700},
      episodes: {'10': _row(10)},
    );
    expect(await fixture.fetch('Alpha 第二季 第一季'), isEmpty);
    expect(fixture.titles, isEmpty);
    expect(fixture.ids, isEmpty);
  });
}
