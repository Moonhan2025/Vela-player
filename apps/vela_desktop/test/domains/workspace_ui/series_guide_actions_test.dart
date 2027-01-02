import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart' show VelaFocusableButton;
import 'package:vela_desktop/src/media/series_exception_reader.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide/guide_sections.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide/models_and_preview.dart';
import 'package:vela_desktop/src/ui/workspace/series_guide_binding.dart'
    show SeriesGuideBindingView, SeriesGuideProductionView;
import 'package:vela_desktop/src/ui/workspace/series_guide_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../catalog_metadata/fixtures/series_graph_response.dart' show reply, root;
import 'series_guide_focus_test.dart' show pumpGuideUntil, seedGuideSource, testGuideWithDatabase;

void main() {
  final scope = SeriesGuideScope(SeriesGuideScopeKind.series, 's');
  final raw = const SeriesExceptionReader().readString(
    '''{"schemaVersion":1,"payload":{"version":1,"reviewSource":"local-editorial","reviewedAt":"2026-12-17T00:00:00Z","works":[{"id":"a","title":"甲","seriesId":"s"},{"id":"b","title":"乙の長い名前・劇場版","seriesId":"s"}],"segments":[{"id":"aa","workId":"a","episode":{"resolvedSeriesId":"a","episodeKey":"e1"}},{"id":"bb","workId":"b","episode":{"resolvedSeriesId":"b","episodeKey":"e1"}}],"routes":[{"id":"main","scope":{"kind":"series","id":"s"},"kind":"main","segmentIds":["aa","bb"]}]}}''',
  );
  Finder by(String id) => find.byKey(ValueKey('series-guide-$id'));
  testWidgets('chapter requests preserve episode identity across source states', (t) async {
    const work = 'bangumi:1';
    final scope = SeriesGuideScope(SeriesGuideScopeKind.work, work);
    String episode(int n) => '$work:ep:${100 + n}';
    final now = DateTime.utc(2026);
    final dir = Directory.systemTemp.createTempSync('guide-identity-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final clips = [for (int n = 1; n <= 3; n++) File('${dir.path}/$n.wav')];
    // A short silent PCM file as the positive control. No player or decoder is started.
    clips.last.writeAsBytesSync([
      ...'RIFF'.codeUnits, 40, 0, 0, 0, ...'WAVEfmt '.codeUnits, 16, 0, 0, 0,
      1, 0, 1, 0, 64, 31, 0, 0, 64, 31, 0, 0, 1, 0, 8, 0,
      ...'data'.codeUnits, 4, 0, 0, 0, 128, 128, 128, 128,
    ]);
    final records = await t.runAsync(() async {
      final repo = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
      );
      try {
        await repo.catalogTransaction((tx) async {
          await tx.putSeries(LibrarySeriesRecord(canonicalId: work,
            displayTitle: 'Alpha', createdAt: now, updatedAt: now));
          await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'disk', displayName: 'Fixture',
            kind: MediaSourceKind.localFile, baseUri: Uri.directory(dir.path)));
          for (int n = 1; n <= 3; n++) {
            await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: work,
              episodeKey: episode(n), episodeNumber: n, title: 'Episode $n', updatedAt: now));
          }
          final rows = <LibraryScanItem>[];
          for (final n in [2, 3]) {
            final item = SourceItemRef(endpointId: 'disk', providerItemId: 'clip-$n',
              kind: MediaSourceKind.localFile, locator: clips[n - 1].path,
              seriesCanonicalId: work, episodeKey: episode(n));
            rows.add((item: item, facts: SourceItemFacts(sourceKey: item.key,
              availability: n == 2 ? SourceItemAvailability.missing : SourceItemAvailability.available),
              metadata: null));
          }
          await tx.applyScanBatch(LibraryScanBatch(
            endpointId: 'disk', scanSessionId: 'fixture', items: rows,
          ));
        });
        final states = await repo.readCatalogSnapshot((v) async {
          final items = await v.sourceItems(seriesCanonicalId: work);
          final facts = await v.factsForKeys(items.map((s) => s.key));
          return {for (final s in items) s.episodeKey: facts[s.key]?.availability};
        });
        expect(states, {episode(2): SourceItemAvailability.missing,
            episode(3): SourceItemAvailability.available});
        final adapter = SeriesGuideSqliteRepositoryAdapter.fromLibrary(repository: repo);
        return (await adapter.buildInitialDocument(scope), await adapter.loadConfirmedLibrary());
      } finally {
        await repo.close();
      }
    });
    expect(clips.map((file) => file.existsSync()), [false, false, true]);
    expect(records!.$2.single.confirmedEpisodeKeys, {for (int n = 1; n <= 3; n++) episode(n)});
    final requests = <SeriesGuideChapterOpenRequest>[];
    await t.binding.setSurfaceSize(const Size(1200, 1100));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
      child: Scaffold(body: SeriesGuideBindingView(
        scope: scope, initialDocument: records.$1, loadConfirmedLibrary: () async => records.$2,
        onOpenChapter: (value) async => requests.add(value),
      )),
    )));
    await t.pumpAndSettle();
    await t.tap(by('work-toggle-$work'));
    await t.pumpAndSettle();
    // Observe the missing-source paths without making their presentation a contract.
    for (final n in [1, 2, 3]) {
      final id = '$work::${episode(n)}';
      final row = by('segment-$id');
      final owned = by('owned-$id').evaluate().isNotEmpty;
      final play = find.descendant(of: row, matching: find.byIcon(Icons.play_circle_outline_rounded));
      final enabled = t.widget<GestureDetector>(row).onTap != null;
      debugPrint('guide chapter=$n owned=$owned playIcon=${play.evaluate().isNotEmpty} enabled=$enabled');
      if (n == 3) {
        expect(owned, isTrue);
        expect(play, findsOneWidget);
        expect(enabled, isTrue);
      }
      requests.clear();
      await t.tap(row);
      await t.pumpAndSettle();
      debugPrint('guide chapter=$n requests=${requests.map((r) => r.episodeKey).toList()}');
      if (enabled) {
        expect(requests.single.localWorkId, work);
        expect(requests.single.episodeKey, episode(n));
        expect(requests.single.segmentId, id);
      } else {
        expect(requests, isEmpty);
      }
    }
  });

  for (final scenario in [
    'missing', 'foreign', 'foreign-enabled', 'stale', 'available', 'available-next',
    'modes', 'callbacks', 'reopened',
  ]) {
    testGuideWithDatabase('workspace source checks: $scenario', (t, repo) async {
      final crossWork = scenario.startsWith('foreign');
      final withSource = !['missing', 'foreign'].contains(scenario);
      if (withSource) await seedGuideSource(t, repo);
      await t.runAsync(() => repo.addStreamFavorite(workId: 'bangumi:1',
        label: 'Alpha', payload: {'bangumiId': 1, 'name': 'Alpha'}, now: DateTime.utc(2026)));
      await t.runAsync(() => repo.catalogTransaction((tx) async {
        final now = DateTime.utc(2026);
        await tx.putSeries(LibrarySeriesRecord(canonicalId: 'bangumi:1',
          displayTitle: 'Alpha', createdAt: now, updatedAt: now));
        await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'bangumi:1',
          episodeKey: 'bangumi:1:ep:101', episodeNumber: 1, title: 'First', updatedAt: now));
        if (scenario == 'modes') {
          await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'bangumi:1',
            episodeKey: 'bangumi:1:ep:102', episodeNumber: 2, title: 'Second', updatedAt: now));
        }
        expect(await tx.sourceItems(), isEmpty);
      }));
      final client = MockClient((r) async => r.url.path == '/v0/episodes'
          ? reply({'total': 1, 'data': [{'id': 101, 'type': 0, 'sort': 1, 'name': 'First'}]})
          : reply({'total': 0, 'data': <Object>[]}));
      await t.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final detail = find.byType(WorkDetailView);
      final plays = <String>[];
      await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StreamWorkspace(
          controller: StreamWorkspaceController()..openSubject(root),
          repositoryResolver: () async => repo,
          storeFactory: () => BangumiDiscoveryStore(client: HttpBangumiSearchClient(client: client)),
          onPlayIntent: (intent) async { plays.add(intent.selectedEpisode.episodeKey); },
          onPlayLocalTarget: (_) async { plays.add('local'); },
        )),
      )));
      await pumpGuideUntil(t, () => detail.evaluate().isNotEmpty && !t.widget<WorkDetailView>(detail).model.isLoading);
      final sources = t.widget<WorkDetailView>(detail).model.chapterByKey('bangumi:1:ep:101')!.sources;
      expect(sources, withSource ? isNotEmpty : isEmpty);
      expect(t.widget<FilledButton>(find.byKey(const ValueKey('work-detail-continue'))).onPressed,
          withSource ? isNotNull : isNull);
      await t.tap(find.byKey(const ValueKey('work-detail-hero-overflow')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('work-detail-series-guide')));
      await pumpGuideUntil(t, () => by('next-action').evaluate().isNotEmpty &&
          find.text('已收藏作品').evaluate().isNotEmpty);
      final state = t.state<StreamNavigationState>(find.byType(StreamWorkspace));
      final before = state.playAttempt;
      var expected = before;
      void setMode(WorkSourceMode mode) {
        // The mode change itself cancels one direct read (no launch).
        if (state.workModel!.sourceMode != mode) expected++;
        t.widget<WorkDetailView>(detail).onSourceModeChanged!(mode);
        expect(state.playAttempt, expected);
      }
      final guide = t.widget<SeriesGuideProductionView>(find.byType(SeriesGuideProductionView));
      final next = by('next-action');
      final oldNext = t.widget<FilledButton>(next).onPressed;
      final enabled = oldNext != null;
      final segment = by('segment-bangumi:1::bangumi:1:ep:101');
      await t.tap(by('work-toggle-bangumi:1'));
      await t.pumpAndSettle();
      final oldTap = t.widget<GestureDetector>(segment).onTap;
      if (withSource) {
        expect(enabled, isTrue);
        expect(oldTap, isNotNull);
      }
      if (scenario.startsWith('available')) {
        await t.tap(scenario == 'available' ? segment : next);
        await pumpGuideUntil(t, () => plays.isNotEmpty);
        expect(plays, ['bangumi:1:ep:101']);
        expect(next, findsNothing);
        return;
      }
      final view = t.widget<SeriesGuideView>(find.byType(SeriesGuideView));
      final nav = navigateSeriesGuide(document: view.document!, scope: view.scope,
          library: view.library, progress: view.progress);
      if (scenario == 'modes') {
        const local = WorkPlaySourceViewData(sourceId: 'ls:x', displayName: 'Local', isLocal: true);
        const offline = WorkPlaySourceViewData(sourceId: 'y', displayName: 'Offline',
            availability: SourceItemAvailability.offline);
        const noRoute = WorkPlaySourceViewData(sourceId: 'z', displayName: 'Disabled',
            routes: [WorkPlayRouteViewData(routeId: 'a', label: 'A', available: false)]);
        for (final (mode, available, problem) in <(WorkSourceMode, List<WorkPlaySourceViewData>?, String?)>[
          (WorkSourceMode.onlineOnly, null, '请回作品页重新选集'),
          (WorkSourceMode.localFirst, [offline, noRoute], '暂无可用来源'),
          (WorkSourceMode.localOnly, [local], '请回作品页选择本地来源'),
          (WorkSourceMode.onlineOnly, [local], '暂无可用来源'),
          (WorkSourceMode.localFirst, [local, ...sources], null),
          (WorkSourceMode.onlineOnly, [noRoute, ...sources], null),
          (WorkSourceMode.localFirst, [], '暂无可用来源'),
        ]) {
          state.workModel = state.workModel!.withSeasons([
            WorkSeasonViewData(seasonKey: 's', label: 'Season', chapters: [
              if (available != null) WorkChapterViewData(chapterKey: 'bangumi:1:ep:101',
                  title: 'First', sources: available),
              WorkChapterViewData(chapterKey: 'bangumi:1:ep:102', title: 'Second', sources: sources),
            ]),
          ]);
          setMode(mode);
          await t.pumpAndSettle();
          expect(state.playAttempt, expected);
          expect(t.widget<FilledButton>(next).onPressed != null, problem == null);
          expect(t.widget<GestureDetector>(segment).onTap != null, problem == null);
          if (problem != null) expect(find.descendant(of: next, matching: find.text(problem)), findsOneWidget);
          expect(t.widget<GestureDetector>(by('segment-bangumi:1::bangumi:1:ep:102')).onTap != null,
              mode != WorkSourceMode.localOnly);
          expect(t.widget<SeriesGuideView>(find.byType(SeriesGuideView)).current, isNull);
        }
      } else if (scenario == 'reopened') {
        await t.tap(by('open-work-bangumi:1'));
        await t.pumpAndSettle();
        expect(next, findsNothing);
        await t.tap(find.byKey(const ValueKey('work-detail-hero-overflow')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('work-detail-series-guide')));
        await pumpGuideUntil(t, () => next.evaluate().isNotEmpty &&
            find.text('已收藏作品').evaluate().isNotEmpty);
        await t.tap(by('work-toggle-bangumi:1'));
        await t.pumpAndSettle();
        oldTap!();
        oldNext!();
        view.onPlayTarget!(nav.target!);
        var returned = false;
        unawaited(guide.onOpenChapter!(SeriesGuideChapterOpenRequest(
          scope: guide.scope, localWorkId: 'bangumi:1', segmentId: nav.target!.segmentId,
          episodeKey: 'bangumi:1:ep:101', explicitCrossWork: false,
        )).then((_) => returned = true));
        await pumpGuideUntil(t, () => returned);
      } else if (scenario == 'callbacks') {
        setMode(WorkSourceMode.localOnly);
        view.onPlayCandidate!(nav.candidates.single);
        await t.pumpAndSettle();
        view.onPlayTarget!(nav.target!);
        await t.pumpAndSettle();
      } else if (crossWork) {
        // Boundary injection only. The work-scoped menu need not expose this request.
        var returned = false;
        unawaited(guide.onOpenChapter!(SeriesGuideChapterOpenRequest(
          scope: guide.scope, localWorkId: 'bangumi:2', segmentId: 'other',
          episodeKey: 'bangumi:1:ep:101', explicitCrossWork: true,
        )).then((_) => returned = true));
        await pumpGuideUntil(t, () => returned);
      } else if (scenario == 'stale') {
        setMode(WorkSourceMode.localOnly);
        // Old listeners can still run before the new frame.
        oldTap!();
        await t.pumpAndSettle();
        oldNext!();
        await t.pumpAndSettle();
      } else if (enabled) {
        await t.tap(by('next-action'));
        await pumpGuideUntil(t, () => find.textContaining('尚未配置可用的在线播放来源').evaluate().isNotEmpty);
        expect(by('next-action'), findsNothing);
      }
      debugPrint('guide $scenario: next enabled=$enabled, '
          'mode cancellations=${expected - before}, additional attempts=${state.playAttempt - expected}, '
          'player intents=$plays, notice=${state.notice}');
      expect(plays, isEmpty);
      expect(state.playAttempt, expected);
      expect(find.byType(SeriesGuideProductionView), findsOneWidget);
      if (scenario == 'foreign-enabled' || scenario == 'reopened') {
        expect(t.widget<FilledButton>(next).onPressed, isNotNull);
        expect(t.widget<GestureDetector>(segment).onTap, isNotNull);
      } else {
        expect(t.widget<FilledButton>(next).onPressed, isNull);
        expect(t.getSemantics(next).getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
        expect(t.widget<GestureDetector>(segment).onTap, isNull);
        expect(find.ancestor(of: segment, matching: find.byType(VelaFocusableButton)), findsNothing);
        expect(find.descendant(of: segment, matching: find.byIcon(Icons.play_circle_outline_rounded)), findsNothing);
        expect(find.text('已拥有'), findsNothing);
        expect(find.descendant(of: segment, matching: find.text('已收录')), findsOneWidget);
        expect(find.text('暂无可用来源'), findsWidgets);
        await t.tap(next);
        await t.pumpAndSettle();
        await t.tap(segment);
        await t.pumpAndSettle();
      }
      expect(t.widget<SeriesGuideView>(find.byType(SeriesGuideView)).current, isNull);
      expect(state.playAttempt, expected);
      final adapter = SeriesGuideSqliteRepositoryAdapter.fromLibrary(repository: repo);
      var read = false;
      SeriesGuidePosition? position;
      unawaited(adapter.loadLastPosition(guide.scope).then((value) {
        position = value;
        read = true;
      }));
      await pumpGuideUntil(t, () => read);
      expect(position, isNull);
      await t.tap(by('open-work-bangumi:1'));
      await t.pumpAndSettle();
      expect(detail, findsOneWidget);
      expect(next, findsNothing);
      expect(plays, isEmpty);
    });
  }

  void check(WidgetTester tester, String id, VelaVisualTokens t) {
    final style = tester.widget<FilledButton>(by(id)).style!;
    for (final state in [
      <WidgetState>{},
      {WidgetState.focused},
      {WidgetState.pressed},
      {WidgetState.hovered},
    ]) {
      expect(style.backgroundColor!.resolve(state), t.actionAccentColor);
      expect(style.foregroundColor!.resolve(state), t.onActionAccentColor);
    }
  }

  for (final theme in VelaSurfaceTheme.values) {
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
    );
    Widget host(Widget child, {double scale = 1}) => MaterialApp(
      home: VelaAppearanceScope(
        tokens: tokens,
        child: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: child),
        ),
      ),
    );
    testWidgets('preview dismisses only itself on Escape $theme', (t) async {
      int outer = 0, cancels = 0;
      await t.pumpWidget(host(Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) outer++;
          return KeyEventResult.ignored;
        },
        child: buildGuideSections(tokens, hasContent: true, pick: () {}, undo: null,
          onClose: () => fail('closed host'), notice: null,
          preview: buildGuidePreview([], raw, 'guide.json'),
          confirm: () => fail('unexpected import'), cancel: () => cancels++,
          content: const SizedBox()),
      )));
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect((cancels, outer), (1, 0));
    });
    testWidgets('preview actions preserve import and cancel at $theme', (
      tester,
    ) async {
      expect(raw.isUsable, isTrue, reason: raw.message);
      int confirm = 0, cancel = 0;
      await tester.binding.setSurfaceSize(const Size(536, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        host(
          buildGuideSections(
            tokens,
            hasContent: true,
            pick: () {},
            undo: () {},
            onClose: () {},
            notice: null,
            preview: buildGuidePreview([], raw, 'guide.json'),
            confirm: () => confirm++,
            cancel: () => cancel++,
            content: const SizedBox(),
          ),
          scale: 1.6,
        ),
      );
      await tester.pumpAndSettle();
      check(tester, 'binding-confirm', tokens);
      for (final action in ['binding-cancel', 'binding-confirm']) {
        await tester.ensureVisible(by(action));
        await tester.pumpAndSettle();
        await tester.tap(by(action));
        await tester.pumpAndSettle();
      }
      expect((cancel, confirm), (1, 1));
      expect(tester.takeException(), isNull);
    });
    testWidgets('refresh preserves only a still playable confirmation $theme', (tester) async {
      await tester.binding.setSurfaceSize(const Size(536, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final progress = SeriesGuideProgress().selectRoute(scope, 'main');
      final current = SeriesGuidePosition(scope: scope, segmentId: 'aa', routeId: 'main', routeIndex: 0);
      final calls = <SeriesGuideJumpTarget>[];
      Future<void> refresh(String? issue) async {
        await tester.pumpWidget(host(SeriesGuideView(
          scope: scope, document: raw.document, progress: progress, current: current,
          chapterIssue: (work, episode) => work == 'b' ? issue : null,
          onPlayTarget: calls.add, onPlayCandidate: (_) => fail('unexpected row launch'),
          onMoveSegment: (_, _, _) {},
        ), scale: 1.6));
        await tester.pumpAndSettle();
      }
      Future<void> tap(String name) async {
        await tester.ensureVisible(by(name));
        await tester.pumpAndSettle();
        await tester.tap(by(name));
        await tester.pumpAndSettle();
      }
      await refresh(null);
      await tap('work-toggle-b');
      await tap('next-action');
      expect(by('cross-work-confirm'), findsOneWidget);
      await refresh(null);
      expect(by('cross-work-confirm'), findsOneWidget);
      final stale = tester.widget<FilledButton>(by('cross-work-confirm')).onPressed!;
      await refresh('请回作品页选择本地来源');
      expect(by('cross-work-confirm'), findsNothing);
      expect(find.text('请回作品页选择本地来源'), findsNWidgets(2));
      await refresh(null);
      stale();
      await tester.pumpAndSettle();
      expect(by('cross-work-confirm'), findsNothing);
      expect(calls, isEmpty);
      await tap('next-action');
      await tap('cross-work-confirm');
      expect(calls.single.workId, 'b');
      expect(tester.takeException(), isNull);
    });
    testWidgets(
      'next requires one explicit confirmation, cancellation and callback removal $theme',
      (tester) async {
        final calls = <SeriesGuideJumpTarget>[];
        Widget page(bool enabled) => host(
          SeriesGuideView(
            scope: scope,
            document: raw.document,
            progress: SeriesGuideProgress().selectRoute(scope, 'main'),
            current: SeriesGuidePosition(
              scope: scope,
              segmentId: 'aa',
              routeId: 'main',
              routeIndex: 0,
            ),
            onPlayTarget: enabled ? calls.add : null,
          ),
        );
        await tester.pumpWidget(page(true));
        await tester.pumpAndSettle();
        Future<void> press(String name) async {
          await tester.ensureVisible(by(name));
          await tester.pumpAndSettle();
          await tester.tap(by(name));
          await tester.pumpAndSettle();
        }

        check(tester, 'next-action', tokens);
        await press('next-action');
        check(tester, 'cross-work-confirm', tokens);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(by('cross-work-confirm'), findsNothing);
        expect(calls, isEmpty);
        expect(tester.widget<FilledButton>(by('next-action')).focusNode?.hasFocus, isTrue);
        await press('next-action');
        final oldConfirm = tester
            .widget<FilledButton>(by('cross-work-confirm'))
            .onPressed!;
        final oldCancel = tester
            .widget<TextButton>(by('cross-work-cancel'))
            .onPressed!;
        final oldNext = tester
            .widget<FilledButton>(by('next-action'))
            .onPressed!;
        await press('cross-work-cancel');
        expect(calls, isEmpty);
        await press('next-action');
        oldConfirm();
        await tester.pumpAndSettle();
        expect(
          calls,
          isEmpty,
          reason: 'retired confirmation consumed new request',
        );
        oldCancel();
        await tester.pumpAndSettle();
        expect(by('cross-work-confirm'), findsOneWidget);
        final submit = tester
            .widget<FilledButton>(by('cross-work-confirm'))
            .onPressed!;
        submit();
        submit();
        await tester.pumpAndSettle();
        expect(calls.single.segmentId, 'bb');
        await press('next-action');
        await tester.pumpWidget(page(false));
        await tester.pumpAndSettle();
        expect(
          tester.widget<FilledButton>(by('next-action')).onPressed,
          isNull,
        );
        expect(by('cross-work-confirm'), findsNothing);
        await tester.pumpWidget(page(true));
        await tester.pumpAndSettle();
        expect(by('cross-work-confirm'), findsNothing);
        oldNext();
        await tester.pumpAndSettle();
        expect(by('cross-work-confirm'), findsNothing);
        await press('next-action');
        final stale = tester
            .widget<FilledButton>(by('cross-work-confirm'))
            .onPressed!;
        await tester.pumpWidget(const SizedBox());
        stale();
        expect(tester.takeException(), isNull);
        expect(calls, hasLength(1));
      },
    );
  }
}
