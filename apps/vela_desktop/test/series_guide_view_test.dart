import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
// ignore: implementation_imports
import 'package:vela_core/src/library/series_guide.dart';
import 'package:vela_desktop/src/media/series_exception_reader.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide_view.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData(useMaterial3: true),
  home: VelaAppearanceScope(
    tokens: _tokens,
    child: Scaffold(body: child),
  ),
);

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.binding.setSurfaceSize(const Size(1100, 1500));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_host(child));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Map<String, Object?> _episode(String workId, String episodeKey) =>
    <String, Object?>{
      'resolvedSeriesId': workId,
      'episodeKey': episodeKey,
    };

Map<String, Object?> _work(
  String id, {
  String? subSeries,
  String? series,
  int order = 0,
  Map<String, String>? externalIds,
}) => <String, Object?>{
  'id': id,
  'title': 'Work $id',
  'subSeriesId': ?subSeries,
  'seriesId': ?series,
  'externalIds': ?externalIds,
  'order': order,
};

Map<String, Object?> _segment(
  String id,
  String workId, {
  String episode = 'e1',
  int order = 0,
  bool optional = false,
  String kind = 'episode',
  Map<String, Object?>? chapter,
}) => <String, Object?>{
  'id': id,
  'workId': workId,
  'episode': _episode(workId, episode),
  'chapter': ?chapter,
  'kind': kind,
  'optional': optional,
  'order': order,
};

Map<String, Object?> _route(
  String id,
  String scopeKind,
  String scopeId,
  List<String> segmentIds, {
  String kind = 'main',
  String? title,
}) => <String, Object?>{
  'id': id,
  'scope': <String, Object?>{'kind': scopeKind, 'id': scopeId},
  'segmentIds': segmentIds,
  'kind': kind,
  'title': ?title,
};

Map<String, Object?> _exception(String id, String segmentId, String kind) =>
    <String, Object?>{'id': id, 'segmentId': segmentId, 'kind': kind};

String _documentJson({
  required int version,
  String reviewSource = 'local-editorial',
  String reviewedAt = '2026-12-17T00:00:00Z',
  required List<Map<String, Object?>> works,
  List<Map<String, Object?>> segments = const <Map<String, Object?>>[],
  List<Map<String, Object?>> routes = const <Map<String, Object?>>[],
  List<Map<String, Object?>> relations = const <Map<String, Object?>>[],
  List<Map<String, Object?>> exceptions = const <Map<String, Object?>>[],
  Map<String, Object?> extraPayload = const <String, Object?>{},
  int schemaVersion = 1,
}) {
  final payload = <String, Object?>{
    'version': version,
    'reviewSource': reviewSource,
    'reviewedAt': reviewedAt,
    'works': works,
    'segments': segments,
    'routes': routes,
    'relations': relations,
    'exceptions': exceptions,
    ...extraPayload,
  };
  return jsonEncode(<String, Object?>{
    'schemaVersion': schemaVersion,
    'payload': payload,
  });
}

SeriesGuideScope _scope(SeriesGuideScopeKind kind, String id) =>
    SeriesGuideScope(kind, id);

