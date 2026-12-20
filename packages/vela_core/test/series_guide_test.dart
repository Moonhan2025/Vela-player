import 'package:test/test.dart';
import 'package:vela_core/src/library/series_guide.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  LogicalEpisodeKey key(String work, [String episode = 'e1']) =>
      LogicalEpisodeKey(work, episode);
  SeriesGuideScope scope(SeriesGuideScopeKind kind, String id) =>
      SeriesGuideScope(kind, id);
  SeriesGuideWork work(
    String id, {
    String? subSeries,
    String? series,
    int order = 0,
  }) => SeriesGuideWork(
    id: id,
    title: 'Work $id',
    subSeriesId: subSeries,
    seriesId: series,
    order: order,
  );
  SeriesGuideSegment segment(
    String id,
    String workId, {
    String episode = 'e1',
    int order = 0,
    MediaChapter? chapter,
    SeriesGuideSegmentKind kind = SeriesGuideSegmentKind.episode,
    bool optional = false,
    StreamIdentity? stream,
  }) => SeriesGuideSegment(
    id: id,
    workId: workId,
    episode: key(workId, episode),
    order: order,
    chapter: chapter,
    kind: kind,
    optional: optional,
    stream: stream,
  );
  MediaChapter chapter(int index, String title, int startSeconds) =>
      MediaChapter(
        index: index,
        title: title,
        start: Duration(seconds: startSeconds),
        end: Duration(seconds: startSeconds + 60),
      );

  group('validation', () {
    test('rejects missing references, duplicate ids and conflicting data', () {
      final doc = SeriesGuideDocument(
        version: 1,
        works: [work('w1')],
        segments: [
          segment('s1', 'w1'),
          segment('s1', 'w1'),
          segment('missing-work', 'nope'),
        ],
        routes: [
          SeriesGuideRoute(
            id: 'r1',
            scope: scope(SeriesGuideScopeKind.work, 'w1'),
            segmentIds: ['s1', 'missing-segment'],
          ),
        ],
        relations: [
          SeriesGuideRelation(
            fromWorkId: 'w1',
            toWorkId: 'missing-work',
            kind: SeriesGuideRelationKind.sequel,
          ),
          SeriesGuideRelation(
            fromWorkId: 'w1',
            toWorkId: 'w2',
            kind: SeriesGuideRelationKind.sequel,
          ),
          SeriesGuideRelation(
            fromWorkId: 'w2',
            toWorkId: 'w1',
            kind: SeriesGuideRelationKind.alternate,
          ),
        ],
        exceptions: [
          SeriesGuideException(
            id: 'ex1',
            segmentId: 'missing-segment',
            kind: SeriesGuideExceptionKind.optional,
          ),
          SeriesGuideException(
            id: 'ex2',
            segmentId: 's1',
            kind: SeriesGuideExceptionKind.optional,
          ),
          SeriesGuideException(
            id: 'ex3',
            segmentId: 's1',
            kind: SeriesGuideExceptionKind.skip,
          ),
        ],
      );
      final result = validateSeriesGuide(doc);
      expect(result.isValid, isFalse);
      final kinds = result.issues.map((issue) => issue.kind).toSet();
      expect(kinds, contains(SeriesGuideIssueKind.missingReference));
      expect(kinds, contains(SeriesGuideIssueKind.duplicateId));
      expect(kinds, contains(SeriesGuideIssueKind.conflictingRelation));
      expect(kinds, contains(SeriesGuideIssueKind.conflictingException));
    });

    test('rejects relation cycles and version rollback', () {
      final cyclic = SeriesGuideDocument(
        version: 2,
        works: [work('w1'), work('w2')],
        relations: [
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
      expect(
        validateSeriesGuide(cyclic).issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.cycle),
      );
      final valid = SeriesGuideDocument(version: 2, works: [work('w1')]);
      expect(
        validateSeriesGuide(
          valid,
          previousVersion: 3,
        ).issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.versionRollback),
      );
      expect(
        validateSeriesGuide(
          valid,
          previousVersion: 2,
        ).issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.versionConflict),
      );
      expect(validateSeriesGuide(valid, previousVersion: 1).isValid, isTrue);
    });

    test('enforces limits but allows repeated segments in a route', () {
      final repeated = SeriesGuideDocument(
        version: 1,
        works: [work('w1')],
        segments: [segment('s1', 'w1'), segment('s2', 'w1', order: 1)],
        routes: [
          SeriesGuideRoute(
            id: 'loop',
            scope: scope(SeriesGuideScopeKind.work, 'w1'),
            segmentIds: ['s1', 's1', 's2'],
          ),
        ],
      );
      expect(validateSeriesGuide(repeated).isValid, isTrue);

      final limited = SeriesGuideDocument(
        version: 1,
        works: [work('w1'), work('w2')],
        segments: [segment('s1', 'w1'), segment('s2', 'w2')],
        routes: [
          SeriesGuideRoute(
            id: 'r1',
            scope: scope(SeriesGuideScopeKind.series, 'all'),
            segmentIds: ['s1', 's2'],
          ),
        ],
        limits: const SeriesGuideLimits(
          maxWorks: 1,
          maxSegments: 1,
          maxRoutes: 1,
          maxRouteLength: 1,
        ),
      );
      expect(
        validateSeriesGuide(limited).issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.limitExceeded),
      );
    });
  });

  group('navigation', () {
    test('separates work, sub-series and series tracking scopes', () {
      final arcA = scope(SeriesGuideScopeKind.subSeries, 'arc-a');
      final series = scope(SeriesGuideScopeKind.series, 'saga');
      final workA1 = scope(SeriesGuideScopeKind.work, 'a1');
      final doc = SeriesGuideDocument(
        version: 1,
        works: [
          work('a1', subSeries: 'arc-a', series: 'saga', order: 1),
          work('a2', subSeries: 'arc-a', series: 'saga', order: 2),
          work('b1', subSeries: 'arc-b', series: 'saga', order: 3),
        ],
        segments: [
          segment('a1e1', 'a1', episode: 'e1', order: 1),
          segment('a1e2', 'a1', episode: 'e2', order: 2),
          segment('a2e1', 'a2', episode: 'e1', order: 1),
          segment('b1e1', 'b1', episode: 'e1', order: 1),
        ],
      );
      expect(seriesGuidePublicOrder(doc, arcA), ['a1e1', 'a1e2', 'a2e1']);
      expect(seriesGuidePublicOrder(doc, series), [
        'a1e1',
        'a1e2',
        'a2e1',
        'b1e1',
      ]);

      var progress = SeriesGuideProgress();
      progress = progress.markWatched(workA1, 'a1e1');
      expect(progress.isWatched(workA1, 'a1e1'), isTrue);
      expect(progress.isWatched(arcA, 'a1e1'), isFalse);
      expect(progress.isWatched(series, 'a1e1'), isFalse);
      progress = progress.markWatched(arcA, 'a1e2');
      expect(progress.isWatched(workA1, 'a1e2'), isFalse);
      expect(progress.isWatched(series, 'a1e2'), isFalse);

      final workNav = navigateSeriesGuide(
        document: doc,
        scope: workA1,
        progress: SeriesGuideProgress().markWatched(workA1, 'a1e1'),
      );
      expect(workNav.kind, SeriesGuideNavigationKind.next);
      expect(workNav.target!.segmentId, 'a1e2');
      expect(workNav.target!.routeId, seriesGuidePublicOrderRouteId);
      expect(workNav.usedPublicOrderFallback, isTrue);
      expect(workNav.candidates.every((c) => c.workId == 'a1'), isTrue);

      final seriesNav = navigateSeriesGuide(
        document: doc,
        scope: series,
        progress: SeriesGuideProgress().markWatched(workA1, 'a1e1'),
      );
      expect(seriesNav.target!.segmentId, 'a1e1');
    });

    test(
      'requires route review first time, then falls back to public order',
      () {
        final series = scope(SeriesGuideScopeKind.series, 'routes');
        final doc = SeriesGuideDocument(
          version: 2,
          works: [
            work('route-a', series: 'routes', order: 1),
            work('route-b', series: 'routes', order: 2),
            work('movie-x', series: 'routes', order: 3),
          ],
          segments: [
            segment('a1', 'route-a', episode: 'e1', order: 1),
            segment('a2', 'route-a', episode: 'e2', order: 2),
            segment('b1', 'route-b', episode: 'e1', order: 1),
            segment(
              'mov1',
              'movie-x',
              episode: 'movie',
              order: 2,
              kind: SeriesGuideSegmentKind.movie,
            ),
            segment('b2', 'route-b', episode: 'e2', order: 3),
          ],
          routes: [
            SeriesGuideRoute(
              id: 'route-a',
              scope: series,
              kind: SeriesGuideRouteKind.main,
              segmentIds: ['a1', 'a2'],
            ),
            SeriesGuideRoute(
              id: 'route-b',
              scope: series,
              kind: SeriesGuideRouteKind.alternate,
              segmentIds: ['b1', 'mov1', 'b2'],
            ),
          ],
        );
        final review = navigateSeriesGuide(document: doc, scope: series);
        expect(review.kind, SeriesGuideNavigationKind.routeReview);
        expect(review.target, isNull);
        expect(review.autoAdvanceAllowed, isFalse);
        expect(
          review.routeOptions.map((o) => o.routeId),
          containsAll(['route-a', 'route-b', seriesGuidePublicOrderRouteId]),
        );
        expect(
          review.routeOptions
              .firstWhere((o) => o.isPublicOrderFallback)
              .routeId,
          seriesGuidePublicOrderRouteId,
        );

        final publicFallback = navigateSeriesGuide(
          document: doc,
          scope: series,
          selectedRouteId: seriesGuidePublicOrderRouteId,
        );
        expect(publicFallback.kind, SeriesGuideNavigationKind.next);
        expect(publicFallback.usedPublicOrderFallback, isTrue);
        expect(publicFallback.target!.segmentId, 'a1');

        final chosen = navigateSeriesGuide(
          document: doc,
          scope: series,
          selectedRouteId: 'route-b',
        );
        expect(chosen.target!.segmentId, 'b1');
        expect(chosen.usedPublicOrderFallback, isFalse);

        final toMovie = navigateSeriesGuide(
          document: doc,
          scope: series,
          selectedRouteId: 'route-b',
          current: SeriesGuidePosition(
            scope: series,
            segmentId: 'b1',
            routeId: 'route-b',
            routeIndex: 0,
          ),
        );
        expect(toMovie.kind, SeriesGuideNavigationKind.next);
        expect(toMovie.target!.segmentId, 'mov1');
        expect(toMovie.target!.crossWork, isTrue);
        expect(toMovie.target!.movieAlternate, isTrue);
        expect(toMovie.target!.requiresExplicitConfirmation, isTrue);
        expect(toMovie.target!.autoAdvanceAllowed, isFalse);
        expect(toMovie.target!.ordinaryNextEpisode, isFalse);
        expect(toMovie.crossWork, isTrue);
        expect(toMovie.autoAdvanceAllowed, isFalse);
      },
    );

    test('tracks optional, watched, owned and candidate states and returns to '
        'current chapter', () {
      final workScope = scope(SeriesGuideScopeKind.work, 'arc');
      final doc = SeriesGuideDocument(
        version: 1,
        works: [work('arc')],
        segments: [
          segment(
            'e1',
            'arc',
            episode: 'e1',
            order: 1,
            chapter: chapter(0, 'Start', 0),
          ),
          segment(
            'e2',
            'arc',
            episode: 'e2',
            order: 2,
            chapter: chapter(1, 'Main', 300),
          ),
          segment('opt', 'arc', episode: 'sp', order: 3, optional: true),
          segment(
            'e3',
            'arc',
            episode: 'e3',
            order: 4,
            chapter: chapter(2, 'End', 900),
          ),
        ],
        exceptions: [
          SeriesGuideException(
            id: 'skip-opt-dup',
            segmentId: 'opt',
            kind: SeriesGuideExceptionKind.optional,
          ),
        ],
      );
      final progress = SeriesGuideProgress().markWatched(workScope, 'e1');
      final library = SeriesGuideLibraryState(
        ownedSegmentIds: ['e1', 'e2', 'e3'],
      );
      final nav = navigateSeriesGuide(
        document: doc,
        scope: workScope,
        progress: progress,
        library: library,
      );
      expect(nav.kind, SeriesGuideNavigationKind.next);
      expect(nav.target!.segmentId, 'e2');
      expect(nav.target!.chapter, chapter(1, 'Main', 300));
      final byId = {for (final c in nav.candidates) c.segmentId: c};
      expect(byId['e1']!.watched, isTrue);
      expect(byId['e1']!.owned, isTrue);
      expect(byId['e1']!.candidate, isFalse);
      expect(byId['e2']!.watched, isFalse);
      expect(byId['e2']!.owned, isTrue);
      expect(byId['e2']!.candidate, isTrue);
      expect(byId['opt']!.optional, isTrue);
      expect(byId['opt']!.candidate, isFalse);

      final currentChapter = chapter(1, 'Main', 300);
      final fromCurrent = navigateSeriesGuide(
        document: doc,
        scope: workScope,
        progress: progress,
        library: library,
        current: SeriesGuidePosition(
          scope: workScope,
          segmentId: 'e2',
          routeId: seriesGuidePublicOrderRouteId,
          routeIndex: 1,
          chapter: currentChapter,
        ),
      );
      expect(fromCurrent.kind, SeriesGuideNavigationKind.next);
      expect(fromCurrent.target!.segmentId, 'e3');
      expect(fromCurrent.target!.ordinaryNextEpisode, isTrue);
      expect(fromCurrent.autoAdvanceAllowed, isTrue);
      expect(fromCurrent.target!.requiresExplicitConfirmation, isFalse);
      expect(fromCurrent.returnToCurrentChapter!.segmentId, 'e2');
      expect(fromCurrent.returnToCurrentChapter!.chapter, currentChapter);
      expect(fromCurrent.returnToCurrentChapter!.routeIndex, 1);
    });

    test('allows repeated segments and keeps accurate occurrence jumps', () {
      final workScope = scope(SeriesGuideScopeKind.work, 'loop');
      final doc = SeriesGuideDocument(
        version: 1,
        works: [work('loop')],
        segments: [
          segment(
            'e1',
            'loop',
            episode: 'e1',
            order: 1,
            chapter: chapter(0, 'Loop A', 0),
          ),
          segment('e2', 'loop', episode: 'e2', order: 2),
        ],
        routes: [
          SeriesGuideRoute(
            id: 'loop-route',
            scope: workScope,
            segmentIds: ['e1', 'e1', 'e2'],
          ),
        ],
      );
      final nav = navigateSeriesGuide(
        document: doc,
        scope: workScope,
        selectedRouteId: 'loop-route',
        current: SeriesGuidePosition(
          scope: workScope,
          segmentId: 'e1',
          routeId: 'loop-route',
          routeIndex: 0,
        ),
      );
      expect(nav.kind, SeriesGuideNavigationKind.next);
      expect(nav.target!.segmentId, 'e1');
      expect(nav.target!.routeId, 'loop-route');
      expect(nav.target!.routeIndex, 1);

      final watched = navigateSeriesGuide(
        document: doc,
        scope: workScope,
        selectedRouteId: 'loop-route',
        progress: SeriesGuideProgress().markWatched(workScope, 'e1'),
      );
      expect(watched.target!.segmentId, 'e2');
      expect(watched.target!.routeIndex, 2);
    });

    test('supports interleaved ensemble routes with explicit cross-work '
        'steps', () {
      final series = scope(SeriesGuideScopeKind.series, 'ensemble');
      final doc = SeriesGuideDocument(
        version: 1,
        works: [
          work('p1', series: 'ensemble', order: 1),
          work('p2', series: 'ensemble', order: 2),
          work('p3', series: 'ensemble', order: 3),
        ],
        segments: [
          segment('p1a', 'p1', episode: 'a', order: 1),
          segment('p1b', 'p1', episode: 'b', order: 2),
          segment('p2a', 'p2', episode: 'a', order: 1),
          segment('p3a', 'p3', episode: 'a', order: 1),
        ],
        routes: [
          SeriesGuideRoute(
            id: 'ensemble-main',
            scope: series,
            segmentIds: ['p1a', 'p2a', 'p1b', 'p3a'],
          ),
        ],
      );
      final first = navigateSeriesGuide(
        document: doc,
        scope: series,
        selectedRouteId: 'ensemble-main',
      );
      expect(first.target!.segmentId, 'p1a');
      final second = navigateSeriesGuide(
        document: doc,
        scope: series,
        selectedRouteId: 'ensemble-main',
        current: SeriesGuidePosition(
          scope: series,
          segmentId: 'p1a',
          routeId: 'ensemble-main',
          routeIndex: 0,
        ),
      );
      expect(second.target!.segmentId, 'p2a');
      expect(second.target!.crossWork, isTrue);
      expect(second.target!.requiresExplicitConfirmation, isTrue);
      expect(second.autoAdvanceAllowed, isFalse);
      expect(second.target!.ordinaryNextEpisode, isFalse);
    });

    test('applies exceptions and A1 admission isolation', () {
      final workScope = scope(SeriesGuideScopeKind.work, 'admit');
      final revoked = StreamIdentity(
        episode: key('admit', 'e1'),
        sourceKey: (endpointId: 'nas', providerItemId: 'revoked'),
        assetRevision: 'r1',
        bindingRevision: 'b1',
        revoked: true,
      );
      final clean = StreamIdentity(
        episode: key('admit', 'e3'),
        sourceKey: (endpointId: 'nas', providerItemId: 'clean'),
        assetRevision: 'r1',
        bindingRevision: 'b1',
      );
      final doc = SeriesGuideDocument(
        version: 1,
        works: [work('admit')],
        segments: [
          segment('e1', 'admit', episode: 'e1', order: 1, stream: revoked),
          segment('e2', 'admit', episode: 'e2', order: 2),
          segment('e3', 'admit', episode: 'e3', order: 3, stream: clean),
        ],
        exceptions: [
          SeriesGuideException(
            id: 'skip-e2',
            segmentId: 'e2',
            kind: SeriesGuideExceptionKind.skip,
          ),
          SeriesGuideException(
            id: 'movie-e3',
            segmentId: 'e3',
            kind: SeriesGuideExceptionKind.movieAlternate,
          ),
        ],
      );
      final nav = navigateSeriesGuide(document: doc, scope: workScope);
      expect(nav.kind, SeriesGuideNavigationKind.next);
      expect(nav.target!.segmentId, 'e3');
      expect(nav.target!.movieAlternate, isTrue);
      expect(nav.target!.requiresExplicitConfirmation, isTrue);
      expect(nav.target!.autoAdvanceAllowed, isFalse);
      final byId = {for (final c in nav.candidates) c.segmentId: c};
      expect(byId.containsKey('e2'), isFalse);
      expect(byId['e1']!.admissible, isFalse);
      expect(byId['e1']!.candidate, isFalse);
      expect(byId['e3']!.admissible, isTrue);
      expect(byId['e3']!.candidate, isTrue);
    });

    test('blocks invalid documents and enforces navigation safety cap', () {
      final workScope = scope(SeriesGuideScopeKind.work, 'safe');
      final cyclic = SeriesGuideDocument(
        version: 1,
        works: [work('safe'), work('other')],
        segments: [segment('s1', 'safe')],
        relations: [
          SeriesGuideRelation(
            fromWorkId: 'safe',
            toWorkId: 'other',
            kind: SeriesGuideRelationKind.sequel,
          ),
          SeriesGuideRelation(
            fromWorkId: 'other',
            toWorkId: 'safe',
            kind: SeriesGuideRelationKind.sequel,
          ),
        ],
      );
      final blocked = navigateSeriesGuide(document: cyclic, scope: workScope);
      expect(blocked.kind, SeriesGuideNavigationKind.blocked);
      expect(
        blocked.issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.cycle),
      );

      final valid = SeriesGuideDocument(
        version: 1,
        works: [work('safe')],
        segments: [
          segment('s1', 'safe', episode: 'e1', order: 1),
          segment('s2', 'safe', episode: 'e2', order: 2),
        ],
      );
      final capped = navigateSeriesGuide(
        document: valid,
        scope: workScope,
        maxSteps: 1,
      );
      expect(capped.kind, SeriesGuideNavigationKind.blocked);
      expect(
        capped.issues.map((i) => i.kind),
        contains(SeriesGuideIssueKind.limitExceeded),
      );
    });
  });
}
