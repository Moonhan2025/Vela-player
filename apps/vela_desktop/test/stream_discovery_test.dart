import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: const <String, String>{'content-type': 'application/json'},
    );

Map<String, Object?> _ep(int id,
    {int type = 0, num sort = 1, String name = 'ep', String nameCn = '', int? subjectId}) =>
    <String, Object?>{
      'id': id,
      'subjectID': ?subjectId,
      'type': type,
      'sort': sort,
      'name': name,
      'name_cn': nameCn,
      'nameCN': nameCn,
    };

Map<String, Object?> _subject(int id, {String name = 'Title', String nameCn = '标题'}) =>
    <String, Object?>{
      'id': id,
      'type': 2,
      'name': name,
      'name_cn': nameCn,
      'images': <String, Object?>{'common': 'https://lain.bgm.tv/cover/$id.jpg'},
    };

void main() {
  group('episode catalog negative cases', () {
    test('reports offline without data', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      final result = await client.fetchEpisodeCatalog(42);
      expect(result.status, BangumiFetchStatus.failed);
      expect(result.issue, BangumiFetchIssue.offline);
      expect(result.episodes, isEmpty);
    });

    test('reports cancelled before any request when abort already fired', () async {
      var requests = 0;
      final abort = Completer<void>()..complete();
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'total': 0, 'data': <Object?>[]});
        }),
      );
      final result = await client.fetchEpisodeCatalog(42, abortTrigger: abort.future);
      expect(result.status, BangumiFetchStatus.failed);
      expect(result.issue, BangumiFetchIssue.cancelled);
      expect(requests, 0);
    });

    test('reports http failure with status', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => http.Response('', 503)),
      );
      final result = await client.fetchEpisodeCatalog(42);
      expect(result.status, BangumiFetchStatus.failed);
      expect(result.issue, BangumiFetchIssue.httpError);
      expect(result.httpStatus, 503);
    });

    test('reports malformed episode payloads', () async {
      final bodies = <Object>[
        <String, Object?>{'total': 1, 'data': 'bad'},
        <String, Object?>{'total': '1', 'data': <Object?>[_ep(1)]},
        <String, Object?>{
          'total': 1,
          'data': <Object?>[<String, Object?>{'id': 1, 'type': 0, 'sort': '1', 'name': 'x'}],
        },
        <String, Object?>{
          'total': 1,
          'data': <Object?>[<String, Object?>{'id': 0, 'type': 0, 'sort': 1, 'name': 'x'}],
        },
        <String, Object?>{
          'total': 1,
          'data': <Object?>[<String, Object?>{'id': 1, 'type': 0, 'sort': 1, 'name': null}],
        },
      ];
      for (final body in bodies) {
        final client = HttpBangumiSearchClient(client: MockClient((_) async => _json(body)));
        final result = await client.fetchEpisodeCatalog(42);
        expect(result.status, BangumiFetchStatus.failed, reason: '$body');
        expect(result.issue, BangumiFetchIssue.invalidPayload, reason: '$body');
      }
    });

    test('fails when total changes between pages', () async {
      final requests = <int>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['offset']!);
          requests.add(offset);
          return _json(<String, Object?>{
            'total': offset == 0 ? 4 : 6,
            'data': offset == 0
                ? <Object?>[_ep(1, subjectId: 42), _ep(2, subjectId: 42)]
                : <Object?>[_ep(3, subjectId: 42), _ep(4, subjectId: 42)],
          });
        }),
      );
      final result = await client.fetchEpisodeCatalog(42, pageSize: 2);
      expect(result.status, BangumiFetchStatus.failed);
      expect(result.issue, BangumiFetchIssue.totalChanged);
      expect(result.episodes, isEmpty);
      expect(requests, [0, 2]);
    });

    test('fails on a duplicate page instead of merging', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 4,
              'data': <Object?>[_ep(1), _ep(2)],
            })),
      );
      final result = await client.fetchEpisodeCatalog(42, pageSize: 2);
      expect(result.status, BangumiFetchStatus.failed);
      expect(result.issue, BangumiFetchIssue.duplicatePage);
    });

    test('reports partial on a missing page', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _json(<String, Object?>{
            'total': 5,
            'data': offset == 0 ? <Object?>[_ep(1), _ep(2)] : <Object?>[_ep(3)],
          });
        }),
      );
      final result = await client.fetchEpisodeCatalog(42, pageSize: 2);
      expect(result.status, BangumiFetchStatus.partial);
      expect(result.issue, BangumiFetchIssue.missingPage);
      expect(result.expectedTotal, 5);
      expect(result.episodes.map((e) => e.externalId), [1, 2, 3]);
    });

    test('reports partial when the page budget is exhausted', () async {
      var requests = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          requests++;
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _json(<String, Object?>{
            'total': 5,
            'data': <Object?>[
              _ep(offset + 1, subjectId: 42),
              _ep(offset + 2, subjectId: 42),
            ],
          });
        }),
      );
      final result = await client.fetchEpisodeCatalog(42, pageSize: 2, maxPages: 2);
      expect(result.status, BangumiFetchStatus.partial);
      expect(result.issue, BangumiFetchIssue.pageBudget);
      expect(result.episodes, hasLength(4));
      expect(requests, 2);
    });

    test('rejects invalid arguments without network', () async {
      var requests = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'total': 0, 'data': <Object?>[]});
        }),
      );
      expect((await client.fetchEpisodeCatalog(0)).issue, BangumiFetchIssue.invalidArgument);
      expect((await client.fetchEpisodeCatalog(1, pageSize: 0)).issue,
          BangumiFetchIssue.invalidArgument);
      expect((await client.fetchEpisodeCatalog(1, maxPages: 0)).issue,
          BangumiFetchIssue.invalidArgument);
      expect(requests, 0);
    });
  });

  group('episode catalog content', () {
    test('keeps duplicate sorts, order, external ids, raw sort and titles', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 3,
              'data': <Object?>[
                _ep(10, sort: 1, name: 'raw one', nameCn: '第一话'),
                _ep(11, sort: 1, name: 'raw two', nameCn: ''),
                _ep(12, sort: 0, name: 'prologue'),
              ],
            })),
      );
      final result = await client.fetchEpisodeCatalog(42);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.expectedTotal, 3);
      expect(result.episodes.map((e) => e.externalId), [10, 11, 12]);
      expect(result.episodes.map((e) => e.order), [0, 1, 2]);
      expect(result.episodes.map((e) => e.rawSort), [1, 1, 0]);
      expect(result.episodes.map((e) => e.displayNumber), ['01', '01', '00']);
      expect(result.episodes.map((e) => e.title), ['第一话', 'raw two', 'prologue']);
    });

    test('formats zero, fractions and special types', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 9,
              'data': <Object?>[
                _ep(1, type: 0, sort: 0),
                _ep(2, type: 0, sort: 0.5),
                _ep(3, type: 0, sort: 5.5),
                _ep(4, type: 1, sort: 1),
                _ep(5, type: 2, sort: 2),
                _ep(6, type: 3, sort: 1),
                _ep(7, type: 4, sort: 1.5),
                _ep(8, type: 5, sort: 3),
                _ep(9, type: 6, sort: 1),
              ],
            })),
      );
      final result = await client.fetchEpisodeCatalog(42);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.episodes.map((e) => e.type), [0, 0, 0, 1, 2, 3, 4, 5, 6]);
      expect(result.episodes.map((e) => e.rawSort), [0, 0.5, 5.5, 1, 2, 1, 1.5, 3, 1]);
      expect(result.episodes.map((e) => e.displayNumber),
          ['00', '0.5', '5.5', 'SP1', 'OP2', 'ED1', 'PV1.5', 'CM3', 'OTH1']);
    });

    test('pages through all offsets without a type filter', () async {
      final requests = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          requests.add(request.url);
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _json(<String, Object?>{
            'total': 3,
            'data': offset == 0
                ? <Object?>[_ep(1, subjectId: 7), _ep(2, subjectId: 7)]
                : <Object?>[_ep(3, subjectId: 7)],
          });
        }),
      );
      final result = await client.fetchEpisodeCatalog(7, pageSize: 2);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.episodes.map((e) => e.order), [0, 1, 2]);
      expect(requests.map((u) => u.path), ['/p1/subjects/7/episodes', '/p1/subjects/7/episodes']);
      expect(requests.map((u) => u.queryParameters['limit']), ['2', '2']);
      expect(requests.map((u) => u.queryParameters['offset']), ['0', '2']);
      expect(requests.every((u) => !u.queryParameters.containsKey('type')), isTrue);
    });

    test('accepts an empty complete catalog', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{'total': 0, 'data': <Object?>[]})),
      );
      final result = await client.fetchEpisodeCatalog(7);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.episodes, isEmpty);
    });

    test('episodeTitles keeps legacy strict behavior and query', () async {
      final requests = <Uri>[];
      final client = HttpBangumiSearchClient(
        baseUrl: 'https://api.bgm.tv',
        client: MockClient((request) async {
          requests.add(request.url);
          return _json(<String, Object?>{
            'total': 2,
            'data': <Object?>[
              _ep(1, sort: 1, name: 'one', nameCn: '一'),
              _ep(2, sort: 2, name: 'two'),
            ],
          });
        }),
      );
      expect(await client.episodeTitles(9), {1: '一', 2: 'two'});
      expect(requests.single.queryParameters['type'], '0');
      expect(requests.single.queryParameters['limit'], '100');

      final badBodies = <Map<String, Object?>>[
        <String, Object?>{
          'total': 1,
          'data': <Object?>[_ep(1, sort: 1.5)],
        },
        <String, Object?>{
          'total': 2,
          'data': <Object?>[_ep(1, sort: 1), _ep(2, sort: 1)],
        },
        <String, Object?>{
          'total': 2,
          'data': <Object?>[_ep(1, sort: 1)],
        },
      ];
      for (final body in badBodies) {
        final strictClient = HttpBangumiSearchClient(client: MockClient((_) async => _json(body)));
        expect(await strictClient.episodeTitles(9), isEmpty, reason: '$body');
      }
    });
  });

  group('discovery entry points', () {
    test('calendar parses weekdays and subjects from a list response', () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _json(<Object?>[
            <String, Object?>{
              'weekday': <String, Object?>{'id': 1, 'en': 'Mon', 'cn': '星期一', 'ja': '月曜日'},
              'items': <Object?>[_subject(100)],
            },
            <String, Object?>{
              'weekday': <String, Object?>{'id': 2, 'en': 'Tue', 'cn': '星期二', 'ja': '火曜日'},
              'items': <Object?>[],
            },
          ]);
        }),
      );
      final result = await client.fetchCalendar();
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.days, hasLength(2));
      expect(result.days.first.weekdayId, 1);
      expect(result.days.first.weekdayCn, '星期一');
      expect(result.days.first.items.single.id, 100);
      expect(result.days.first.items.single.coverUrl, 'https://lain.bgm.tv/cover/100.jpg');
      expect(captured!.method, 'GET');
      expect(captured!.url.path, '/calendar');
      expect(captured!.headers['User-Agent'], contains('VelaPlayer/'));
    });

    test('calendar distinguishes malformed, offline and cancelled', () async {
      final malformed = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{'not': 'a list'})),
      );
      expect((await malformed.fetchCalendar()).issue, BangumiFetchIssue.invalidPayload);

      final offline = HttpBangumiSearchClient(
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      expect((await offline.fetchCalendar()).issue, BangumiFetchIssue.offline);

      var requests = 0;
      final abort = Completer<void>()..complete();
      final cancelled = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<Object?>[]);
        }),
      );
      final cancelledResult = await cancelled.fetchCalendar(abortTrigger: abort.future);
      expect(cancelledResult.issue, BangumiFetchIssue.cancelled);
      expect(requests, 0);
    });

    test('current season derives the quarter range from the clock', () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _json(<String, Object?>{
            'data': <Object?>[_subject(200)],
            'total': 21,
          });
        }),
      );
      final result = await client.fetchCurrentSeason(
        limit: 7,
        offset: 14,
        now: DateTime.utc(2026, 12, 3),
      );
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.items.single.id, 200);
      expect(result.total, 21);
      expect(result.limit, 7);
      expect(result.offset, 14);
      expect(captured!.method, 'POST');
      expect(captured!.url.path, '/v0/search/subjects');
      expect(captured!.url.queryParameters['limit'], '7');
      expect(captured!.url.queryParameters['offset'], '14');
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], '');
      expect(body['sort'], 'heat');
      final filter = body['filter'] as Map<String, Object?>;
      expect(filter['type'], <int>[2]);
      expect(filter['air_date'], <String>['>=2026-10-01', '<2027-01-01']);
    });

    test('future season empty 200 response completes instead of failing as invalidPayload', () async {
      final client = HttpBangumiSearchClient(
        clock: () => DateTime.utc(2027, 1, 2),
        client: MockClient((_) async => _json(<String, Object?>{'data': <Object?>[], 'total': 0})),
      );
      final futureEmpty = await client.fetchCurrentSeason(now: DateTime.utc(2028, 10, 1));
      expect(futureEmpty.status, BangumiFetchStatus.complete);
      expect(futureEmpty.items, isEmpty);
      expect(futureEmpty.issue, isNull);

      final malformed = HttpBangumiSearchClient(
        clock: () => DateTime.utc(2027, 1, 2),
        client: MockClient((_) async => _json(<String, Object?>{'data': 'bad', 'total': 0})),
      );
      final bad = await malformed.fetchCurrentSeason(now: DateTime.utc(2028, 10, 1));
      expect(bad.status, BangumiFetchStatus.failed);
      expect(bad.issue, BangumiFetchIssue.invalidPayload);
    });

    test('popular discovery uses heat sort with the required empty keyword', () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _json(<String, Object?>{
            'data': <Object?>[_subject(300)],
            'total': 1,
          });
        }),
      );
      final result = await client.fetchPopular(limit: 5, offset: 10);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.items.single.id, 300);
      expect(captured!.method, 'POST');
      expect(captured!.url.queryParameters['limit'], '5');
      expect(captured!.url.queryParameters['offset'], '10');
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], '');
      expect(body['sort'], 'heat');
      expect((body['filter'] as Map<String, Object?>)['type'], <int>[2]);
    });

    test('searchAnimePage sends pagination and exact keyword', () async {
      http.Request? captured;
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          captured = request;
          return _json(<String, Object?>{
            'data': <Object?>[_subject(400, name: 'Frieren', nameCn: '葬送的芙莉莲')],
            'total': 25,
          });
        }),
      );
      final result = await client.searchAnimePage(' Frieren ', limit: 5, offset: 10);
      expect(result.status, BangumiFetchStatus.complete);
      expect(result.total, 25);
      expect(result.items.single.name, 'Frieren');
      expect(captured!.url.path, '/v0/search/subjects');
      expect(captured!.url.queryParameters['limit'], '5');
      expect(captured!.url.queryParameters['offset'], '10');
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], 'Frieren');
      expect((body['filter'] as Map<String, Object?>)['type'], <int>[2]);
    });

    test('searchAnimePage rejects empty keyword and bad paging without network', () async {
      var requests = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );
      expect((await client.searchAnimePage('   ')).issue, BangumiFetchIssue.invalidArgument);
      expect((await client.searchAnimePage('x', limit: 0)).issue, BangumiFetchIssue.invalidArgument);
      expect((await client.searchAnimePage('x', limit: 101)).issue,
          BangumiFetchIssue.invalidArgument);
      expect((await client.searchAnimePage('x', offset: -1)).issue,
          BangumiFetchIssue.invalidArgument);
      expect(requests, 0);
    });

    test('discovery pages distinguish offline, http, cancelled and malformed', () async {
      final offline = HttpBangumiSearchClient(
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      expect((await offline.fetchCurrentSeason()).issue, BangumiFetchIssue.offline);
      expect((await offline.searchAnimePage('x')).issue, BangumiFetchIssue.offline);

      final httpError = HttpBangumiSearchClient(
        client: MockClient((_) async => http.Response('', 429)),
      );
      final failedPage = await httpError.fetchPopular();
      expect(failedPage.issue, BangumiFetchIssue.httpError);
      expect(failedPage.httpStatus, 429);

      final malformed = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{'data': 'bad', 'total': 1})),
      );
      expect((await malformed.searchAnimePage('x')).issue, BangumiFetchIssue.invalidPayload);

      var requests = 0;
      final abort = Completer<void>()..complete();
      final cancelled = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );
      expect((await cancelled.searchAnimePage('x', abortTrigger: abort.future)).issue,
          BangumiFetchIssue.cancelled);
      expect(requests, 0);
    });
  });

  group('discovery store TTL and preservation', () {
    test('does not prefetch and keeps expired values readable until refresh', () async {
      var now = DateTime.utc(2026, 5, 15, 12);
      var version = 1;
      var requests = 0;
      final client = HttpBangumiSearchClient(
        clock: () => now,
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{
            'data': <Object?>[_subject(version)],
            'total': 1,
          });
        }),
      );
      final store = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        ttl: const Duration(minutes: 10),
      );
      expect(store.readCurrentSeason(limit: 2, offset: 0), isNull);
      expect(store.readPopular(limit: 2, offset: 0), isNull);
      expect(store.readCalendar(), isNull);
      expect(store.readEpisodeCatalog(7), isNull);
      expect(requests, 0);

      final first = await store.refreshCurrentSeason(limit: 2, offset: 0);
      expect(first.status, BangumiFetchStatus.complete);
      expect(first.preservedPrevious, isFalse);
      expect(first.stale, isFalse);
      expect(first.value!.items.single.id, 1);
      expect(first.value!.offset, 0);
      expect(first.snapshot!.fetchedAt, now);
      expect(first.snapshot!.expiresAt, now.add(const Duration(minutes: 10)));
      expect(requests, 1);

      now = now.add(const Duration(minutes: 5));
      var stale = store.readCurrentSeason(limit: 2, offset: 0);
      expect(stale, isNotNull);
      expect(stale!.isExpiredAt(now), isFalse);
      expect(stale.value.items.single.id, 1);

      now = now.add(const Duration(minutes: 6));
      stale = store.readCurrentSeason(limit: 2, offset: 0);
      expect(stale, isNotNull);
      expect(stale!.isExpiredAt(now), isTrue);
      expect(stale.value.items.single.id, 1);
      expect(requests, 1);

      version = 2;
      final refreshed = await store.refreshCurrentSeason(limit: 2, offset: 0);
      expect(refreshed.status, BangumiFetchStatus.complete);
      expect(refreshed.preservedPrevious, isFalse);
      expect(refreshed.stale, isFalse);
      expect(refreshed.value!.items.single.id, 2);
      expect(refreshed.snapshot!.fetchedAt, now);
      expect(requests, 2);

      final fresh = store.readCurrentSeason(limit: 2, offset: 0);
      expect(fresh!.value.items.single.id, 2);
      expect(fresh.isExpiredAt(now), isFalse);
    });

    final anomalyCases =
        <({String name, int maxPages, BangumiFetchStatus status, BangumiFetchIssue issue})>[
      (
        name: 'total_change',
        maxPages: 20,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.totalChanged,
      ),
      (
        name: 'duplicate_page',
        maxPages: 20,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.duplicatePage,
      ),
      (
        name: 'missing_page',
        maxPages: 20,
        status: BangumiFetchStatus.partial,
        issue: BangumiFetchIssue.missingPage,
      ),
      (
        name: 'page_budget',
        maxPages: 2,
        status: BangumiFetchStatus.partial,
        issue: BangumiFetchIssue.pageBudget,
      ),
      (
        name: 'cancelled',
        maxPages: 20,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.cancelled,
      ),
      (
        name: 'offline',
        maxPages: 20,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.offline,
      ),
    ];

    for (final anomaly in anomalyCases) {
      test('preserves previous catalog on ${anomaly.name}', () async {
        var phase = 0;
        final abort = Completer<void>();
        final client = HttpBangumiSearchClient(
          client: MockClient((request) async {
            if (phase == 0) {
              return _json(<String, Object?>{
                'total': 2,
                'data': <Object?>[_ep(1), _ep(2)],
              });
            }
            switch (anomaly.name) {
              case 'offline':
                throw http.ClientException('offline');
              case 'total_change':
                final offset = int.parse(request.url.queryParameters['offset']!);
                return _json(<String, Object?>{
                  'total': offset == 0 ? 4 : 6,
                  'data': offset == 0
                      ? <Object?>[_ep(1), _ep(2)]
                      : <Object?>[_ep(3), _ep(4)],
                });
              case 'duplicate_page':
                return _json(<String, Object?>{
                  'total': 4,
                  'data': <Object?>[_ep(1), _ep(2)],
                });
              case 'missing_page':
                final offset = int.parse(request.url.queryParameters['offset']!);
                return _json(<String, Object?>{
                  'total': 4,
                  'data': offset == 0
                      ? <Object?>[_ep(1), _ep(2)]
                      : <Object?>[_ep(3)],
                });
              case 'page_budget':
                final offset = int.parse(request.url.queryParameters['offset']!);
                return _json(<String, Object?>{
                  'total': 5,
                  'data': <Object?>[_ep(offset + 1), _ep(offset + 2)],
                });
              default:
                return _json(<String, Object?>{'total': 0, 'data': <Object?>[]});
            }
          }),
        );
        final store = BangumiDiscoveryStore(client: client);
        final first = await store.refreshEpisodeCatalog(
          7,
          pageSize: 2,
          maxPages: anomaly.maxPages,
        );
        expect(first.status, BangumiFetchStatus.complete);
        final oldSnapshot = store.readEpisodeCatalog(7);
        expect(oldSnapshot, isNotNull);

        phase = 1;
        if (anomaly.name == 'cancelled') abort.complete();
        final second = await store.refreshEpisodeCatalog(
          7,
          pageSize: 2,
          maxPages: anomaly.maxPages,
          abortTrigger: anomaly.name == 'cancelled' ? abort.future : null,
        );
        expect(second.status, anomaly.status, reason: anomaly.name);
        expect(second.issue, anomaly.issue, reason: anomaly.name);
        expect(second.preservedPrevious, isTrue, reason: anomaly.name);
        expect(identical(second.snapshot, oldSnapshot), isTrue, reason: anomaly.name);
        expect(store.readEpisodeCatalog(7)!.value.episodes.map((e) => e.externalId), [1, 2],
            reason: anomaly.name);
      });
    }

    test('calendar keeps stale value when refresh fails and replaces after refresh', () async {
      var now = DateTime.utc(2026, 5, 15, 12);
      var fail = false;
      var version = 1;
      final client = HttpBangumiSearchClient(
        clock: () => now,
        client: MockClient((_) async {
          if (fail) throw http.ClientException('offline');
          return _json(<Object?>[
            <String, Object?>{
              'weekday': <String, Object?>{'id': 1, 'en': 'Mon', 'cn': '星期一', 'ja': '月曜日'},
              'items': <Object?>[_subject(version)],
            },
          ]);
        }),
      );
      final store = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        ttl: const Duration(minutes: 5),
      );
      final first = await store.refreshCalendar();
      expect(first.status, BangumiFetchStatus.complete);
      final old = store.readCalendar();
      expect(old!.value.days.single.items.single.id, 1);

      now = now.add(const Duration(minutes: 6));
      expect(store.readCalendar()!.isExpiredAt(now), isTrue);
      fail = true;
      final preserved = await store.refreshCalendar();
      expect(preserved.status, BangumiFetchStatus.failed);
      expect(preserved.issue, BangumiFetchIssue.offline);
      expect(preserved.preservedPrevious, isTrue);
      expect(preserved.stale, isTrue);
      expect(identical(preserved.snapshot, old), isTrue);
      expect(store.readCalendar()!.value.days.single.items.single.id, 1);

      fail = false;
      version = 2;
      final refreshed = await store.refreshCalendar();
      expect(refreshed.status, BangumiFetchStatus.complete);
      expect(refreshed.stale, isFalse);
      expect(store.readCalendar()!.value.days.single.items.single.id, 2);
    });

    test('popular and exact search pages are cached on demand and keep old on failure',
        () async {
      var now = DateTime.utc(2026, 5, 15, 12);
      var fail = false;
      var version = 1;
      final client = HttpBangumiSearchClient(
        clock: () => now,
        client: MockClient((_) async {
          if (fail) throw http.ClientException('offline');
          return _json(<String, Object?>{
            'data': <Object?>[_subject(version)],
            'total': 1,
          });
        }),
      );
      final store = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        ttl: const Duration(minutes: 10),
      );
      final popular = await store.refreshPopular(limit: 3, offset: 0);
      expect(popular.status, BangumiFetchStatus.complete);
      expect(store.readPopular(limit: 3, offset: 0)!.value.items.single.id, 1);
      expect(store.readPopular(limit: 3, offset: 3), isNull);

      final search = await store.refreshSearchPage(' Frieren ', limit: 5, offset: 10);
      expect(search.status, BangumiFetchStatus.complete);
      expect(store.readSearchPage('frieren', limit: 5, offset: 10)!.value.items.single.id, 1);

      final oldPopular = store.readPopular(limit: 3, offset: 0);
      fail = true;
      final failed = await store.refreshPopular(limit: 3, offset: 0);
      expect(failed.status, BangumiFetchStatus.failed);
      expect(failed.preservedPrevious, isTrue);
      expect(identical(failed.snapshot, oldPopular), isTrue);
      expect(store.readPopular(limit: 3, offset: 0)!.value.items.single.id, 1);

      fail = false;
      version = 2;
      final refreshed = await store.refreshPopular(limit: 3, offset: 0);
      expect(refreshed.status, BangumiFetchStatus.complete);
      expect(store.readPopular(limit: 3, offset: 0)!.value.items.single.id, 2);
    });
  });

  group('S3-I-02 search variant continuation', () {
    test('keeps resolved variant across 10-minute TTL expiry', () async {
      var now = DateTime.utc(2026, 12, 27, 10);
      final requests = <(String, String?)>[];
      final client = HttpBangumiSearchClient(
        clock: () => now,
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          final offset = request.url.queryParameters['offset'];
          requests.add((kw, offset));
          if (kw == 'Alpha') {
            return _json(<String, Object?>{
              'data': offset == '0'
                  ? <Object?>[_subject(1), _subject(2)]
                  : <Object?>[_subject(3)],
              'total': 3,
            });
          }
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );

      final first = await client.searchAnimePage('Alpha S2', limit: 2, offset: 0);
      expect(first.items.map((e) => e.id), [1, 2]);
      expect(requests, [('Alpha S2', '0'), ('Alpha', '0')]);

      now = now.add(const Duration(minutes: 11));
      final second = await client.searchAnimePage('Alpha S2', limit: 2, offset: 2);
      expect(requests.last, ('Alpha', '2'));
      expect(second.items.map((e) => e.id), [3]);
    });

    test('keeps resolved variant after page-0 cache eviction and resets on fresh page-0', () async {
      var primaryReady = false;
      final requests = <(String, String?)>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          final offset = request.url.queryParameters['offset'];
          requests.add((kw, offset));
          if (kw == 'Beta' || (primaryReady && kw == 'Beta S2')) {
            return _json(<String, Object?>{
              'data': offset == '0'
                  ? <Object?>[_subject(11), _subject(12)]
                  : <Object?>[_subject(13)],
              'total': 3,
            });
          }
          if (kw.startsWith('Plain ')) {
            return _json(<String, Object?>{'data': <Object?>[_subject(99)], 'total': 1});
          }
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );

      final first = await client.searchAnimeBasePage('Beta S2', limit: 2, offset: 0);
      expect(first.items.map((e) => e.id), [11, 12]);
      for (var i = 0; i < 65; i++) {
        await client.searchAnimeBasePage('Plain $i', limit: 2, offset: 0);
      }

      final second = await client.searchAnimeBasePage('Beta S2', limit: 2, offset: 2);
      expect(requests.last, ('Beta', '2'));
      expect(second.items.map((e) => e.id), [13]);

      primaryReady = true;
      await client.searchAnimeBasePage('Beta S2', limit: 2, offset: 0, bypassCache: true);
      await client.searchAnimeBasePage('Beta S2', limit: 2, offset: 2);
      expect(requests.last, ('Beta S2', '2'));
    });

    test('isolates variant term across different baseUrl sources and keeps map bounded', () async {
      final requests = <(String, String, String?)>[];
      MockClient handler() => MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final kw = body['keyword'] as String;
            final offset = request.url.queryParameters['offset'];
            requests.add((request.url.host, kw, offset));
            if (kw == 'Gamma' || (kw.startsWith('Var') && !kw.endsWith(' S2'))) {
              return _json(<String, Object?>{
                'data': <Object?>[_subject(1)],
                'total': 3,
              });
            }
            return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
          });

      final clientA = HttpBangumiSearchClient(baseUrl: 'https://a.example', client: handler());
      await clientA.searchAnimeBasePage('Gamma S2', limit: 2, offset: 0);
      final clientB = HttpBangumiSearchClient(baseUrl: 'https://b.example', client: handler());
      await clientB.searchAnimeBasePage('Gamma S2', limit: 2, offset: 2);
      expect(requests.last, ('b.example', 'Gamma S2', '2'));

      for (var i = 0; i < 70; i++) {
        await clientA.searchAnimeBasePage('Var$i S2', limit: 2, offset: 0);
      }
      await clientA.searchAnimeBasePage('Var69 S2', limit: 2, offset: 2);
      expect(requests.last, ('a.example', 'Var69', '2'));
      // Oldest variant mapping was evicted to keep the map bounded at 64.
      await clientA.searchAnimeBasePage('Var0 S2', limit: 2, offset: 2);
      expect(requests.last, ('a.example', 'Var0 S2', '2'));
    });

    test('cancelled page-0 variant request does not pollute continuation term', () async {
      final abort = Completer<void>();
      final started = Completer<void>();
      final requests = <(String, String?)>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          final offset = request.url.queryParameters['offset'];
          requests.add((kw, offset));
          if (kw == 'Delta' && offset == '0' && !started.isCompleted) {
            started.complete();
            await Future<void>.delayed(const Duration(milliseconds: 10));
            return _json(<String, Object?>{'data': <Object?>[_subject(1)], 'total': 3});
          }
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );

      final pending = client.searchAnimeBasePage(
        'Delta S2',
        limit: 2,
        offset: 0,
        abortTrigger: abort.future,
      );
      await started.future;
      abort.complete();
      final cancelled = await pending;
      expect(cancelled.issue, BangumiFetchIssue.cancelled);

      await client.searchAnimeBasePage('Delta S2', limit: 2, offset: 2);
      expect(requests.last, ('Delta S2', '2'));
    });
  });
}
