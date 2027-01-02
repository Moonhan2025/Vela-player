import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

const _local = WorkPlaySourceViewData(
  sourceId: 'local2', displayName: 'Local', isLocal: true,
  routes: [WorkPlayRouteViewData(routeId: 'cut2', label: 'Cut 2')],
);
const _web = WorkPlaySourceViewData(sourceId: 'online', displayName: 'Online');
const _blocked = WorkPlaySourceViewData(
  sourceId: 'blocked', displayName: 'Blocked', availability: SourceItemAvailability.disabled,
);
const _action = SeriesPlaybackAction.online(state: SeriesPlaybackState.watching);
const _position = 6120;
const _duration = 18123;

Widget _host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      AppearancePreferences.defaults.copyWith(qualityTier: VisualQualityTier.balanced),
    ),
    child: Scaffold(body: child),
  ),
);

Future<void> _desktop(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

WorkDetailViewModel _model({
  String id = 'A',
  int generation = 7,
  List<WorkPlaySourceViewData> sources = const [_web, _local],
  WorkSourceMode mode = WorkSourceMode.localFirst,
  bool favorite = false,
}) => WorkDetailViewModel(
  workId: id, generation: generation, title: 'Fixture $id', isFavorite: favorite,
  selectedChapterKey: 'e1', sourceMode: mode,
  resume: const WorkResumeViewData(chapterKey: 'e2', positionMs: _position, durationMs: _duration),
  seasons: [
    WorkSeasonViewData(seasonKey: 's1', label: 'S1', chapters: [
      WorkChapterViewData(chapterKey: 'e1', title: 'One', episodeNumber: 1, sources: const [_web]),
      WorkChapterViewData(
        chapterKey: 'e2', title: 'Two', episodeNumber: 2, sources: sources,
        progress: _position / _duration, preferredSourceId: 'local2', preferredRouteId: 'cut2',
      ),
      WorkChapterViewData(chapterKey: 'e3', title: 'Three', episodeNumber: 3, sources: const [_web]),
    ]),
  ],
);

Finder _key(String suffix) => find.byKey(ValueKey('work-detail-$suffix'));
Future<void> _tap(WidgetTester t, String suffix) async {
  await t.tap(_key(suffix));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('unusable sources keep reasons and route back to the selected episode', (t) async {
    await _desktop(t);
    final pending = Completer<WorkSourceImportOutcome>();
    final imports = <WorkSourceImportRequest>[];
    final plays = <WorkPlayRequest>[];
    Widget detail(WorkDetailViewModel model) => _host(WorkDetailView(
      model: model,
      onAddPlaySource: (request) {
        imports.add(request);
        return pending.future;
      },
      onPlayChapter: plays.add,
    ));
    await t.pumpWidget(detail(_model(sources: const [_blocked])));
    await t.pumpAndSettle();
    await _tap(t, 'chapter-more-e2');
    expect(find.text('Blocked'), findsOneWidget);
    expect(t.widget<FilledButton>(_key('source-confirm')).onPressed, isNull);
    await _tap(t, 'dialog-add-source');
    expect(imports.single.chapterKey, 'e2');
    expect(imports.single.seasonKey, 's1');
    expect(imports.single.generation, 7);
    expect(t.widget<IconButton>(_key('chapter-more-e2')).onPressed, isNull);
    await t.pumpWidget(detail(_model()));
    pending.complete(WorkSourceImportOutcome.cancelled);
    await t.pumpAndSettle();
    final icon = find.descendant(of: _key('chapter-more-e2'), matching: find.byIcon(Icons.more_horiz_rounded));
    expect(Focus.of(t.element(icon)).hasPrimaryFocus, isTrue);
    final state = t.state<WorkDetailViewState>(find.byType(WorkDetailView));
    expect(state.selectedChapterKey, 'e2');
    expect(plays, isEmpty);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.text('来源 · 本地优先'), findsOneWidget);
    expect(t.getTopLeft(_key('source-option-local2')).dy, lessThan(t.getTopLeft(_key('source-option-online')).dy));
    await _tap(t, 'source-confirm');
    for (final mode in ['list', 'grid']) {
      await _tap(t, 'view-$mode');
      expect(t.widget<IconButton>(_key('view-$mode')).isSelected, isTrue);
      expect(state.selectedChapterKey, 'e2');
      expect(t.widget<LinearProgressIndicator>(_key('chapter-progress-e2')).value, _position / _duration);
    }
    expect(plays, isEmpty);
    await _tap(t, 'chapter-e2');
    final request = plays.single;
    expect((request.workId, request.generation, request.chapterKey), ('A', 7, 'e2'));
    expect((request.sourceId, request.routeId, request.startPositionMs), ('local2', 'cut2', _position));
  });

  testWidgets('empty local filter has no fake add action and favorite follows the model', (t) async {
    await _desktop(t);
    final changes = <bool>[];
    Widget detail(bool favorite) => _host(WorkDetailView(
      model: _model(sources: const [_web], mode: WorkSourceMode.localOnly, favorite: favorite),
      onFavoriteChanged: changes.add,
    ));
    await t.pumpWidget(detail(false));
    await t.pumpAndSettle();
    await _tap(t, 'favorite');
    expect(changes, [true]);
    expect(find.text('已追番'), findsNothing);
    await t.pumpWidget(detail(true));
    await t.pumpAndSettle();
    expect(find.text('已追番'), findsOneWidget);
    for (final tab in ['characters', 'staff', 'relations', 'episodes']) {
      await _tap(t, 'tab-$tab');
    }
    await _tap(t, 'chapter-more-e2');
    expect(find.text('当前没有符合来源策略的可用来源'), findsOneWidget);
    expect(find.text('仅本地模式下不会使用在线来源'), findsOneWidget);
    expect(_key('dialog-add-source'), findsNothing);
    await _tap(t, 'source-cancel');
  });

  testWidgets('failed hero add returns focus to its own menu without dispatching playback', (t) async {
    await _desktop(t);
    final plays = <WorkPlayRequest>[];
    final pending = Completer<WorkSourceImportOutcome>();
    final requests = <WorkSourceImportRequest>[];
    await t.pumpWidget(_host(WorkDetailView(
      model: _model(),
      onPlayChapter: plays.add,
      onAddPlaySource: (request) {
        requests.add(request);
        return pending.future;
      },
    )));
    await t.pumpAndSettle();
    await _tap(t, 'hero-overflow');
    await _tap(t, 'add-source');
    expect(requests.single.chapterKey, 'e1');
    pending.complete(WorkSourceImportOutcome.failed);
    await t.pumpAndSettle();
    final icon = find.descendant(of: _key('hero-overflow'), matching: find.byIcon(Icons.more_horiz_rounded));
    expect(Focus.of(t.element(icon)).hasPrimaryFocus, isTrue);
    expect(plays, isEmpty);
  });

  testWidgets('return after switching works cannot focus or play the reused episode', (t) async {
    await _desktop(t);
    final pending = Completer<WorkSourceImportOutcome>();
    final plays = <WorkPlayRequest>[];
    Widget page(String id, int generation) => _host(WorkDetailView(
      model: _model(id: id, generation: generation, sources: const []),
      onAddPlaySource: (_) => pending.future, onPlayChapter: plays.add,
    ));
    await t.pumpWidget(page('A', 7));
    await t.pumpAndSettle();
    await _tap(t, 'chapter-more-e2');
    await _tap(t, 'dialog-add-source');
    await t.pumpWidget(page('B', 8));
    await t.pumpWidget(page('A', 9));
    await t.pumpAndSettle();
    final title = find.text('追番');
    final focus = Focus.of(t.element(title));
    final grid = find.descendant(of: _key('view-grid'), matching: find.byIcon(Icons.grid_view_rounded));
    final target = Focus.of(t.element(grid));
    target.requestFocus();
    await t.pump();
    pending.complete(WorkSourceImportOutcome.cancelled);
    await t.pumpAndSettle();
    expect(target.hasPrimaryFocus, isTrue);
    expect(focus.hasPrimaryFocus, isFalse);
    expect(t.state<WorkDetailViewState>(find.byType(WorkDetailView)).selectedChapterKey, 'e1');
    expect(plays, isEmpty);
  });

  testWidgets('outer clipping wakes the retained detail shimmer before its deadline', (t) async {
    await _desktop(t);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final result = Completer<File?>();
    final plays = <WorkPlayRequest>[];
    final requests = <String>[];
    await t.pumpWidget(_host(SingleChildScrollView(
      controller: scroll,
      child: Column(children: [
        SizedBox(height: 900, child: RepaintBoundary(child: WorkDetailView(
          model: _model(),
          onPlayChapter: plays.add,
          resolveLocalFrame: (chapter, source, current) {
            requests.add(source.sourceId);
            return result.future;
          },
        ))),
        const SizedBox(height: 1100),
      ]),
    )));
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await t.pump();
    final shimmer = find.byType(VelaSkeletonShimmer);
    expect(t.widget<VelaSkeletonShimmer>(shimmer).active, isTrue);
    expect(requests, ['local2']);
    expect(t.binding.transientCallbackCount, 1);
    for (final offset in [1000.0, 0.0]) {
      scroll.jumpTo(offset);
      await t.pump();
      expect(t.binding.transientCallbackCount, offset == 0 ? 1 : 0);
    }
    await t.pump(const Duration(seconds: 3));
    expect(t.widget<VelaSkeletonShimmer>(shimmer).active, isFalse);
    expect(t.binding.transientCallbackCount, 0);
    result.completeError(const FileSystemException('fixture'));
    await t.pumpAndSettle();
    expect(shimmer, findsNothing);
    await _tap(t, 'chapter-e2');
    expect(plays.single.chapterKey, 'e2');
    expect(plays.single.sourceId, 'local2');
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('switching works discards delayed local art even when the chapter key matches', (t) async {
    await _desktop(t);
    final lateFile = Completer<File?>();
    late bool Function() current;
    final reads = <String>[];
    Widget page(String id, int generation) => _host(WorkDetailView(
      model: _model(id: id, generation: generation),
      resolveLocalFrame: (chapter, source, valid) {
        reads.add(id);
        if (id == 'A') {
          current = valid;
          return lateFile.future;
        }
        return Future<File?>.value();
      },
    ));
    await t.pumpWidget(page('A', 7));
    await t.pump();
    expect(current(), isTrue);
    await t.pumpWidget(page('B', 8));
    expect(current(), isFalse);
    lateFile.complete(File('stale-fixture.png'));
    await t.pumpAndSettle();
    expect(reads, ['A', 'B']);
    expect(_key('chapter-still-e2'), findsNothing);
    expect(find.text('Fixture B'), findsOneWidget);
  });

  testWidgets('drawer current episode accepts keyboard once and keeps nested scrolling', (t) async {
    await _desktop(t);
    final played = <String>[];
    final model = WorkspaceDrawerModel(
      seriesCanonicalId: 's', title: 'Series', subtitle: 'Season', primaryAction: _action,
      primaryActionLabel: 'Play', episodes: [
        for (var i = 1; i <= 8; i++)
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'e$i', title: 'Name $i', episodeNumber: i,
            isCurrent: i == 2, progress: i == 2 ? _position / _duration : null,
          ),
      ],
    );
    await t.pumpWidget(_host(Stack(children: [
      WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () {},
        onPrimaryPlay: (_) {}, onPlayEpisode: (ep) => played.add(ep.episodeKey)),
    ])));
    await t.pumpAndSettle();
    final row = find.byKey(const ValueKey('workspace-drawer-episode-e2'));
    final button = find.descendant(of: row, matching: find.byType(VelaFocusableButton));
    expect(t.widget<VelaFocusableButton>(button).selected, isTrue);
    Focus.of(t.element(find.text('Name 2'))).requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pumpAndSettle();
    expect(played, ['e2']);
    final outer = find.byType(SingleChildScrollView).first;
    await t.drag(outer, const Offset(0, -540));
    await t.pumpAndSettle();
    await t.drag(outer, const Offset(0, 540));
    await t.pumpAndSettle();
    expect(t.widget<LinearProgressIndicator>(find.descendant(
      of: row, matching: find.byType(LinearProgressIndicator),
    )).value, _position / _duration);
    expect(played, ['e2']);
  });

  testWidgets('library keyboard uses the existing action and empty import is optional', (t) async {
    await _desktop(t);
    var opened = 0;
    var drawers = 0;
    var imports = 0;
    final item = WorkspaceSeriesCardModel(
      canonicalId: 'series', title: 'Library item', episodeCount: 3, action: _action,
    );
    Widget library(List<WorkspaceSeriesCardModel> items) => _host(WorkspaceLibraryView(
      items: items, hasNetworkSources: false,
      activeFilter: WorkspaceSourceFilter.all, onFilterChanged: (_) {},
      sort: WorkspaceLibrarySort.title, onSortChanged: (_) {},
      viewMode: WorkspaceLibraryViewMode.list, onViewModeChanged: (_) {},
      onPlaySeries: (_) => opened++, onOpenDrawer: (_) => drawers++,
      onImportTap: items.isEmpty ? () => imports++ : null,
    ));
    await t.pumpWidget(library([item]));
    await t.pumpAndSettle();
    final list = find.widgetWithIcon(IconButton, Icons.view_list_rounded);
    expect(t.widget<IconButton>(list).isSelected, isTrue);
    Focus.of(t.element(find.text('Library item'))).requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(opened, 1);
    expect(drawers, 0);
    await t.pumpWidget(library([]));
    await t.pumpAndSettle();
    await t.tap(find.text('导入媒体或扫描片源'));
    expect(imports, 1);
  });

  testWidgets('library removes duplicate more buttons, prefixes multi-season, splits empty copy and drops toggle tooltip', (t) async {
    await _desktop(t);
    final drawers = <String>[];
    final imports = <int>[];
    final multiSeason = WorkspaceSeriesCardModel(
      canonicalId: 'multi',
      title: 'Multi Season Show',
      episodeCount: 49,
      seasonCount: 3,
      action: _action,
    );
    Widget library(List<WorkspaceSeriesCardModel> items, WorkspaceLibraryViewMode mode) =>
        _host(WorkspaceLibraryView(
          items: items,
          hasNetworkSources: false,
          activeFilter: WorkspaceSourceFilter.all,
          onFilterChanged: (_) {},
          sort: WorkspaceLibrarySort.title,
          onSortChanged: (_) {},
          viewMode: mode,
          onViewModeChanged: (_) {},
          onPlaySeries: (_) {},
          onOpenDrawer: (item) => drawers.add(item.canonicalId),
          onImportTap: () => imports.add(1),
        ));

    // 132-30: Multi-season prefix '共 '
    expect(multiSeason.librarySubtitle, '共 3 季 · 49 集');

    // 132-28 (grid) & 132-38 (view mode toggle has no Tooltip, keeps semantics)
    await t.pumpWidget(library([multiSeason], WorkspaceLibraryViewMode.grid));
    await t.pumpAndSettle();
    expect(find.text('共 3 季 · 49 集'), findsOneWidget);
    final gridIcon = find.byIcon(Icons.grid_view_rounded);
    final listIcon = find.byIcon(Icons.view_list_rounded);
    expect(find.ancestor(of: gridIcon, matching: find.byType(Tooltip)), findsNothing);
    expect(find.ancestor(of: listIcon, matching: find.byType(Tooltip)), findsNothing);
    expect(find.byTooltip('海报墙'), findsNothing);
    expect(find.byTooltip('列表'), findsNothing);
    expect(t.getSemantics(gridIcon).label, '海报墙');
    expect(t.getSemantics(listIcon).label, '列表');
    final poster = t.widget<VelaPosterCard>(
      find.byKey(const ValueKey('workspace-library-poster-multi')),
    );
    expect(poster.onMorePressed, isNull);
    poster.onSecondaryTapUp!(TapUpDetails(kind: PointerDeviceKind.mouse));
    expect(drawers, ['multi']);

    // 132-28 (list): no trailing '打开详情' / more_horiz button, secondary tap still opens drawer
    await t.pumpWidget(library([multiSeason], WorkspaceLibraryViewMode.list));
    await t.pumpAndSettle();
    final row = find.byKey(const ValueKey('workspace-library-row-multi'));
    expect(find.descendant(of: row, matching: find.byIcon(Icons.more_horiz_rounded)), findsNothing);
    expect(find.byTooltip('打开详情'), findsNothing);
    await t.tap(row, buttons: kSecondaryButton);
    await t.pumpAndSettle();
    expect(drawers, ['multi', 'multi']);

    // 132-32: empty filter vs truly empty library
    await t.enterText(find.byType(TextField), 'no-such-show');
    await t.pumpAndSettle();
    expect(find.text('没有符合条件的番剧'), findsOneWidget);
    expect(find.text('导入媒体或扫描片源'), findsNothing);
    await t.enterText(find.byType(TextField), '');
    await t.pumpAndSettle();
    await t.pumpWidget(library([], WorkspaceLibraryViewMode.grid));
    await t.pumpAndSettle();
    expect(find.text('没有符合条件的番剧'), findsNothing);
    expect(find.text('导入媒体或扫描片源'), findsOneWidget);
    await t.tap(find.text('导入媒体或扫描片源'));
    expect(imports, hasLength(1));
  });

  testWidgets('source preview drops duplicate total count and episode more drops tooltip', (t) async {
    await _desktop(t);
    // 132-37: source detail '片库预览' omits redundant '共 X 部'
    final preview = WorkspaceSeriesCardModel(
      canonicalId: 'prev-1',
      title: 'Preview Show',
      episodeCount: 12,
      action: _action,
    );
    final endpoint = WorkspaceSourceEndpointModel(
      endpoint: MediaSourceEndpoint(
        endpointId: 'local-1',
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: 'Local Folder',
        baseUri: Uri.directory(Directory.systemTemp.path),
      ),
      availability: SourceItemAvailability.available,
      seriesCount: 7,
      episodeCount: 84,
      previewSeries: [preview],
    );
    await t.pumpWidget(_host(WorkspaceSourcesView(
      endpoints: [endpoint],
      selectedEndpointId: 'local-1',
      onSelectEndpoint: (_) {},
    )));
    await t.pumpAndSettle();
    expect(find.text('片库预览'), findsOneWidget);
    expect(find.textContaining('片库预览  共'), findsNothing);

    // 132-05-03: episode card more button has no Tooltip, preserves semantics and popup trigger
    await t.pumpWidget(_host(WorkDetailView(model: _model())));
    await t.pumpAndSettle();
    final more = _key('chapter-more-e2');
    expect(find.byTooltip('选择来源与线路'), findsNothing);
    expect(find.descendant(of: more, matching: find.byType(Tooltip)), findsNothing);
    expect(
      t.getSemantics(find.descendant(of: more, matching: find.byIcon(Icons.more_horiz_rounded))).label,
      '选择来源与线路',
    );
    await _tap(t, 'chapter-more-e2');
    expect(find.text('来源 · 本地优先'), findsOneWidget);
  });
}
