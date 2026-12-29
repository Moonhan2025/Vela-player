import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide_binding.dart';

final _tokens = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(reduceMotion: true),
);

Future<void> _pump(WidgetTester tester, Widget child) async {
  await tester.binding.setSurfaceSize(const Size(1100, 1500));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: VelaAppearanceScope(
        tokens: _tokens,
        child: Scaffold(body: child),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _tapReal(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await tester.tap(finder);
    await Future<void>.delayed(const Duration(milliseconds: 80));
  });
  await tester.pumpAndSettle();
}

Map<String, Object?> _episode(String workId, String episodeKey) =>
    <String, Object?>{
      'resolvedSeriesId': workId,
      'episodeKey': episodeKey,
    };

Map<String, Object?> _work(
  String id, {
  String? title,
  String? subSeries,
  String? series,
  int order = 0,
  Map<String, String>? externalIds,
}) => <String, Object?>{
  'id': id,
  'title': title ?? '指南作品 $id',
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
}) => <String, Object?>{
  'id': id,
  'workId': workId,
  'episode': _episode(workId, episode),
  'kind': kind,
  'optional': optional,
  'order': order,
};

Map<String, Object?> _route(
  String id,
  String scopeId,
  List<String> segmentIds, {
  String kind = 'main',
  String? title,
}) => <String, Object?>{
  'id': id,
  'scope': <String, Object?>{'kind': 'series', 'id': scopeId},
  'segmentIds': segmentIds,
  'kind': kind,
  'title': ?title,
};

String _json({
  required int version,
  String reviewSource = 'local-author',
  String reviewedAt = '2026-12-17T00:00:00Z',
  required List<Map<String, Object?>> works,
  List<Map<String, Object?>> segments = const <Map<String, Object?>>[],
  List<Map<String, Object?>> routes = const <Map<String, Object?>>[],
  List<Map<String, Object?>> relations = const <Map<String, Object?>>[],
  List<Map<String, Object?>> exceptions = const <Map<String, Object?>>[],
}) => jsonEncode(<String, Object?>{
  'schemaVersion': 1,
  'payload': <String, Object?>{
    'version': version,
    'reviewSource': reviewSource,
    'reviewedAt': reviewedAt,
    'works': works,
    'segments': segments,
    'routes': routes,
    'relations': relations,
    'exceptions': exceptions,
  },
});

Directory _tempDir(String prefix) => Directory.systemTemp.createTempSync(prefix);

File _writeTemp(Directory directory, String name, String contents) {
  final file = File('${directory.path}${Platform.pathSeparator}$name');
  file.writeAsStringSync(contents, flush: true);
  return file;
}

void _deleteTempDir(Directory directory) {
  if (directory.existsSync()) directory.deleteSync(recursive: true);
}

http.Response _httpJson(Object body, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const <String, String>{'content-type': 'application/json'},
);

Map<String, Object?> _episodeFixture(
  int id, {
  int type = 0,
  num sort = 1,
  String name = 'ep',
  String nameCn = '',
}) => <String, Object?>{
  'id': id,
  'type': type,
  'sort': sort,
  'name': name,
  'name_cn': nameCn,
};

