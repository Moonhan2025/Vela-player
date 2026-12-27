import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: const <String, String>{'content-type': 'application/json'},
    );

Map<String, Object?> _subject(
  int id, {
  String name = 'Title',
  String nameCn = '',
  int? episodeCount,
}) =>
    <String, Object?>{
      'id': id,
      'type': 2,
      'name': name,
      'name_cn': nameCn,
      'eps': episodeCount,
      'images': <String, Object?>{'common': 'https://lain.bgm.tv/cover/$id.jpg'},
    };

BangumiSubjectCandidate _candidate(
  int id, {
  String name = 'Title',
  String nameCn = '',
  int? episodeCount,
}) =>
    BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      episodeCount: episodeCount,
    );

Map<String, Object?> _ep(
  int id, {
  int type = 0,
  num sort = 1,
  String name = 'ep',
  String nameCn = '',
  int? subjectId,
}) =>
    <String, Object?>{
      'id': id,
      'subjectID': ?subjectId,
      'type': type,
      'sort': sort,
      'name': name,
      'name_cn': nameCn,
      'nameCN': nameCn,
    };

StreamDiscoveryPageRequest _request(
  StreamDiscoverySection section, {
  int page = 0,
  int pageSize = 20,
  String query = '',
  bool refresh = false,
  Future<void>? abortTrigger,
}) =>
    StreamDiscoveryPageRequest(
      section: section,
      page: page,
      pageSize: pageSize,
      query: query,
      refresh: refresh,
      abortTrigger: abortTrigger ?? Completer<void>().future,
    );