SeriesGuideDocument _complexSeriesDocument() => SeriesGuideDocument(
  version: 2,
  works: <SeriesGuideWork>[
    SeriesGuideWork(
      id: 'route-a',
      title: '路线甲',
      seriesId: 'routes',
      order: 1,
    ),
    SeriesGuideWork(
      id: 'route-b',
      title: '路线乙',
      seriesId: 'routes',
      order: 2,
    ),
    SeriesGuideWork(
      id: 'movie-x',
      title: '剧场版',
      seriesId: 'routes',
      order: 3,
    ),
  ],
  segments: <SeriesGuideSegment>[
    SeriesGuideSegment(
      id: 'a1',
      workId: 'route-a',
      episode: LogicalEpisodeKey('route-a', 'e1'),
      order: 1,
    ),
    SeriesGuideSegment(
      id: 'a2',
      workId: 'route-a',
      episode: LogicalEpisodeKey('route-a', 'e2'),
      order: 2,
    ),
    SeriesGuideSegment(
      id: 'b1',
      workId: 'route-b',
      episode: LogicalEpisodeKey('route-b', 'e1'),
      order: 1,
    ),
    SeriesGuideSegment(
      id: 'mov1',
      workId: 'movie-x',
      episode: LogicalEpisodeKey('movie-x', 'movie'),
      kind: SeriesGuideSegmentKind.movie,
      order: 2,
    ),
    SeriesGuideSegment(
      id: 'b2',
      workId: 'route-b',
      episode: LogicalEpisodeKey('route-b', 'e2'),
      order: 3,
    ),
  ],
  routes: <SeriesGuideRoute>[
    SeriesGuideRoute(
      id: 'route-a',
      scope: _scope(SeriesGuideScopeKind.series, 'routes'),
      kind: SeriesGuideRouteKind.main,
      segmentIds: const <String>['a1', 'a2'],
    ),
    SeriesGuideRoute(
      id: 'route-b',
      scope: _scope(SeriesGuideScopeKind.series, 'routes'),
      kind: SeriesGuideRouteKind.alternate,
      segmentIds: const <String>['b1', 'mov1', 'b2'],
    ),
  ],
);