void main() {
  group('SeriesGuideBindingView', () {
    testWidgets(
      'explicit local pick, preview/cancel/confirm, local association and external-ID isolation',
      (tester) async {
        final directory = _tempDir('vela-c4-bind-');
        addTearDown(() => _deleteTempDir(directory));
        final file = _writeTemp(
          directory,
          'saga.json',
          _json(
            version: 2,
            works: <Map<String, Object?>>[
              _work('local-a', title: '指南作品A', series: 'saga', order: 1),
              _work(
                'g-ext',
                title: '外部ID作品',
                series: 'saga',
                order: 2,
                externalIds: const <String, String>{'bangumiId': '42'},
              ),
            ],
            segments: <Map<String, Object?>>[
              _segment('a-e1', 'local-a', episode: 'e1', order: 1),
              _segment('a-e2', 'local-a', episode: 'e2', order: 2),
              _segment('g-e1', 'g-ext', episode: 'e1', order: 3),
            ],
          ),
        );
        final scope = SeriesGuideScope(SeriesGuideScopeKind.series, 'saga');
        final confirmed = <SeriesGuideConfirmedWork>[
          SeriesGuideConfirmedWork(
            localWorkId: 'local-a',
            title: '本地作品A',
            confirmedEpisodeKeys: const <String>{'e1', 'e2'},
          ),
          SeriesGuideConfirmedWork(
            localWorkId: 'local-b',
            title: '本地作品B',
            confirmedEpisodeKeys: const <String>{'e1'},
            externalIds: const <String, String>{'bangumiId': '42'},
          ),
        ];
        var pickCalls = 0;
        final openedChapters = <SeriesGuideChapterOpenRequest>[];
        final acceptedVersions = <int>[];

        await _pump(
          tester,
          SeriesGuideBindingView(
            scope: scope,
            pickJsonFile: () async {
              pickCalls++;
              return file.path;
            },
            loadConfirmedLibrary: () async => confirmed,
            onOpenChapter: (request) async => openedChapters.add(request),
            onDocumentAccepted: (document, result) async =>
                acceptedVersions.add(document.version),
          ),
        );

        expect(pickCalls, 0);
        expect(
          find.byKey(const ValueKey<String>('series-guide-binding-empty')),
          findsOneWidget,
        );

        await _tapReal(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
        );
        expect(pickCalls, 1);
        expect(
          find.byKey(const ValueKey<String>('series-guide-binding-preview')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-preview-work-local-a')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-preview-work-g-ext')),
          findsOneWidget,
        );
        expect(find.textContaining('已关联本地：本地作品A'), findsOneWidget);
        expect(find.text('未关联本地已确认条目'), findsOneWidget);
        expect(find.textContaining('非官方审核'), findsOneWidget);
        expect(find.textContaining('关联本地确认：1/2 部作品'), findsOneWidget);
        expect(find.textContaining(directory.path), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('series-guide-ordinary-works')),
          findsNothing,
        );

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-cancel')),
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-binding-preview')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-binding-empty')),
          findsOneWidget,
        );

        await _tapReal(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
        );
        expect(acceptedVersions, <int>[2]);
        expect(
          find.byKey(const ValueKey<String>('series-guide-ordinary-works')),
          findsOneWidget,
        );
        expect(find.textContaining('非官方审核'), findsWidgets);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-work-toggle-local-a')),
        );
        expect(
          find.byKey(const ValueKey<String>('series-guide-owned-a-e1')),
          findsOneWidget,
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-segment-a-e1')),
        );
        expect(openedChapters, hasLength(1));
        expect(openedChapters.single.localWorkId, 'local-a');
        expect(openedChapters.single.segmentId, 'a-e1');
        expect(openedChapters.single.episodeKey, 'e1');
        expect(openedChapters.single.scope, scope);
        expect(openedChapters.single.explicitCrossWork, isFalse);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-work-toggle-g-ext')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-segment-g-e1')),
        );
        expect(openedChapters, hasLength(1));
        expect(find.textContaining('尚未关联本地已确认条目'), findsOneWidget);
      },
    );

    testWidgets('unknown relations degrade to works list', (tester) async {
      final directory = _tempDir('vela-c4-rel-');
      addTearDown(() => _deleteTempDir(directory));
      final file = _writeTemp(
        directory,
        'unknown-relation.json',
        _json(
          version: 1,
          works: <Map<String, Object?>>[
            _work('local-a', title: '已知作品', series: 'saga', order: 1),
            _work('g-unknown', title: '未知作品', series: 'saga', order: 2),
          ],
          segments: <Map<String, Object?>>[
            _segment('a-e1', 'local-a'),
            _segment('u-e1', 'g-unknown'),
          ],
          relations: <Map<String, Object?>>[
            <String, Object?>{
              'fromWorkId': 'local-a',
              'toWorkId': 'g-unknown',
              'kind': 'sequel',
            },
          ],
        ),
      );
      await _pump(
        tester,
        SeriesGuideBindingView(
          scope: SeriesGuideScope(SeriesGuideScopeKind.series, 'saga'),
          pickJsonFile: () async => file.path,
          loadConfirmedLibrary: () async => <SeriesGuideConfirmedWork>[
            SeriesGuideConfirmedWork(
              localWorkId: 'local-a',
              title: '本地已知作品',
              confirmedEpisodeKeys: const <String>{'e1'},
            ),
          ],
        ),
      );
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-preview-unknown-relations')),
        findsOneWidget,
      );
      expect(find.textContaining('未确认关系'), findsOneWidget);
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-fallback')),
        findsOneWidget,
      );
      expect(find.textContaining('退回作品列表'), findsWidgets);
      expect(find.text('已知作品'), findsOneWidget);
      expect(find.text('未知作品'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('series-guide-ordinary-works')),
        findsNothing,
      );
    });

    testWidgets('version rollback and malformed input fall back to works list', (tester) async {
      final directory = _tempDir('vela-c4-ver-');
      addTearDown(() => _deleteTempDir(directory));
      final v2 = _writeTemp(
        directory,
        'v2.json',
        _json(
          version: 2,
          works: <Map<String, Object?>>[
            _work('local-a', title: '第二版', series: 'saga', order: 1),
          ],
          segments: <Map<String, Object?>>[_segment('a-e1', 'local-a')],
        ),
      );
      final v1 = _writeTemp(
        directory,
        'v1.json',
        _json(
          version: 1,
          works: <Map<String, Object?>>[
            _work('local-a', title: '第一版', series: 'saga', order: 1),
          ],
          segments: <Map<String, Object?>>[_segment('a-e1', 'local-a')],
        ),
      );
      final v3 = _writeTemp(
        directory,
        'v3.json',
        _json(
          version: 3,
          works: <Map<String, Object?>>[
            _work('local-a', title: '第三版', series: 'saga', order: 1),
          ],
          segments: <Map<String, Object?>>[_segment('a-e1', 'local-a')],
        ),
      );
      final broken = _writeTemp(directory, 'broken.json', '{');
      var nextFile = v2;
      await _pump(
        tester,
        SeriesGuideBindingView(
          scope: SeriesGuideScope(SeriesGuideScopeKind.series, 'saga'),
          pickJsonFile: () async => nextFile.path,
          loadConfirmedLibrary: () async => <SeriesGuideConfirmedWork>[
            SeriesGuideConfirmedWork(
              localWorkId: 'local-a',
              title: '本地作品A',
              confirmedEpisodeKeys: const <String>{'e1'},
            ),
          ],
        ),
      );

      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );
      expect(find.text('第二版'), findsWidgets);

      nextFile = v1;
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-binding-preview-error')),
        findsOneWidget,
      );
      expect(find.textContaining('退回作品列表'), findsWidgets);
      expect(
        find.byKey(const ValueKey<String>('series-guide-fallback')),
        findsOneWidget,
      );
      expect(find.text('本地作品A'), findsOneWidget);

      nextFile = v3;
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );
      expect(find.text('第三版'), findsWidgets);

      nextFile = broken;
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-binding-preview-error')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-fallback')),
        findsOneWidget,
      );
    });

    testWidgets(
      'scope favorites/progress/last position, persistence rollback and cross-work confirmation',
      (tester) async {
        final directory = _tempDir('vela-c4-scope-');
        addTearDown(() => _deleteTempDir(directory));
        final scope = SeriesGuideScope(SeriesGuideScopeKind.series, 'saga');
        final file = _writeTemp(
          directory,
          'complex.json',
          _json(
            version: 2,
            works: <Map<String, Object?>>[
              _work(
                'w1',
                title: '作品一',
                subSeries: 'arc-a',
                series: 'saga',
                order: 1,
              ),
              _work(
                'w2',
                title: '作品二',
                subSeries: 'arc-a',
                series: 'saga',
                order: 2,
              ),
              _work(
                'w3',
                title: '剧场版',
                series: 'saga',
                order: 3,
              ),
            ],
            segments: <Map<String, Object?>>[
              _segment('s1', 'w1', episode: 'e1', order: 1),
              _segment('s2', 'w2', episode: 'e1', order: 2),
              _segment('m1', 'w3', episode: 'movie', kind: 'movie', order: 3),
            ],
            routes: <Map<String, Object?>>[
              _route('main-route', 'saga', const <String>['s1'], title: '主线'),
              _route(
                'alt-route',
                'saga',
                const <String>['s1', 's2', 'm1'],
                kind: 'alternate',
                title: '支线',
              ),
            ],
          ),
        );
        final confirmed = <SeriesGuideConfirmedWork>[
          SeriesGuideConfirmedWork(
            localWorkId: 'w1',
            title: '本地作品一',
            confirmedEpisodeKeys: const <String>{'e1'},
          ),
          SeriesGuideConfirmedWork(
            localWorkId: 'w2',
            title: '本地作品二',
            confirmedEpisodeKeys: const <String>{'e1'},
          ),
          SeriesGuideConfirmedWork(
            localWorkId: 'w3',
            title: '本地剧场版',
            confirmedEpisodeKeys: const <String>{'movie'},
          ),
        ];
        final positionScopes = <SeriesGuideScope>[];
        final openedChapters = <SeriesGuideChapterOpenRequest>[];
        final openedWorks = <String>[];
        final favoriteAttempts = <(SeriesGuideScope, bool)>[];
        var favoriteSucceeds = true;

        final loadedProgress = SeriesGuideProgress()
            .selectRoute(scope, 'alt-route')
            .markWatched(scope, 's1');
        final loadedPosition = SeriesGuidePosition(
          scope: scope,
          segmentId: 's1',
          routeId: 'alt-route',
          routeIndex: 0,
        );

        await _pump(
          tester,
          SeriesGuideBindingView(
            scope: scope,
            pickJsonFile: () async => file.path,
            loadConfirmedLibrary: () async => confirmed,
            loadFavorites: () async => <SeriesGuideScope, bool>{
              scope: true,
              SeriesGuideScope(SeriesGuideScopeKind.subSeries, 'arc-a'): true,
            },
            loadProgress: (scope) async => loadedProgress,
            loadLastPosition: (requested) async {
              positionScopes.add(requested);
              return requested == scope ? loadedPosition : null;
            },
            persistFavorite: (requested, favorite) async {
              favoriteAttempts.add((requested, favorite));
              return favoriteSucceeds;
            },
            onOpenChapter: (request) async => openedChapters.add(request),
            onOpenWork: (localWorkId) async => openedWorks.add(localWorkId),
          ),
        );

        expect(positionScopes, <SeriesGuideScope>[scope]);

        await _tapReal(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
        );
        expect(find.byKey(const ValueKey<String>('series-guide-complex-routes')), findsOneWidget);
        expect(find.text('已收藏系列'), findsOneWidget);
        expect(find.text('已收藏子系列 arc-a'), findsOneWidget);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-work-toggle-w1')),
        );
        expect(find.byKey(const ValueKey<String>('series-guide-watched-s1')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('series-guide-current-s1')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('series-guide-owned-s1')), findsOneWidget);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-favorite-series')),
        );
        expect(favoriteAttempts.last, (scope, false));
        expect(find.text('收藏系列'), findsOneWidget);

        favoriteSucceeds = false;
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-favorite-series')),
        );
        expect(favoriteAttempts.last, (scope, true));
        expect(find.text('收藏系列'), findsOneWidget);
        expect(find.textContaining('收藏保存失败，已恢复原状态'), findsOneWidget);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-return-current')),
        );
        expect(openedWorks, <String>['w1']);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-work-toggle-w1')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-segment-s1')),
        );
        expect(openedChapters, hasLength(1));
        expect(openedChapters.single.localWorkId, 'w1');
        expect(openedChapters.single.episodeKey, 'e1');
        expect(openedChapters.single.explicitCrossWork, isFalse);

        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-next-action')),
        );
        expect(openedChapters, hasLength(1));
        expect(
          find.byKey(const ValueKey<String>('series-guide-cross-work-confirm')),
          findsOneWidget,
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('series-guide-cross-work-confirm')),
        );
        expect(openedChapters, hasLength(2));
        final crossWork = openedChapters.last;
        expect(crossWork.localWorkId, 'w2');
        expect(crossWork.segmentId, 's2');
        expect(crossWork.episodeKey, 'e1');
        expect(crossWork.routeId, 'alt-route');
        expect(crossWork.routeIndex, 1);
        expect(crossWork.explicitCrossWork, isTrue);
      },
    );

    testWidgets('progress persistence failure restores previous route state', (tester) async {
      final directory = _tempDir('vela-c4-prog-');
      addTearDown(() => _deleteTempDir(directory));
      final scope = SeriesGuideScope(SeriesGuideScopeKind.series, 'routes');
      final file = _writeTemp(
        directory,
        'routes.json',
        _json(
          version: 1,
          works: <Map<String, Object?>>[
            _work('a', title: '路线甲', series: 'routes', order: 1),
            _work('b', title: '路线乙', series: 'routes', order: 2),
          ],
          segments: <Map<String, Object?>>[
            _segment('a1', 'a', episode: 'e1', order: 1),
            _segment('b1', 'b', episode: 'e1', order: 2),
          ],
          routes: <Map<String, Object?>>[
            _route('route-a', 'routes', const <String>['a1'], title: '主线'),
            _route(
              'route-b',
              'routes',
              const <String>['b1'],
              kind: 'alternate',
              title: '支线',
            ),
          ],
        ),
      );
      final progressAttempts = <(SeriesGuideScope, SeriesGuideProgress)>[];
      await _pump(
        tester,
        SeriesGuideBindingView(
          scope: scope,
          pickJsonFile: () async => file.path,
          loadConfirmedLibrary: () async => <SeriesGuideConfirmedWork>[
            SeriesGuideConfirmedWork(
              localWorkId: 'a',
              title: '路线甲',
              confirmedEpisodeKeys: const <String>{'e1'},
            ),
            SeriesGuideConfirmedWork(
              localWorkId: 'b',
              title: '路线乙',
              confirmedEpisodeKeys: const <String>{'e1'},
            ),
          ],
          loadProgress: (scope) async => SeriesGuideProgress(),
          persistProgress: (requested, progress) async {
            progressAttempts.add((requested, progress));
            return false;
          },
        ),
      );
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );
      expect(find.text('首次观看路线'), findsOneWidget);

      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-route-option-route-a')),
      );
      expect(progressAttempts, hasLength(1));
      expect(progressAttempts.single.$1, scope);
      expect(progressAttempts.single.$2.selectedRouteFor(scope), 'route-a');
      expect(find.textContaining('进度保存失败，已恢复原状态'), findsOneWidget);
      expect(find.text('首次观看路线'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('series-guide-next-action')),
        findsNothing,
      );
    });

    testWidgets('work scope loads scope-specific progress and last position', (tester) async {
      final directory = _tempDir('vela-c4-work-');
      addTearDown(() => _deleteTempDir(directory));
      final scope = SeriesGuideScope(SeriesGuideScopeKind.work, 'w1');
      final file = _writeTemp(
        directory,
        'work.json',
        _json(
          version: 1,
          works: <Map<String, Object?>>[
            _work('w1', title: '作品一', order: 1),
          ],
          segments: <Map<String, Object?>>[
            _segment('s1', 'w1', episode: 'e1', order: 1),
            _segment('s2', 'w1', episode: 'e2', order: 2),
          ],
        ),
      );
      final positionScopes = <SeriesGuideScope>[];
      await _pump(
        tester,
        SeriesGuideBindingView(
          scope: scope,
          pickJsonFile: () async => file.path,
          loadConfirmedLibrary: () async => <SeriesGuideConfirmedWork>[
            SeriesGuideConfirmedWork(
              localWorkId: 'w1',
              title: '本地作品一',
              confirmedEpisodeKeys: const <String>{'e1', 'e2'},
            ),
          ],
          loadProgress: (scope) async =>
              SeriesGuideProgress().markWatched(scope, 's1'),
          loadLastPosition: (requested) async {
            positionScopes.add(requested);
            return SeriesGuidePosition(
              scope: requested,
              segmentId: 's1',
              routeId: seriesGuidePublicOrderRouteId,
              routeIndex: 0,
            );
          },
        ),
      );
      expect(positionScopes, <SeriesGuideScope>[scope]);
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );
      expect(
        find.byKey(const ValueKey<String>('series-guide-ordinary-works')),
        findsOneWidget,
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-work-toggle-w1')),
      );
      expect(find.byKey(const ValueKey<String>('series-guide-watched-s1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-current-s1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('series-guide-owned-s1')), findsOneWidget);
    });
  });

  group('C4-BIND SQLite and Bangumi production binding', () {
    BangumiDiscoveryStore episodeStore(DateTime now) => BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((request) async {
            if (request.url.path.endsWith('/episodes')) {
              return _httpJson(<String, Object?>{
                'total': 2,
                'data': <Object?>[
                  _episodeFixture(201, sort: 1, nameCn: '第一话'),
                  _episodeFixture(202, sort: 2, nameCn: '第二话'),
                ],
              });
            }
            return _httpJson(const <String, Object?>{'data': <Object?>[]});
          }),
        ),
        clock: () => now,
      );

    test('production adapter uses actual Bangumi cache and single-work follow contract', () async {
      final directory = await Directory.systemTemp.createTemp('vela_c4bind_bgm_');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': directory.path,
      });
      final repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(() async {
        await repo.close();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final now = DateTime.utc(2026, 12, 17, 10);
      await repo.addStreamFavorite(
        workId: 'bangumi:101',
        label: '追番作品',
        payload: const <String, Object?>{
          'bangumiId': 101,
          'name': 'Bangumi Show',
          'nameCn': '追番作品',
        },
        now: now,
      );
      final store = episodeStore(now);
      await store.refreshEpisodeCatalog(101);
      expect(store.readEpisodeCatalog(101), isNotNull);

      final adapter = SeriesGuideSqliteRepositoryAdapter(
        repository: repo,
        bangumiStore: store,
        clock: () => now,
      );
      final scope = SeriesGuideScope(SeriesGuideScopeKind.work, 'bangumi:101');
      final document = await adapter.buildInitialDocument(scope);
      expect(document, isNotNull);
      expect(document!.works.single.id, 'bangumi:101');
      expect(document.works.single.title, '追番作品');
      expect(
        document.segments.map((segment) => segment.id).toList(),
        <String>['bangumi:101:ep:201', 'bangumi:101:ep:202'],
      );
      expect(
        document.segments.map((segment) => segment.episode.episodeKey).toList(),
        <String>['bangumi:101:ep:201', 'bangumi:101:ep:202'],
      );
      expect((await adapter.loadFavorites())[scope], isTrue);

      expect(await adapter.persistFavorite(scope, false), isTrue);
      expect(await repo.readStreamFavorite('bangumi:101'), isNull);
      expect(await adapter.persistFavorite(scope, true), isTrue);
      final restored = await repo.readStreamFavorite('bangumi:101');
      expect(restored, isNotNull);
      expect(restored!.label, '追番作品');
      expect(restored.payload['bangumiId'], 101);
    });

    test('real temp SQLite restart persists scoped tracking, segments, progress, manual organization and last position', () async {
      final directory = await Directory.systemTemp.createTemp('vela_c4bind_restart_');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': directory.path,
      });
      final now = DateTime.utc(2026, 12, 17, 10);
      late SqliteLibraryRepository repo;
      repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(() async {
        await repo.close();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await repo.catalogTransaction((tx) async {
        await tx.setPreference(
          'local-series',
          const SeriesPreference(audioLanguage: 'ja', subtitleLanguage: 'zh'),
        );
      });
      final adapter = SeriesGuideSqliteRepositoryAdapter(
        repository: repo,
        clock: () => now,
      );
      final seriesScope = SeriesGuideScope(SeriesGuideScopeKind.series, 'arc');
      final subScope = SeriesGuideScope(SeriesGuideScopeKind.subSeries, 'arc-a');
      final workScope = SeriesGuideScope(SeriesGuideScopeKind.work, 'local-series');
      expect(await adapter.persistFavorite(seriesScope, true), isTrue);
      expect(await adapter.persistFavorite(subScope, true), isTrue);
      expect(await adapter.persistFavorite(workScope, true), isTrue);

      final seriesProgress = SeriesGuideProgress()
          .markWatched(seriesScope, 'local-series::s1e1')
          .selectRoute(seriesScope, 'main');
      final subProgress = SeriesGuideProgress().markWatched(
        subScope,
        'local-series::s1e2',
      );
      expect(await adapter.persistProgress(seriesScope, seriesProgress), isTrue);
      expect(await adapter.persistProgress(subScope, subProgress), isTrue);
      expect(
        await adapter.persistLastPosition(
          seriesScope,
          SeriesGuidePosition(
            scope: seriesScope,
            segmentId: 'local-series::s1e1',
            routeId: 'main',
            routeIndex: 0,
          ),
        ),
        isTrue,
      );
      expect(
        await adapter.persistLastPosition(
          subScope,
          SeriesGuidePosition(
            scope: subScope,
            segmentId: 'local-series::s1e2',
          ),
        ),
        isTrue,
      );
      final seriesManual = SeriesGuideManualState(
        workOrder: const <String>['w2', 'w1'],
        segmentOrderByWork: const <String, Iterable<String>>{
          'w1': <String>['s2', 's1'],
        },
      );
      final subManual = SeriesGuideManualState(
        workOrder: const <String>['w1'],
      );
      expect(
        await adapter.persistManualOrganization(seriesScope, seriesManual),
        isTrue,
      );
      expect(
        await adapter.persistManualOrganization(subScope, subManual),
        isTrue,
      );

      await repo.close();
      repo = await SqliteLibraryRepository.open(dataDir);
      final reopened = SeriesGuideSqliteRepositoryAdapter(
        repository: repo,
        clock: () => now,
      );
      final favorites = await reopened.loadFavorites();
      expect(favorites[seriesScope], isTrue);
      expect(favorites[subScope], isTrue);
      expect(favorites[workScope], isTrue);
      final loadedSeries = await reopened.loadProgress(seriesScope);
      expect(loadedSeries.watchedIn(seriesScope), <String>{'local-series::s1e1'});
      expect(loadedSeries.selectedRouteFor(seriesScope), 'main');
      expect(loadedSeries.watchedIn(subScope), isEmpty);
      final loadedSub = await reopened.loadProgress(subScope);
      expect(loadedSub.watchedIn(subScope), <String>{'local-series::s1e2'});
      expect(loadedSub.selectedRouteFor(subScope), isNull);
      expect(loadedSub.watchedIn(seriesScope), isEmpty);
      expect((await reopened.loadProgress(workScope)).watchedIn(workScope), isEmpty);

      final seriesPosition = await reopened.loadLastPosition(seriesScope);
      expect(seriesPosition!.segmentId, 'local-series::s1e1');
      expect(seriesPosition.routeId, 'main');
      expect(seriesPosition.routeIndex, 0);
      final subPosition = await reopened.loadLastPosition(subScope);
      expect(subPosition!.segmentId, 'local-series::s1e2');
      expect(await reopened.loadLastPosition(workScope), isNull);

      final loadedManual = await reopened.loadManualOrganization(seriesScope);
      expect(loadedManual.workOrder, <String>['w2', 'w1']);
      expect(
        loadedManual.segmentOrderByWork['w1'],
        <String>['s2', 's1'],
      );
      final loadedSubManual = await reopened.loadManualOrganization(subScope);
      expect(loadedSubManual.workOrder, <String>['w1']);
      expect(loadedSubManual.segmentOrderByWork, isEmpty);
      expect((await reopened.loadManualOrganization(workScope)).isEmpty, isTrue);

      final preference = await reopened.loadSeriesPreference('local-series');
      expect(preference?.audioLanguage, 'ja');
      expect(preference?.subtitleLanguage, 'zh');

      final rows = await repo.listStreamFavorites(limit: 500);
      expect(
        rows.any(
          (favorite) =>
              favorite.workId == 'series-guide:scope:series:arc' &&
              favorite.chapterKey.isEmpty,
        ),
        isTrue,
      );
      expect(
        rows.any(
          (favorite) =>
              favorite.workId == 'series-guide:segment:series:arc' &&
              favorite.chapterKey == 'local-series::s1e1',
        ),
        isTrue,
      );
      expect(
        rows.any(
          (favorite) =>
              favorite.workId == 'series-guide:manual:series:arc' &&
              favorite.chapterKey.isEmpty,
        ),
        isTrue,
      );
      expect(await repo.latestStreamRuleSnapshot('workspace:stream_rules'), isNull);
    });

    test('production document builds ordinary multi-season navigation with local work identity', () async {
      final directory = await Directory.systemTemp.createTemp('vela_c4bind_season_');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': directory.path,
      });
      final now = DateTime.utc(2026, 12, 17, 10);
      late SqliteLibraryRepository repo;
      repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(() async {
        await repo.close();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await repo.catalogTransaction((tx) async {
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'local-multi',
            displayTitle: '多季本地作品',
            createdAt: now,
            updatedAt: now,
          ),
        );
        for (final (key, title, season, episode) in <(String, String, int, int)>[
          ('s2e1', 'S2E1', 2, 1),
          ('s1e1', 'S1E1', 1, 1),
          ('s1e2', 'S1E2', 1, 2),
        ]) {
          await tx.putEpisode(
            LibraryEpisodeRecord(
              seriesCanonicalId: 'local-multi',
              episodeKey: key,
              title: title,
              updatedAt: now,
              episodeNumber: episode,
              seasonNumber: season,
            ),
          );
        }
        await tx.setPreference(
          'local-multi',
          const SeriesPreference(audioLanguage: 'ja'),
        );
      });
      final scope = SeriesGuideScope(SeriesGuideScopeKind.work, 'local-multi');
      final adapter = SeriesGuideSqliteRepositoryAdapter(
        repository: repo,
        clock: () => now,
      );
      final document = await adapter.buildInitialDocument(scope);
      expect(document, isNotNull);
      expect(document!.works.single.id, 'local-multi');
      expect(
        document.segments.map((segment) => segment.episode.episodeKey).toList(),
        <String>['s1e1', 's1e2', 's2e1'],
      );
      expect(
        document.segments.map((segment) => segment.order).toList(),
        <int>[0, 1, 2],
      );
      final navigation = navigateSeriesGuide(
        document: document,
        scope: scope,
        current: SeriesGuidePosition(
          scope: scope,
          segmentId: document.segments[1].id,
          routeId: seriesGuidePublicOrderRouteId,
          routeIndex: 1,
        ),
      );
      expect(navigation.kind, SeriesGuideNavigationKind.next);
      expect(navigation.target!.segmentId, document.segments[2].id);
      expect(navigation.target!.workId, 'local-multi');
      expect(navigation.target!.crossWork, isFalse);
      expect(navigation.target!.ordinaryNextEpisode, isTrue);
      expect(navigation.target!.autoAdvanceAllowed, isTrue);

      await repo.close();
      repo = await SqliteLibraryRepository.open(dataDir);
      final reopened = SeriesGuideSqliteRepositoryAdapter(
        repository: repo,
        clock: () => now,
      );
      final reopenedDocument = await reopened.buildInitialDocument(scope);
      expect(
        reopenedDocument!.segments
            .map((segment) => segment.episode.episodeKey)
            .toList(),
        <String>['s1e1', 's1e2', 's2e1'],
      );
      expect(
        (await reopened.loadSeriesPreference('local-multi'))?.audioLanguage,
        'ja',
      );
    });

    testWidgets('manual work and segment organization persist and undo reversibly', (tester) async {
      final directory = _tempDir('vela_c4bind_manual_');
      addTearDown(() => _deleteTempDir(directory));
      final file = _writeTemp(
        directory,
        'manual.json',
        _json(
          version: 1,
          works: <Map<String, Object?>>[
            _work('w1', title: '作品一', series: 'saga', order: 1),
            _work('w2', title: '作品二', series: 'saga', order: 2),
          ],
          segments: <Map<String, Object?>>[
            _segment('s1', 'w1', episode: 'e1', order: 1),
            _segment('s2', 'w1', episode: 'e2', order: 2),
            _segment('s3', 'w2', episode: 'e1', order: 1),
          ],
        ),
      );
      final scope = SeriesGuideScope(SeriesGuideScopeKind.series, 'saga');
      final persisted = <SeriesGuideManualState>[];
      var persistSucceeds = true;
      await _pump(
        tester,
        SeriesGuideBindingView(
          scope: scope,
          pickJsonFile: () async => file.path,
          loadConfirmedLibrary: () async => <SeriesGuideConfirmedWork>[
            SeriesGuideConfirmedWork(
              localWorkId: 'w1',
              title: '本地作品一',
              confirmedEpisodeKeys: const <String>{'e1', 'e2'},
            ),
            SeriesGuideConfirmedWork(
              localWorkId: 'w2',
              title: '本地作品二',
              confirmedEpisodeKeys: const <String>{'e1'},
            ),
          ],
          loadManualOrganization: (requested) async =>
              SeriesGuideManualState(),
          persistManualOrganization: (requested, state) async {
            persisted.add(state);
            return persistSucceeds;
          },
        ),
      );
      await _tapReal(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-pick-file')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-confirm')),
      );

      double workTop(String id) => tester
          .getTopLeft(find.byKey(ValueKey<String>('series-guide-work-$id')))
          .dy;
      expect(workTop('w1'), lessThan(workTop('w2')));

      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-move-work-down-w1')),
      );
      expect(persisted.last.workOrder, <String>['w2', 'w1']);
      expect(workTop('w2'), lessThan(workTop('w1')));

      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-binding-undo-manual')),
      );
      expect(persisted.last.workOrder, isEmpty);
      expect(workTop('w1'), lessThan(workTop('w2')));
      expect(
        find.byKey(const ValueKey<String>('series-guide-binding-undo-manual')),
        findsNothing,
      );

      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-work-toggle-w1')),
      );
      double segmentTop(String id) => tester
          .getTopLeft(find.byKey(ValueKey<String>('series-guide-segment-$id')))
          .dy;
      expect(segmentTop('s1'), lessThan(segmentTop('s2')));
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-move-segment-down-s1')),
      );
      expect(
        persisted.last.segmentOrderByWork['w1'],
        <String>['s2', 's1'],
      );
      expect(segmentTop('s2'), lessThan(segmentTop('s1')));

      persistSucceeds = false;
      await _tap(
        tester,
        find.byKey(const ValueKey<String>('series-guide-move-segment-up-s1')),
      );
      expect(persisted.last.segmentOrderByWork['w1'], <String>['s1', 's2']);
      expect(find.textContaining('整理保存失败，已恢复原状态'), findsOneWidget);
      expect(segmentTop('s2'), lessThan(segmentTop('s1')));
    });

    for (final fail in [false, true]) {
      testWidgets('production view ignores late scope A (failure=$fail)', (tester) async {
        final gate = Completer<void>();
        Future<SqliteLibraryRepository> open(int id) async {
          final dir = _tempDir('vela_guide_');
          addTearDown(() => _deleteTempDir(dir));
          final repo = await SqliteLibraryRepository.open(
            VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
          );
          await repo.addStreamFavorite(workId: 'bangumi:$id', label: 'work $id',
              payload: {'bangumiId': id, 'name': 'work $id'}, now: DateTime.utc(2026));
          return repo;
        }
        final a = (await tester.runAsync(() => open(101)))!;
        final b = (await tester.runAsync(() => open(102)))!;
        final store = episodeStore(DateTime.utc(2026));
        await store.refreshEpisodeCatalog(101);
        await store.refreshEpisodeCatalog(102);
        unawaited(a.readSnapshot((_) => gate.future));
        Future<void> show(SqliteLibraryRepository repo, int id) => _pump(tester,
          SeriesGuideProductionView(
            key: const ValueKey<String>('stream-workspace-series-guide'),
            bangumiStore: store,
            scope: SeriesGuideScope(SeriesGuideScopeKind.work, 'bangumi:$id'),
            repository: repo,
          ),
        );
        final view = find.byType(SeriesGuideProductionView);
        final binding = find.byType(SeriesGuideBindingView);
        String? work() => tester.widget<SeriesGuideBindingView>(binding).initialDocument?.works.single.id;
        Future<void> drain(Future<void> barrier) async {
          var done = false;
          unawaited(barrier.then((_) => done = true));
          for (var i = 0; i < 100 && !done; i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            await tester.pump();
          }
          expect(done, isTrue);
          await tester.pumpAndSettle();
        }
        // The adapter queues a snapshot and then a separate favorites read.
        Future<void> loaded(SqliteLibraryRepository repo) async {
          await drain(repo.flush());
          await drain(repo.flush());
        }
        try {
          await show(a, 101);
          final state = tester.state(view);
          expect(binding, findsNothing);
          await show(b, 102);
          expect(tester.state(view), same(state));
          await loaded(b);
          expect(work(), 'bangumi:102');
          // Closing prevents the follow-up favorites read on A.
          final closing = fail ? a.close() : null;
          gate.complete();
          await (closing == null ? loaded(a) : drain(closing));
          expect(find.text('读取本机系列指南数据失败'), findsNothing);
          expect(work(), 'bangumi:102');
        } finally {
          if (!gate.isCompleted) gate.complete();
          await drain(a.close());
          await drain(b.close());
        }
      });
    }

    testWidgets('production view launches from real repository and Bangumi cache', (tester) async {
      final directory = _tempDir('vela_c4bind_view_');
      addTearDown(() => _deleteTempDir(directory));
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': directory.path,
      });
      final now = DateTime.utc(2026, 12, 17, 10);
      late SqliteLibraryRepository repo;
      late BangumiDiscoveryStore store;
      await tester.runAsync(() async {
        repo = await SqliteLibraryRepository.open(dataDir);
        await repo.addStreamFavorite(
          workId: 'bangumi:101',
          label: '追番作品',
          payload: const <String, Object?>{
            'bangumiId': 101,
            'name': 'Bangumi Show',
            'nameCn': '追番作品',
          },
          now: now,
        );
        store = episodeStore(now);
        await store.refreshEpisodeCatalog(101);
      });
      addTearDown(() async {
        await tester.runAsync(() => repo.close());
      });
      final opened = <SeriesGuideChapterOpenRequest>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: VelaAppearanceScope(
            tokens: _tokens,
            child: Scaffold(
              body: SeriesGuideProductionView(
                scope: SeriesGuideScope(SeriesGuideScopeKind.work, 'bangumi:101'),
                repository: repo,
                bangumiStore: store,
                onOpenChapter: (request) async => opened.add(request),
                onOpenWork: (_) async {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      for (var attempt = 0; attempt < 40; attempt++) {
        if (find
                .byKey(const ValueKey<String>('series-guide-ordinary-works'))
                .evaluate()
                .isNotEmpty &&
            find.text('已收藏作品').evaluate().isNotEmpty) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
      }
      expect(
        find.byKey(const ValueKey<String>('series-guide-ordinary-works')),
        findsOneWidget,
      );
      expect(find.text('追番作品'), findsWidgets);
      await _tap(
        tester,
        find.byKey(
          const ValueKey<String>('series-guide-work-toggle-bangumi:101'),
        ),
      );
      expect(
        find.byKey(
          const ValueKey<String>('series-guide-segment-bangumi:101:ep:201'),
        ),
        findsOneWidget,
      );
      await _tapReal(
        tester,
        find.byKey(
          const ValueKey<String>('series-guide-segment-bangumi:101:ep:201'),
        ),
      );
      expect(opened, hasLength(1));
      expect(opened.single.localWorkId, 'bangumi:101');
      expect(opened.single.episodeKey, 'bangumi:101:ep:201');
    });
  });
}
