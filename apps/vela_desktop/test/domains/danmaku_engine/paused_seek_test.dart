import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

void main() {
  testWidgets('paused seeks repaint fixed comments without a clock tick', (
    tester,
  ) async {
    final pipeline = VelaDanmakuPipeline();
    final stoppedClock = ValueNotifier<int>(0);
    addTearDown(pipeline.dispose);
    addTearDown(stoppedClock.dispose);
    await pipeline.applyRemoteComments(
      episodeKey: 'episode',
      comments: const [
        DanmakuComment(
          id: 'late',
          sourceId: 's',
          timestamp: Duration(seconds: 12),
          text: 'late',
          mode: DanmakuMode.topFixed,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
      label: '',
      serverUrl: '',
      serverLabel: '',
      sourceId: 's',
    );
    const late = Duration(milliseconds: 13437);
    var position = late;
    final paused = ValueNotifier(true);
    addTearDown(paused.dispose);
    var notifications = 0;
    pipeline.timelineChanges.addListener(() => notifications++);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(),
          child: DanmakuCanvasOverlay(
            pipeline: pipeline,
            repaintListenable: stoppedClock,
            positionProvider: () => position,
            visible: true,
            isPausedListenable: paused,
            opacity: 1,
            displayAreaFraction: 1,
          ),
        ),
      ),
    );
    final overlay = tester.state(
      find.byType(DanmakuCanvasOverlay),
    ) as DanmakuCanvasOverlayDebugHandle;
    expect(overlay.firstActiveItemY, isNotNull);
    final initialFrame = overlay.paintFrameSeq;
    final revision = pipeline.timelineRevision;

    pipeline.markPlaybackSeek();
    position = const Duration(milliseconds: 3800);
    await tester.pump();
    expect(overlay.paintFrameSeq, initialFrame + 1);
    expect(notifications, 1);
    expect(pipeline.queryWindowView(position), isEmpty);
    expect(overlay.debugHitTest(const Offset(400, 64)), isNull);
    expect(overlay.firstActiveItemY, isNull);

    pipeline.markPlaybackSeek();
    position = late;
    await tester.pump();
    expect(overlay.firstActiveItemY, isNotNull);
    expect(pipeline.timelineRevision, revision);
    expect(overlay.paintFrameSeq, initialFrame + 2);
    expect(notifications, 2);
    expect(pipeline.queryWindowView(position).single.id, 'late');
    final settled = overlay.paintFrameSeq;
    await tester.pump(const Duration(seconds: 1));
    expect(overlay.paintFrameSeq, settled);
    paused.value = false;
    position += const Duration(milliseconds: 16);
    stoppedClock.value++;
    await tester.pump();
    expect(overlay.paintFrameSeq, settled + 1);
    expect(overlay.rasterizedLastFrame, 0);
    expect(overlay.debugHitTest(const Offset(400, 64))?.comment.id, 'late');
    final paint = find
        .descendant(
          of: find.byType(DanmakuCanvasOverlay),
          matching: find.byType(CustomPaint),
        )
        .first;
    final canvas = TestRecordingCanvas();
    tester
        .widget<CustomPaint>(paint)
        .painter!
        .paint(canvas, tester.getSize(paint));
    expect(
      canvas.invocations.where(
        (i) => i.invocation.memberName == #drawImageRect,
      ),
      hasLength(1),
    );
    // Seek notifications must not mask the next normal revision.
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(opacity: .6));
    expect(pipeline.timelineRevision, revision + 1);
    expect(notifications, 3);
  });
}
