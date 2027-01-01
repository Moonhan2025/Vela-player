import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

void main() {
  testWidgets('one-time source is consumed by the first play request', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final plays = <WorkPlayRequest>[];
    final chapter = WorkChapterViewData(
      chapterKey: 'ep1',
      title: 'EP1',
      episodeNumber: 1,
      sources: const [WorkPlaySourceViewData(sourceId: 'stream-rule:r:1', displayName: 'source')],
    );
    final model = WorkDetailViewModel(
      workId: 'w',
      title: 'Work',
      seasons: [
        WorkSeasonViewData(seasonKey: 's', label: 'season', chapters: [chapter]),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WorkDetailView(model: model, onPlayChapter: plays.add),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<WorkDetailViewState>(find.byType(WorkDetailView));
    final choice = state.openSourcePicker(chapter);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('work-detail-source-confirm')));
    await tester.pumpAndSettle();
    await choice;
    state.tapChapter(chapter);
    state.tapChapter(chapter);
    await tester.pumpAndSettle();
    expect(plays.map((p) => p.sourceId), ['stream-rule:r:1', null]);
  });

  testWidgets('1200 episodes keep only viewport cards and isolate hover', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final model = WorkDetailViewModel(
      workId: 'long',
      title: '长篇',
      resume: const WorkResumeViewData(chapterKey: 'ep1052', positionMs: 60000),
      seasons: [
        WorkSeasonViewData(
          seasonKey: 's',
          label: '正片',
          chapters: [
            for (var i = 1; i <= 1200; i++)
              WorkChapterViewData(
                chapterKey: 'ep$i',
                title: '集名$i',
                episodeNumber: i,
              ),
          ],
        ),
      ],
    );
    expect(model.mainEpisodeCount, 1200);
    expect(model.mainEpisode('s', 1052), same(model.chapterByKey('ep1052')));
    await tester.pumpWidget(MaterialApp(home: WorkDetailView(model: model)));
    await tester.pumpAndSettle();
    final scroll = find.byKey(const ValueKey('work-detail-scroll'));
    final cards = find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'work-detail-chapter-ep',
          ),
    );
    expect(tester.widget(scroll), isA<CustomScrollView>());
    expect(find.byType(SliverGrid), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(
            find.byKey(const ValueKey('work-detail-range-1050')),
          )
          .selected,
      isTrue,
    );
    expect(cards.evaluate().length, inInclusiveRange(1, 30));
    expect(find.text('集名1'), findsNothing);
    final current = find.byKey(const ValueKey('work-detail-chapter-ep1052'));
    await tester.ensureVisible(current);
    await tester.pumpAndSettle();
    final before = tester.widget(scroll);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(current));
    await tester.pumpAndSettle();
    expect(tester.widget(scroll), same(before));
    await mouse.removePointer();
    await tester.pumpAndSettle();
    await tester.drag(scroll, const Offset(0, 1200));
    await tester.pumpAndSettle();
    await tester.tap(find.text('51-100'));
    await tester.pumpAndSettle();
    expect(current, findsNothing);
    expect(
      find.byKey(const ValueKey('work-detail-chapter-ep51')),
      findsOneWidget,
    );
    await tester.drag(scroll, const Offset(0, -1800));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('work-detail-chapter-ep100')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('work-detail-chapter-ep51')),
      findsNothing,
    );
    await tester.drag(scroll, const Offset(0, 2000));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('work-detail-view-list')));
    await tester.pumpAndSettle();
    expect(find.byType(SliverList), findsOneWidget);
    expect(cards.evaluate().length, inInclusiveRange(1, 30));
    await tester.drag(scroll, const Offset(0, -720));
    await tester.pumpAndSettle();
    expect(cards.evaluate().length, inInclusiveRange(1, 30));
    expect(tester.takeException(), isNull);
  });

  testWidgets('cover placeholders settle without recurring callbacks', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GridView.count(
          crossAxisCount: 5,
          children: List.generate(50, (_) => const StreamCoverImage(url: null)),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(
      tester
          .widget<StreamCoverImage>(find.byType(StreamCoverImage).first)
          .cacheWidth,
      isNotNull,
    );
  });
}