void main() {
  group('SeriesExceptionReader', () {
    test('reads a bounded versioned local document with audit source and version', () async {
      final directory = await Directory.systemTemp.createTemp('vela-c2-reader-');
      addTearDown(() async {
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final file = File('${directory.path}${Platform.pathSeparator}guide.json');
      final encoded = _documentJson(
        version: 3,
        works: <Map<String, Object?>>[
          _work('w1', series: 'saga', order: 1),
          _work('w2', series: 'saga', order: 2),
        ],
        segments: <Map<String, Object?>>[
          _segment('s1', 'w1'),
          _segment('s2', 'w2', optional: true),
        ],
        routes: <Map<String, Object?>>[
          _route('main-route', 'series', 'saga', const <String>['s1', 's2'], title: '主线'),
        ],
        relations: <Map<String, Object?>>[
          <String, Object?>{
            'fromWorkId': 'w1',
            'toWorkId': 'w2',
            'kind': 'sequel',
          },
        ],
        exceptions: <Map<String, Object?>>[
          _exception('ex-opt', 's2', 'optional'),
        ],
      );
      await file.writeAsString(encoded, flush: true);

      final result = await const SeriesExceptionReader().readFile(file);
      expect(result.isUsable, isTrue);
      expect(result.fallsBackToWorkList, isFalse);
      expect(result.reviewSource, 'local-editorial');
      expect(result.reviewedAt, DateTime.utc(2026, 12, 17));
      expect(result.document!.version, 3);
      expect(result.document!.works, hasLength(2));
      expect(result.document!.segments, hasLength(2));
      expect(result.document!.routes.single.id, 'main-route');
      expect(result.document!.exceptions.single.kind, SeriesGuideExceptionKind.optional);
    });

    test('rejects oversized, malformed, wrong-version and non-strict inputs', () {
      final valid = _documentJson(
        version: 1,
        works: <Map<String, Object?>>[_work('w1')],
        segments: <Map<String, Object?>>[_segment('s1', 'w1')],
      );
      final tiny = const SeriesExceptionReader(maxBytes: 32).readString(valid);
      expect(tiny.failure, SeriesExceptionReadFailure.tooLarge);
      expect(tiny.fallsBackToWorkList, isTrue);

      final malformed = const SeriesExceptionReader().readString('{');
      expect(malformed.failure, SeriesExceptionReadFailure.invalidJson);

      final badEncoding = const SeriesExceptionReader().readBytes(
        <int>[0xC3, 0x28],
      );
      expect(badEncoding.failure, SeriesExceptionReadFailure.invalidEncoding);

      final future = const SeriesExceptionReader().readString(
        jsonEncode(<String, Object?>{
          'schemaVersion': 2,
          'payload': <String, Object?>{},
        }),
      );
      expect(future.failure, SeriesExceptionReadFailure.unsupportedSchema);

      final unknownField = const SeriesExceptionReader().readString(
        _documentJson(
          version: 1,
          works: <Map<String, Object?>>[_work('w1')],
          extraPayload: const <String, Object?>{'unexpected': true},
        ),
      );
      expect(unknownField.failure, SeriesExceptionReadFailure.invalidFields);
      expect(unknownField.message, contains('未知字段'));

      final missingSource = const SeriesExceptionReader().readString(
        _documentJson(
          version: 1,
          reviewSource: '   ',
          works: <Map<String, Object?>>[_work('w1')],
        ),
      );
      expect(missingSource.failure, SeriesExceptionReadFailure.invalidFields);

      final badReviewedAt = const SeriesExceptionReader().readString(
        _documentJson(
          version: 1,
          reviewedAt: 'yesterday',
          works: <Map<String, Object?>>[_work('w1')],
        ),
      );
      expect(badReviewedAt.failure, SeriesExceptionReadFailure.invalidFields);
    });

    test('falls back to works list on conflicts and version problems', () {
      final conflicting = _documentJson(
        version: 2,
        works: <Map<String, Object?>>[_work('w1')],
        segments: <Map<String, Object?>>[_segment('s1', 'w1')],
        exceptions: <Map<String, Object?>>[
          _exception('ex1', 's1', 'optional'),
          _exception('ex2', 's1', 'skip'),
        ],
      );
      final conflictResult = const SeriesExceptionReader().readString(conflicting);
      expect(conflictResult.failure, SeriesExceptionReadFailure.validationFailed);
      expect(conflictResult.fallsBackToWorkList, isTrue);
      expect(
        conflictResult.issues.map((issue) => issue.kind),
        contains(SeriesGuideIssueKind.conflictingException),
      );

      final validVersionTwo = _documentJson(
        version: 2,
        works: <Map<String, Object?>>[_work('w1')],
      );
      final rollback = const SeriesExceptionReader().readString(
        validVersionTwo,
        previousVersion: 3,
      );
      expect(rollback.failure, SeriesExceptionReadFailure.validationFailed);
      expect(
        rollback.issues.map((issue) => issue.kind),
        contains(SeriesGuideIssueKind.versionRollback),
      );

      final sameVersion = const SeriesExceptionReader().readString(
        validVersionTwo,
        previousVersion: 2,
      );
      expect(sameVersion.failure, SeriesExceptionReadFailure.validationFailed);
      expect(
        sameVersion.issues.map((issue) => issue.kind),
        contains(SeriesGuideIssueKind.versionConflict),
      );
    });

    test('missing local file falls back to works list', () async {
      final directory = await Directory.systemTemp.createTemp('vela-c2-missing-');
      addTearDown(() async {
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final file = File(
        '${directory.path}${Platform.pathSeparator}does-not-exist.json',
      );
      final result = await const SeriesExceptionReader().readFile(file);
      expect(result.failure, SeriesExceptionReadFailure.missingFile);
      expect(result.fallsBackToWorkList, isTrue);
      expect(result.message, contains('作品列表'));
    });

    test('readFile enforces the exact byte cap', () async {
      final directory = await Directory.systemTemp.createTemp('vela-c4-cap-');
      addTearDown(() async {
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final file = File('${directory.path}${Platform.pathSeparator}cap.json');
      final encoded = _documentJson(
        version: 1,
        works: <Map<String, Object?>>[_work('w1')],
      );
      final bytes = utf8.encode(encoded);
      await file.writeAsBytes(bytes, flush: true);
      final reader = SeriesExceptionReader(maxBytes: bytes.length);
      final exact = await reader.readFile(file);
      expect(exact.isUsable, isTrue);

      await file.writeAsBytes(<int>[...bytes, 0x20], flush: true);
      final over = await reader.readFile(file);
      expect(over.failure, SeriesExceptionReadFailure.tooLarge);
      expect(over.fallsBackToWorkList, isTrue);
    });

    test('accepts optional externalIds metadata without replacing local ID', () {
      final valid = const SeriesExceptionReader().readString(
        _documentJson(
          version: 1,
          works: <Map<String, Object?>>[
            _work(
              'local-work',
              externalIds: const <String, String>{'bangumiId': '999'},
            ),
          ],
        ),
      );
      expect(valid.isUsable, isTrue);
      expect(valid.document!.works.single.id, 'local-work');

      final invalid = const SeriesExceptionReader().readString(
        _documentJson(
          version: 1,
          works: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'w1',
              'title': 'Work w1',
              'externalIds': <String, Object?>{'bangumiId': 999},
            },
          ],
        ),
      );
      expect(invalid.failure, SeriesExceptionReadFailure.invalidFields);
    });
  });

  group('SeriesGuideView', () {
    testWidgets('ordinary work expands episodes, shows optional/owned/current and positions the current chapter', (tester) async {
      final workScope = _scope(SeriesGuideScopeKind.work, 'w1');
      final currentChapter = MediaChapter(
        index: 1,
        title: '中段',
        start: const Duration(seconds: 300),
        end: const Duration(seconds: 360),
      );
      final document = SeriesGuideDocument(
        version: 2,
        works: <SeriesGuideWork>[
          SeriesGuideWork(id: 'w1', title: '普通作品'),
        ],
        segments: <SeriesGuideSegment>[
          SeriesGuideSegment(
            id: 's1',
            workId: 'w1',
            episode: LogicalEpisodeKey('w1', 'e1'),
            chapter: MediaChapter(
              index: 0,
              title: '开端',
              start: Duration.zero,
              end: const Duration(seconds: 60),
            ),
            order: 1,
          ),
          SeriesGuideSegment(
            id: 's2',
            workId: 'w1',
            episode: LogicalEpisodeKey('w1', 'sp1'),
            chapter: currentChapter,
            order: 2,
          ),
          SeriesGuideSegment(
            id: 's3',
            workId: 'w1',
            episode: LogicalEpisodeKey('w1', 'e3'),
            order: 3,
          ),
        ],
        exceptions: <SeriesGuideException>[
          SeriesGuideException(
            id: 'sp-optional',
            segmentId: 's2',
            kind: SeriesGuideExceptionKind.optional,
          ),
        ],
      );
      final played = <String>[];
      final openedWorks = <String>[];

      await _pump(
        tester,
        SeriesGuideView(
          scope: workScope,
          document: document,
          progress: SeriesGuideProgress().markWatched(workScope, 's1'),
          library: SeriesGuideLibraryState(
            ownedSegmentIds: const <String>['s1', 's2', 's3'],
          ),
          current: SeriesGuidePosition(
            scope: workScope,
            segmentId: 's2',
            routeId: seriesGuidePublicOrderRouteId,
            routeIndex: 1,
            chapter: currentChapter,
          ),
          onPlayCandidate: (candidate) => played.add(candidate.segmentId),
          onOpenWork: openedWorks.add,
        ),
      );

      expect(find.byKey(const ValueKey<String>('series-guide-ordinary-works')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-complex-routes')), findsNothing);
      expect(find.byKey(const ValueKey<String>('series-guide-return-current')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-work-toggle-w1')));
      expect(find.byKey(const ValueKey<String>('series-guide-segment-s1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-segment-s2')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-segment-s3')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-optional-s2')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-owned-s1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-owned-s2')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-current-s2')), findsOneWidget);
      expect(find.text('当前集'), findsWidgets);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-segment-s3')));
      expect(played, <String>['s3']);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-return-current')));
      expect(openedWorks, <String>['w1']);
    });

    testWidgets('series and sub-series favorites callbacks never write library directly', (tester) async {
      final seriesScope = _scope(SeriesGuideScopeKind.series, 'saga');
      final document = SeriesGuideDocument(
        version: 1,
        works: <SeriesGuideWork>[
          SeriesGuideWork(
            id: 'a1',
            title: '甲一',
            subSeriesId: 'arc-a',
            seriesId: 'saga',
            order: 1,
          ),
          SeriesGuideWork(
            id: 'a2',
            title: '甲二',
            subSeriesId: 'arc-a',
            seriesId: 'saga',
            order: 2,
          ),
          SeriesGuideWork(
            id: 'b1',
            title: '乙一',
            subSeriesId: 'arc-b',
            seriesId: 'saga',
            order: 3,
          ),
        ],
        segments: <SeriesGuideSegment>[
          SeriesGuideSegment(
            id: 'a1e1',
            workId: 'a1',
            episode: LogicalEpisodeKey('a1', 'e1'),
          ),
          SeriesGuideSegment(
            id: 'a2e1',
            workId: 'a2',
            episode: LogicalEpisodeKey('a2', 'e1'),
          ),
          SeriesGuideSegment(
            id: 'b1e1',
            workId: 'b1',
            episode: LogicalEpisodeKey('b1', 'e1'),
          ),
        ],
      );
      final favorites = <(SeriesGuideScope, bool)>[];

      await _pump(
        tester,
        SeriesGuideView(
          scope: seriesScope,
          document: document,
          subSeriesFavorites: const <String, bool>{'arc-a': true},
          onFavoriteChanged: (scope, favorite) =>
              favorites.add((scope, favorite)),
        ),
      );

      expect(find.byKey(const ValueKey<String>('series-guide-complex-routes')), findsNothing);
      expect(find.byKey(const ValueKey<String>('series-guide-ordinary-works')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-favorite-subseries-arc-a')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-favorite-subseries-arc-b')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-favorite-series')));
      expect(favorites.single.$1, seriesScope);
      expect(favorites.single.$2, isTrue);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-favorite-subseries-arc-b')));
      expect(favorites.last.$1, _scope(SeriesGuideScopeKind.subSeries, 'arc-b'));
      expect(favorites.last.$2, isTrue);

      final subSeriesFavorites = <(SeriesGuideScope, bool)>[];
      await tester.pumpWidget(
        _host(
          SeriesGuideView(
            key: const ValueKey<String>('sub-series-view'),
            scope: _scope(SeriesGuideScopeKind.subSeries, 'arc-a'),
            document: document,
            subSeriesFavorites: const <String, bool>{'arc-a': true},
            onFavoriteChanged: (scope, favorite) =>
                subSeriesFavorites.add((scope, favorite)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-favorite-subseries')));
      expect(
        subSeriesFavorites.single,
        (_scope(SeriesGuideScopeKind.subSeries, 'arc-a'), false),
      );
    });

    testWidgets('first-time route review offers public order and explicit routes with undo', (tester) async {
      final seriesScope = _scope(SeriesGuideScopeKind.series, 'routes');
      final selectedRoutes = <String>[];
      var undoCount = 0;

      await _pump(
        tester,
        SeriesGuideView(
          scope: seriesScope,
          document: _complexSeriesDocument(),
          onRouteSelected: (scope, routeId) => selectedRoutes.add(routeId),
          onUndo: () => undoCount++,
        ),
      );

      expect(find.byKey(const ValueKey<String>('series-guide-complex-routes')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-works')), findsOneWidget);
      expect(find.text('首次观看路线'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-route-option-route-a')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-route-option-route-b')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('series-guide-route-option-public-order')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey<String>('series-guide-next-action')), findsNothing);

      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-route-option-public-order')),
      );
      expect(selectedRoutes, <String>[seriesGuidePublicOrderRouteId]);
      expect(find.byKey(const ValueKey<String>('series-guide-next-action')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-undo')));
      expect(undoCount, 1);
      expect(find.text('首次观看路线'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-next-action')), findsNothing);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-route-option-route-b')));
      expect(selectedRoutes.last, 'route-b');
      expect(find.byKey(const ValueKey<String>('series-guide-next-action')), findsOneWidget);
    });

    testWidgets('complex route keeps cross-work confirmation explicit and returns to work page', (tester) async {
      final seriesScope = _scope(SeriesGuideScopeKind.series, 'routes');
      final playedTargets = <SeriesGuideJumpTarget>[];
      final openedWorks = <String>[];

      await _pump(
        tester,
        SeriesGuideView(
          scope: seriesScope,
          document: _complexSeriesDocument(),
          progress: SeriesGuideProgress().selectRoute(seriesScope, 'route-b'),
          current: SeriesGuidePosition(
            scope: seriesScope,
            segmentId: 'b1',
            routeId: 'route-b',
            routeIndex: 0,
          ),
          onPlayTarget: playedTargets.add,
          onOpenWork: openedWorks.add,
        ),
      );

      expect(find.byKey(const ValueKey<String>('series-guide-complex-routes')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-works')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-next-action')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-work-toggle-route-b')));
      expect(find.byKey(const ValueKey<String>('series-guide-current-b1')), findsOneWidget);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-return-current')));
      expect(openedWorks, <String>['route-b']);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-next-action')));
      expect(playedTargets, isEmpty);
      expect(find.byKey(const ValueKey<String>('series-guide-cross-work-confirm')), findsOneWidget);
      expect(find.textContaining('跨作品'), findsWidgets);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-cross-work-cancel')));
      expect(find.byKey(const ValueKey<String>('series-guide-cross-work-confirm')), findsNothing);

      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-next-action')));
      await _tap(tester, find.byKey(const ValueKey<String>('series-guide-cross-work-confirm')));
      expect(playedTargets, hasLength(1));
      expect(playedTargets.single.segmentId, 'mov1');
      expect(playedTargets.single.crossWork, isTrue);
      expect(playedTargets.single.movieAlternate, isTrue);
    });

    testWidgets('invalid or unavailable exception document falls back to works list', (tester) async {
      final openedWorks = <String>[];
      await _pump(
        tester,
        SeriesGuideView(
          scope: _scope(SeriesGuideScopeKind.series, 'saga'),
          fallbackMessage: '例外文档存在冲突，已退回作品列表。',
          fallbackWorks: <SeriesGuideWork>[
            SeriesGuideWork(id: 'w1', title: '作品一', seriesId: 'saga'),
          ],
          onOpenWork: openedWorks.add,
        ),
      );

      expect(find.byKey(const ValueKey<String>('series-guide-fallback')), findsOneWidget);
      expect(find.text('例外文档存在冲突，已退回作品列表。'), findsOneWidget);
      expect(find.text('作品一'), findsOneWidget);
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-fallback-work-w1')),
      );
      expect(openedWorks, <String>['w1']);

      final invalid = SeriesGuideDocument(
        version: 1,
        works: <SeriesGuideWork>[
          SeriesGuideWork(id: 'w1', title: '作品一'),
          SeriesGuideWork(id: 'w2', title: '作品二'),
        ],
        relations: <SeriesGuideRelation>[
          SeriesGuideRelation(
            fromWorkId: 'w1',
            toWorkId: 'w2',
            kind: SeriesGuideRelationKind.sequel,
          ),
          SeriesGuideRelation(
            fromWorkId: 'w2',
            toWorkId: 'w1',
            kind: SeriesGuideRelationKind.sequel,
          ),
        ],
      );
      await tester.pumpWidget(
        _host(
          SeriesGuideView(
            key: const ValueKey<String>('invalid-document-view'),
            scope: _scope(SeriesGuideScopeKind.series, 'saga'),
            document: invalid,
            fallbackWorks: <SeriesGuideWork>[
              SeriesGuideWork(id: 'w3', title: '作品三'),
            ],
            onOpenWork: openedWorks.add,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('series-guide-fallback')), findsOneWidget);
      expect(find.text('作品三'), findsOneWidget);
    });
  });
}
