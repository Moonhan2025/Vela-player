import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

// Preserve the reference order at each timestamp. Each six-comment wave
// reserves two bottom lanes, two top lanes and two shared scrolling lanes.
class _Timeline extends Fake implements DanmakuPipeline {
  final comments = [
    for (final id in [0, 3, 1, 4, 2, 5, 6, 9, 10, 7, 11, 8, 12, 15, 13, 16, 14, 17])
      DanmakuComment(
        id: '$id',
        sourceId: 's',
        text: 'SYN-${id.toString().padLeft(2, '0')}',
        mode: const [
          DanmakuMode.bottomFixed,
          DanmakuMode.topFixed,
          DanmakuMode.scrollRtl,
        ][id % 3],
        timestamp: Duration(seconds: const [3, 9, 12][id ~/ 6]),
        fontSize: 25,
        colorArgb: 0xffffffff,
      ),
  ];

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) => comments;
}

void main() {
  testWidgets('dual margins retain all 18 markers at the shared lane boundary', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(2560, 1440);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final timeline = _Timeline();
    final clock = ValueNotifier<Duration>(const Duration(milliseconds: 4200));
    addTearDown(clock.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(devicePixelRatio: 2),
          child: DanmakuCanvasOverlay(
            pipeline: timeline,
            repaintListenable: clock,
            positionProvider: () => clock.value,
            visible: true,
            opacity: 0.38,
            displayAreaFraction: 0.55,
            maxVisibleLanes: 10,
            topPadding: 28,
            avoidSubtitles: true,
            secondarySubtitleActive: true,
          ),
        ),
      ),
    );
    final canvas = find.byType(DanmakuCanvasOverlay);
    final handle = tester.state(canvas) as DanmakuCanvasOverlayDebugHandle;
    expect(tester.getSize(canvas), const Size(1280, 720));
    for (final (ms, count) in [(4200, 6), (9800, 12), (13200, 18), (14700, 18)]) {
      clock.value = Duration(milliseconds: ms);
      await tester.pump();
      expect(handle.activeTopPadding, 108);
      final painted = <int, double>{};
      for (var y = 126.0; y < 612; y += 36) {
        for (var x = 0.0; x < 1280; x += 8) {
          final hit = handle.debugHitTest(Offset(x, y));
          if (hit != null) painted[int.parse(hit.comment.id)] = hit.y;
        }
      }
      expect(painted.keys, unorderedEquals(List.generate(count, (i) => i)),
          reason: 'painted identities at $ms ms');
      expect(painted[1], 108);
      expect(painted[0], 576);
      if (count == 18) {
        expect(painted[16], 360);
        expect(painted[15], 396);
      }
    }
  });
}