void main() {
  group('F2 loaders backed by F1 store', () {
    test('current season loader pages and sends required empty keyword', () async {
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
      final store = BangumiDiscoveryStore(client: client);
      final loader = store.currentSeasonLoader(now: DateTime.utc(2026, 12, 3));
      final result = await loader(
        _request(StreamDiscoverySection.currentSeason, page: 1, pageSize: 7),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.items.map((s) => s.id), [200]);
      expect(result.hasMore, isTrue);
      expect(result.stale, isFalse);
      expect(result.offline, isFalse);
      expect(captured!.method, 'POST');
      expect(captured!.url.path, '/v0/search/subjects');
      expect(captured!.url.queryParameters['limit'], '7');
      expect(captured!.url.queryParameters['offset'], '7');
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], '');
      expect(body['sort'], 'heat');
      expect((body['filter'] as Map<String, Object?>)['air_date'],
          <String>['>=2026-10-01', '<2027-01-01']);
    });

    test('popular loader sends empty keyword and maps last page', () async {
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
      final store = BangumiDiscoveryStore(client: client);
      final result = await store.popularLoader()(
        _request(StreamDiscoverySection.popular, pageSize: 5),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.items.single.id, 300);
      expect(result.hasMore, isFalse);
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], '');
      expect(body['sort'], 'heat');
      expect((body['filter'] as Map<String, Object?>)['type'], <int>[2]);
    });

    test('calendar loader maps weekday labels and items', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<Object?>[
              <String, Object?>{
                'weekday': <String, Object?>{
                  'id': 1,
                  'en': 'Mon',
                  'cn': '星期一',
                  'ja': '月曜日',
                },
                'items': <Object?>[_subject(500)],
              },
              <String, Object?>{
                'weekday': <String, Object?>{
                  'id': 2,
                  'en': 'Tue',
                  'cn': '',
                  'ja': '',
                },
                'items': <Object?>[],
              },
            ])),
      );
      final store = BangumiDiscoveryStore(client: client);
      final result = await store.calendarLoader()(
        _request(StreamDiscoverySection.calendar),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.hasMore, isFalse);
      expect(result.calendarDays, hasLength(2));
      expect(result.calendarDays.first.label, '星期一');
      expect(result.calendarDays.first.weekdayId, 1);
      expect(result.calendarDays.first.items.single.id, 500);
      expect(result.calendarDays[1].label, 'Tue');
      expect(result.calendarDays[1].weekdayId, 2);
      expect(result.calendarDays[1].items, isEmpty);
    });

    test('calendar loader preserves weekdayId for sparse/reordered days, knownWeek and fallback',
        () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<Object?>[
              <String, Object?>{
                'weekday': <String, Object?>{'id': 7, 'cn': '星期日'},
                'items': <Object?>[_subject(700)],
              },
              <String, Object?>{
                'weekday': <String, Object?>{'id': 3, 'cn': '星期三'},
                'items': <Object?>[_subject(300)],
              },
              <String, Object?>{
                'weekday': <String, Object?>{'id': 1, 'cn': '星期一'},
                'items': <Object?>[_subject(100)],
              },
            ])),
      );
      final store = BangumiDiscoveryStore(client: client);
      final reordered = await store.calendarLoader()(
        _request(StreamDiscoverySection.calendar),
      );
      expect(reordered.calendarDays.map((d) => d.weekdayId), [7, 3, 1]);

      // _knownWeek path (anchor != null) preserves weekdayId.
      final epClient = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 1,
              'data': <Object?>[
                <String, Object?>{
                  'id': 1,
                  'type': 0,
                  'sort': 1,
                  'name': 'ep1',
                  'airdate': '2026-12-30', // Wednesday
                },
              ],
            })),
      );
      final epStore = BangumiDiscoveryStore(client: epClient);
      await epStore.refreshEpisodeCatalog(300);
      final knownWeek = await epStore.calendarLoader()(
        StreamDiscoveryPageRequest(
          section: StreamDiscoverySection.calendar,
          page: 0,
          pageSize: 20,
          query: '',
          refresh: false,
          abortTrigger: Completer<void>().future,
          anchor: DateTime(2026, 12, 31),
          knownSubjects: [_candidate(300, nameCn: '跨年番')],
        ),
      );
      expect(knownWeek.calendarDays.map((d) => d.weekdayId), [3]);
      expect(knownWeek.calendarDays.single.label, '星期三');

      // Offline bangumi-data fallback preserves weekdayId.
      final tempDir = Directory.systemTemp.createTempSync('vela_i03_fallback_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final offlineStore = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((_) async => throw http.ClientException('offline')),
        ),
      );
      final fallback = BangumiDataFallbackClient(
        cache: File('${tempDir.path}/bangumi-data.json'),
        download: () async => utf8.encode(
          '{"items":[{"type":"tv","begin":"2026-12-27T12:00:00","title":"Sunday Show","sites":[{"site":"bangumi","id":"707"}]}]}',
        ),
      );
      final offline = await offlineStore.calendarLoader(
        now: DateTime(2026, 12, 27),
        fallback: fallback,
      )(_request(StreamDiscoverySection.calendar));
      expect(offline.calendarDays.map((d) => d.weekdayId), [7]);
    });

    test('search loader sends trimmed keyword and offset', () async {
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
      final store = BangumiDiscoveryStore(client: client);
      final result = await store.searchLoader()(
        _request(
          StreamDiscoverySection.search,
          page: 2,
          pageSize: 5,
          query: ' Frieren ',
        ),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.items.single.id, 400);
      expect(result.hasMore, isTrue);
      expect(captured!.url.queryParameters['limit'], '5');
      expect(captured!.url.queryParameters['offset'], '10');
      final body = jsonDecode(captured!.body) as Map<String, Object?>;
      expect(body['keyword'], 'Frieren');
    });

    test('loaders propagate abort and map cancelled', () async {
      var requests = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'data': <Object?>[], 'total': 0});
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final abort = Completer<void>()..complete();
      final result = await store.currentSeasonLoader()(
        _request(StreamDiscoverySection.currentSeason, abortTrigger: abort.future),
      );
      expect(result.status, StreamDiscoveryPageStatus.cancelled);
      expect(result.message, '已取消加载');
      expect(result.items, isEmpty);
      expect(requests, 0);
    });

    test('offline refresh returns cached items as stale readable', () async {
      var offline = false;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          if (offline) throw http.ClientException('offline');
          return _json(<String, Object?>{
            'data': <Object?>[_subject(1), _subject(2)],
            'total': 4,
          });
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final loader = store.popularLoader();
      final first = await loader(
        _request(StreamDiscoverySection.popular, pageSize: 2),
      );
      expect(first.status, StreamDiscoveryPageStatus.complete);
      expect(first.items.map((s) => s.id), [1, 2]);
      expect(first.hasMore, isTrue);

      offline = true;
      final second = await loader(
        _request(StreamDiscoverySection.popular, pageSize: 2, refresh: true),
      );
      expect(second.status, StreamDiscoveryPageStatus.failed);
      expect(second.stale, isTrue);
      expect(second.offline, isTrue);
      expect(second.items.map((s) => s.id), [1, 2]);
      expect(second.hasMore, isTrue);
      expect(second.message, isNotNull);
    });
  });

  group('work detail binding', () {
    test('2000 episodes project once after paging and share immutable rules', () async {
      var pages = 0;
      var localLoads = 0;
      var resumeLoads = 0;
      final client = HttpBangumiSearchClient(client: MockClient((request) async {
        final offset = int.parse(request.url.queryParameters['offset']!);
        pages++;
        return _json({
          'total': 2000,
          'data': [
            for (var i = offset + 1; i <= offset + 100; i++) _ep(i, sort: i, subjectId: 11),
          ],
        });
      }));
      addTearDown(client.close);
      final rules = [const WorkPlaySourceViewData(sourceId: 'rule', displayName: 'Rule')];
      final model = await loadStreamWorkDetail(
        store: BangumiDiscoveryStore(client: client),
        subject: _candidate(11, name: '作品'),
        subjectDetail: BangumiSubjectDetail(subjectId: 12, nameCn: '另一作品'),
        sharedSources: rules,
        localChaptersLoader: (_, catalog, _) async {
          localLoads++;
          expect(catalog, hasLength(2000));
          return [];
        },
        resumeLoader: (_, _, chapters) async {
          resumeLoads++;
          return StreamWorkResumeOverlay(resume: const WorkResumeViewData(), chapters: chapters);
        },
      );
      expect(model.title, '作品');
      expect(model.subjectDetail, isNull);
      expect((pages, localLoads, resumeLoads), (20, 1, 1));
      expect(model.mainEpisodeCount, 2000);
      rules.clear();
      final first = model.allChapters.first.sources;
      expect(first, hasLength(1));
      expect(model.allChapters.last.sources, same(first));
      expect(first.clear, throwsUnsupportedError);
    });

    test('loads every catalogue page, keeps real numbers and merges local hooks',
        () async {
      final requests = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          requests.add(request.url);
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _json(<String, Object?>{
            'total': 4,
            'data': offset == 0
                ? <Object?>[
                    _ep(101, sort: 1, nameCn: '第一话', subjectId: 42),
                    _ep(102, sort: 1, nameCn: '重复sort', subjectId: 42),
                  ]
                : <Object?>[
                    _ep(103, sort: 0.5, name: 'Fraction', subjectId: 42),
                    _ep(104, type: 1, sort: 1, nameCn: '特别篇', subjectId: 42),
                  ],
          });
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final subject = _candidate(
        42,
        name: 'Same Name',
        nameCn: '同名作品',
        episodeCount: 12,
      );
      final abort = Completer<void>();
      var localCalls = 0;
      var sourceCalls = 0;
      final localCatalogIds = <int>[];
      final sourceEpisodeIds = <int>[];
      final key101 = streamWorkChapterKey(42, 101);
      const callbackSource = WorkPlaySourceViewData(
        sourceId: 'src-101',
        displayName: '回调来源',
        isLocal: true,
        routes: <WorkPlayRouteViewData>[
          WorkPlayRouteViewData(routeId: 'route-a', label: '线路 A'),
        ],
      );
      const localOnlySource = WorkPlaySourceViewData(
        sourceId: 'local-extra',
        displayName: '本地特典来源',
        isLocal: true,
      );
      final model = await loadStreamWorkDetail(
        store: store,
        subject: subject,
        generation: 3,
        episodePageSize: 2,
        maxEpisodePages: 20,
        abortTrigger: abort.future,
        metadata: const <String>['2025'],
        resume: WorkResumeViewData(
          chapterKey: key101,
          positionMs: 1000,
          durationMs: 1440000,
        ),
        localChaptersLoader: (s, catalog, trigger) async {
          localCalls++;
          localCatalogIds.addAll(catalog.map((e) => e.externalId));
          expect(s.id, 42);
          expect(identical(trigger, abort.future), isTrue);
          return <WorkChapterViewData>[
            WorkChapterViewData(
              chapterKey: key101,
              title: '不应覆盖的本地标题',
              episodeNumber: 99,
              kind: WorkChapterKind.special,
              durationLabel: '24:00',
              progress: 0.5,
              completed: true,
              preferredSourceId: 'src-101',
              preferredRouteId: 'route-a',
              sources: const <WorkPlaySourceViewData>[
                WorkPlaySourceViewData(
                  sourceId: 'local-overlay-source',
                  displayName: '本地旧来源',
                  isLocal: true,
                ),
              ],
            ),
            WorkChapterViewData(
              chapterKey: 'local:extra-42',
              title: '本地章节 第二季',
              kind: WorkChapterKind.special,
              sources: const <WorkPlaySourceViewData>[localOnlySource],
            ),
          ];
        },
        sourcesLoader: (s, episode, trigger) async {
          sourceCalls++;
          sourceEpisodeIds.add(episode.externalId);
          expect(s.id, 42);
          expect(identical(trigger, abort.future), isTrue);
          return episode.externalId == 101
              ? const <WorkPlaySourceViewData>[callbackSource]
              : const <WorkPlaySourceViewData>[];
        },
      );

      expect(requests, hasLength(2));
      expect(requests.map((u) => u.path), ['/p1/subjects/42/episodes', '/p1/subjects/42/episodes']);
      expect(requests.map((u) => u.queryParameters['offset']), ['0', '2']);
      expect(requests.map((u) => u.queryParameters['limit']), ['2', '2']);
      expect(requests.every((u) => !u.queryParameters.containsKey('type')), isTrue);

      expect(model.workId, 'bangumi:42');
      expect(model.title, '同名作品');
      expect(model.originalTitle, 'Same Name');
      expect(model.generation, 3);
      expect(model.isMovie, isFalse);
      expect(model.isLoading, isFalse);
      expect(model.failureMessage, isNull);
      expect(model.metadata, <String>['2025']);
      expect(model.metadata, isNot(contains('12')));
      expect(model.seasons, hasLength(1));
      expect(model.seasons.single.seasonKey, streamWorkSeasonKey(42));

      final chapters = model.allChapters.toList();
      expect(chapters, hasLength(5));
      expect(chapters.map((c) => c.chapterKey), <String>[
        streamWorkChapterKey(42, 101),
        streamWorkChapterKey(42, 102),
        streamWorkChapterKey(42, 103),
        streamWorkChapterKey(42, 104),
        'local:extra-42',
      ]);
      expect(chapters.map((c) => c.kind), <WorkChapterKind>[
        WorkChapterKind.main,
        WorkChapterKind.main,
        WorkChapterKind.main,
        WorkChapterKind.special,
        WorkChapterKind.special,
      ]);
      expect(chapters.map((c) => c.episodeNumber), <int?>[1, 1, null, 1, null]);
      expect(chapters.first.title, '第一话');
      expect(chapters.first.progress, 0.5);
      expect(chapters.first.completed, isTrue);
      expect(chapters.first.durationLabel, '24:00');
      expect(chapters.first.preferredSourceId, 'src-101');
      expect(chapters.first.preferredRouteId, 'route-a');
      expect(chapters.first.sources.map((s) => s.sourceId), ['src-101']);
      expect(chapters[1].sources, isEmpty);
      expect(chapters[2].sources, isEmpty);
      expect(chapters[3].sources, isEmpty);
      expect(chapters.last.title, '本地章节 第二季');
      expect(chapters.last.sources.map((s) => s.sourceId), ['local-extra']);
      expect(chapters.where((c) => c.title == '本地章节 第二季'), hasLength(1));
      expect(localCalls, 1);
      expect(localCatalogIds, [101, 102, 103, 104]);
      expect(sourceCalls, 4);
      expect(sourceEpisodeIds, [101, 102, 103, 104]);
      expect(model.selectedChapterKey, key101);
      expect(model.selectedSeasonKey, streamWorkSeasonKey(42));
      expect(model.resume.chapterKey, key101);
    });

    test('no sources still keeps the complete catalogue', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 2,
              'data': <Object?>[
                _ep(201, sort: 1, nameCn: '一'),
                _ep(202, sort: 2, nameCn: '二'),
              ],
            })),
      );
      final store = BangumiDiscoveryStore(client: client);
      final model = await loadStreamWorkDetail(
        store: store,
        subject: _candidate(7, name: 'No Source', nameCn: '无来源作品'),
      );
      expect(model.failureMessage, isNull);
      expect(model.allChapters, hasLength(2));
      expect(model.allChapters.every((c) => c.sources.isEmpty), isTrue);

      final withEmptySourceCallback = await loadStreamWorkDetail(
        store: store,
        subject: _candidate(7, name: 'No Source', nameCn: '无来源作品'),
        sourcesLoader: (_, _, _) async => const <WorkPlaySourceViewData>[],
      );
      expect(withEmptySourceCallback.allChapters, hasLength(2));
      expect(withEmptySourceCallback.allChapters.every((c) => c.sources.isEmpty), isTrue);
    });

    test('distinguishes same-name works and movies by id and explicit flag', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final subjectId = request.url.queryParameters['subject_id'];
          return _json(<String, Object?>{
            'total': 1,
            'data': subjectId == '42'
                ? <Object?>[_ep(4201, nameCn: '电视第一话')]
                : <Object?>[_ep(4301, nameCn: '电影正片')],
          });
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final tv = _candidate(42, name: 'Same', nameCn: '同名作品 剧场版');
      final movie = _candidate(43, name: 'Same', nameCn: '同名作品');
      final localSubjectIds = <int>[];
      final tvModel = await loadStreamWorkDetail(
        store: store,
        subject: tv,
        isMovie: false,
        localChaptersLoader: (s, catalog, trigger) async {
          localSubjectIds.add(s.id);
          return <WorkChapterViewData>[
            WorkChapterViewData(
              chapterKey: 'local:tv-only',
              title: '电视本地章节',
              kind: WorkChapterKind.special,
            ),
          ];
        },
      );
      final movieModel = await loadStreamWorkDetail(
        store: store,
        subject: movie,
        isMovie: true,
        localChaptersLoader: (s, catalog, trigger) async {
          localSubjectIds.add(s.id);
          return <WorkChapterViewData>[
            WorkChapterViewData(
              chapterKey: 'local:movie-only',
              title: '电影本地章节',
              kind: WorkChapterKind.special,
            ),
          ];
        },
      );

      expect(tvModel.workId, 'bangumi:42');
      expect(movieModel.workId, 'bangumi:43');
      expect(tvModel.workId, isNot(movieModel.workId));
      expect(tvModel.isMovie, isFalse);
      expect(movieModel.isMovie, isTrue);
      expect(tvModel.seasons.single.seasonKey,
          isNot(movieModel.seasons.single.seasonKey));
      expect(
        tvModel.allChapters.map((c) => c.chapterKey),
        <String>[streamWorkChapterKey(42, 4201), 'local:tv-only'],
      );
      expect(
        movieModel.allChapters.map((c) => c.chapterKey),
        <String>[streamWorkChapterKey(43, 4301), 'local:movie-only'],
      );
      expect(localSubjectIds, [42, 43]);
      expect(tvModel.allChapters.any((c) => c.title.contains('电影')), isFalse);
      expect(movieModel.allChapters.any((c) => c.title.contains('电视')), isFalse);
    });

    test('cancellation propagates and skips local/source callbacks', () async {
      var requests = 0;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          return _json(<String, Object?>{'total': 0, 'data': <Object?>[]});
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final abort = Completer<void>()..complete();
      var localCalls = 0;
      var sourceCalls = 0;
      final model = await loadStreamWorkDetail(
        store: store,
        subject: _candidate(8, nameCn: '取消作品'),
        abortTrigger: abort.future,
        localChaptersLoader: (_, _, _) async {
          localCalls++;
          return const <WorkChapterViewData>[];
        },
        sourcesLoader: (_, _, _) async {
          sourceCalls++;
          return const <WorkPlaySourceViewData>[];
        },
      );
      expect(requests, 0);
      expect(localCalls, 0);
      expect(sourceCalls, 0);
      expect(model.failureMessage, '已取消加载');
      expect(model.allChapters, isEmpty);
    });

    test('cancellation during pagination stops before the next page', () async {
      var requests = 0;
      final abort = Completer<void>();
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          requests++;
          abort.complete();
          return _json(<String, Object?>{
            'total': 4,
            'data': <Object?>[
              _ep(1, sort: 1, nameCn: '一'),
              _ep(2, sort: 2, nameCn: '二'),
            ],
          });
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      var sourceCalls = 0;
      final model = await loadStreamWorkDetail(
        store: store,
        subject: _candidate(9, nameCn: '分页取消'),
        episodePageSize: 2,
        abortTrigger: abort.future,
        sourcesLoader: (_, _, _) async {
          sourceCalls++;
          return const <WorkPlaySourceViewData>[];
        },
      );
      expect(requests, 1);
      expect(sourceCalls, 0);
      expect(model.failureMessage, '已取消加载');
      expect(model.allChapters, isEmpty);
    });

    test('offline keeps cached chapters and partial reports real loaded pages', () async {
      var offline = false;
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async {
          if (offline) throw http.ClientException('offline');
          return _json(<String, Object?>{
            'total': 2,
            'data': <Object?>[
              _ep(301, sort: 1, nameCn: '缓存一'),
              _ep(302, sort: 2, nameCn: '缓存二'),
            ],
          });
        }),
      );
      final store = BangumiDiscoveryStore(client: client);
      final subject = _candidate(10, nameCn: '缓存作品');
      final first = await loadStreamWorkDetail(store: store, subject: subject);
      expect(first.failureMessage, isNull);
      expect(first.allChapters, hasLength(2));

      offline = true;
      final cached = await loadStreamWorkDetail(store: store, subject: subject);
      expect(cached.failureMessage, '网络不可用，显示已缓存章节');
      expect(cached.allChapters, hasLength(2));
      expect(cached.allChapters.map((c) => c.title), ['缓存一', '缓存二']);

      final partialClient = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _json(<String, Object?>{
            'total': 5,
            'data': offset == 0
                ? <Object?>[
                    _ep(401, sort: 1, nameCn: '部分一'),
                    _ep(402, sort: 2, nameCn: '部分二'),
                  ]
                : <Object?>[_ep(403, sort: 3, nameCn: '部分三')],
          });
        }),
      );
      final partialStore = BangumiDiscoveryStore(client: partialClient);
      final partial = await loadStreamWorkDetail(
        store: partialStore,
        subject: _candidate(11, nameCn: '部分作品', episodeCount: 5),
        episodePageSize: 2,
        maxEpisodePages: 1,
      );
      expect(partial.failureMessage, '章节未能完整加载，请重试');
      expect(partial.allChapters, hasLength(2));
      expect(partial.allChapters.map((c) => c.title), ['部分一', '部分二']);
      expect(partial.metadata, isEmpty);
    });

    test('loading model shares identity mapping with loaded model', () {
      final subject = _candidate(12, name: 'Loading', nameCn: '加载作品');
      final loading = buildStreamWorkLoadingModel(
        subject: subject,
        isMovie: true,
        generation: 4,
        workId: 'custom-work-12',
        metadata: const <String>['剧场版'],
      );
      expect(loading.isLoading, isTrue);
      expect(loading.workId, 'custom-work-12');
      expect(loading.title, '加载作品');
      expect(loading.originalTitle, 'Loading');
      expect(loading.isMovie, isTrue);
      expect(loading.generation, 4);
      expect(loading.loadingStageLabel, '正在加载完整章节…');
      expect(loading.metadata, <String>['剧场版']);
      expect(loading.allChapters, isEmpty);
    });

    test('resume loader overlays chapter progress and selected resume state', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient((_) async => _json(<String, Object?>{
              'total': 2,
              'data': <Object?>[
                _ep(101, sort: 1, nameCn: '第一话'),
                _ep(102, sort: 2, nameCn: '第二话'),
              ],
            })),
      );
      final store = BangumiDiscoveryStore(client: client);
      final key101 = streamWorkChapterKey(77, 101);
      final key102 = streamWorkChapterKey(77, 102);
      var calls = 0;
      String? seenWorkId;
      int? seenSubjectId;
      final model = await loadStreamWorkDetail(
        store: store,
        subject: _candidate(77, name: 'Resume', nameCn: '续看作品'),
        resumeLoader: (subject, workId, chapters) async {
          calls++;
          seenWorkId = workId;
          seenSubjectId = subject.id;
          expect(chapters.map((c) => c.chapterKey), [key101, key102]);
          return StreamWorkResumeOverlay(
            resume: WorkResumeViewData(
              chapterKey: key102,
              positionMs: 5000,
              durationMs: 1440000,
              knownCut: false,
              nearbyPositionMs: 5000,
            ),
            chapters: <WorkChapterViewData>[
              for (final chapter in chapters)
                WorkChapterViewData(
                  chapterKey: chapter.chapterKey,
                  title: chapter.title,
                  episodeNumber: chapter.episodeNumber,
                  kind: chapter.kind,
                  durationLabel: chapter.durationLabel,
                  progress: chapter.chapterKey == key101 ? 0.4 : null,
                  completed: chapter.chapterKey == key102,
                  isCurrent: chapter.chapterKey == key102,
                  preferredSourceId: chapter.preferredSourceId,
                  preferredRouteId: chapter.preferredRouteId,
                  sources: chapter.sources,
                ),
            ],
          );
        },
      );
      expect(calls, 1);
      expect(seenSubjectId, 77);
      expect(seenWorkId, 'bangumi:77');
      expect(model.selectedChapterKey, key102);
      expect(model.resume.chapterKey, key102);
      expect(model.resume.positionMs, 5000);
      expect(model.resume.knownCut, isFalse);
      expect(model.resume.nearbyPositionMs, 5000);
      final first = model.chapterByKey(key101)!;
      final second = model.chapterByKey(key102)!;
      expect(first.progress, 0.4);
      expect(first.completed, isFalse);
      expect(first.isCurrent, isFalse);
      expect(second.completed, isTrue);
      expect(second.isCurrent, isTrue);
    });
  });
}
