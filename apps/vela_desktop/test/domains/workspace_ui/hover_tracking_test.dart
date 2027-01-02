import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

void main() {
  testWidgets('Alt hover tracks a moving comment under a stationary pointer', (
    t,
  ) async {
    t.view.physicalSize = const Size(1280, 720);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final pipeline = VelaDanmakuPipeline();
    final position = ValueNotifier<Duration>(
      const Duration(microseconds: 1841667),
    );
    addTearDown(position.dispose);
    addTearDown(pipeline.dispose);
    await pipeline.updateFilter(
      pipeline.filterConfig.copyWith(
        dedupStrength: DanmakuDedupStrength.off,
        burstClusterEnabled: false,
        displayArea: 1,
        maxVisibleLanes: 14,
      ),
    );
    await pipeline.applyRemoteComments(
      episodeKey: 'episode',
      comments: [
        const DanmakuComment(
          id: 'ref',
          sourceId: 's',
          timestamp: Duration.zero,
          text: 'moving',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
      label: '',
      serverUrl: '',
      serverLabel: '',
      sourceId: 's',
    );
    await t.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(
            devicePixelRatio: 1,
            disableAnimations: true,
          ),
          child: DanmakuCanvasOverlay(
            pipeline: pipeline,
            repaintListenable: position,
            positionProvider: () => position.value,
            visible: true,
            isAltModifierPressed: true,
            opacity: 1,
            displayAreaFraction: 1,
            maxVisibleLanes: 14,
            maxScreenDanmaku: 20,
            scaleWithScreen: false,
            topPadding: 16,
          ),
        ),
      ),
    );
    final h = t.state(
      find.byType(DanmakuCanvasOverlay),
    ) as DanmakuCanvasOverlayDebugHandle;

    final mouse = await t.createGesture(kind: ui.PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(1, 1));
    await t.pump();
    const point = Offset(1100, 30);
    expect(h.debugHitTest(point)?.comment.id, 'ref');
    await mouse.moveTo(point);
    await t.pump();
    final box = find.byKey(const ValueKey('danmaku-inline-hover-box'));
    Future<int> border() async {
      expect(box, findsOneWidget);
      final r = t
          .element(box)
          .findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
      final image = await t.runAsync(() => r.toImage());
      final pixels = await t.runAsync(
        () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      final width = image!.width;
      image.dispose();
      for (int x = 0; x < width; x++) {
        if (pixels!.getUint8((30 * width + x) * 4 + 3) > 12) return x;
      }
      return -1;
    }

    final errors = <double>[];
    for (final i in [0, 1, 2, 3, 4, 8, 12]) {
      if (i != 0) {
        position.value = Duration(
          microseconds: 1841667 + (i * 1000000 / 120).round(),
        );
        await t.pump(const Duration(microseconds: 8333));
      }
      final hit = h.debugHitTest(point);
      expect(hit?.comment.id, 'ref');
      final x = hit!.paintedLeft - 1.5;
      final drawn = await border();
      debugPrint('HOVER i=$i ideal=$x visible=$drawn');
      expect(drawn, greaterThan(0));
      errors.add((drawn - x).abs());
    }
    await mouse.moveTo(const Offset(2, 2));
    await t.pump();
    expect(box, findsNothing);
    expect(errors, everyElement(lessThanOrEqualTo(1)));
  });
}
