import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

void main() {
  late VelaDanmakuPipeline pipeline;
  late ValueNotifier<Duration> position;

  Future<void> load(String text) => pipeline.applyRemoteComments(
    episodeKey: text, label: '', serverUrl: '', serverLabel: '', sourceId: 's',
    comments: [
      DanmakuComment(
        id: 'ref', sourceId: 's', text: text, timestamp: Duration.zero,
        mode: DanmakuMode.scrollRtl, colorArgb: 0xffffffff,
      ),
    ],
  );

  setUp(() async {
    pipeline = VelaDanmakuPipeline();
    position = ValueNotifier(const Duration(seconds: 1));
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      followPlaybackSpeed: false, durationSeconds: 4, opacity: 1,
    ));
    await load('moving');
  });

  tearDown(() async {
    position.dispose();
    await pipeline.dispose();
  });

  Future<DanmakuCanvasOverlayDebugHandle> mount(
    WidgetTester t, {int key = 1, bool visible = true, double dpr = 1,
      bool paused = false, String family = 'Microsoft YaHei UI'}
  ) async {
    await t.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(devicePixelRatio: dpr),
        child: RepaintBoundary(
          key: const ValueKey('stage'),
          child: DanmakuCanvasOverlay(
            key: ValueKey(key), pipeline: pipeline, repaintListenable: position,
            positionProvider: () => position.value, visible: visible, opacity: 1,
            displayAreaFraction: 1, scaleWithScreen: false, topPadding: 16,
            isPaused: paused, fontFamily: family,
          ),
        ),
      ),
    ));
    return t.state(find.byType(DanmakuCanvasOverlay)) as DanmakuCanvasOverlayDebugHandle;
  }

  testWidgets('opacity drag repaints existing glyphs at the new alpha', (t) async {
    final h = await mount(t);
    final image = h.cachedImages.single;
    final epoch = h.debugCacheEpoch;
    final raster = <int>[];
    final alpha = <int>[];
    for (final value in [0.2, 0.4, 0.6, 0.8, 1.0]) {
      await pipeline.updateFilter(pipeline.filterConfig.copyWith(opacity: value));
      await t.pump();
      raster.add(h.rasterizedLastFrame);
      final stage = t.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('stage')));
      final maxAlpha = await t.runAsync(() async {
        final shot = await stage.toImage();
        try {
          final data = await shot.toByteData(format: ui.ImageByteFormat.rawRgba);
          var peak = 0;
          for (var i = 3; i < data!.lengthInBytes; i += 4) {
            if (data.getUint8(i) > peak) peak = data.getUint8(i);
          }
          return peak;
        } finally {
          shot.dispose();
        }
      });
      alpha.add(maxAlpha!);
    }
    debugPrint('DRAG alpha=$alpha raster=$raster disposed=${image.debugDisposed}');
    expect(alpha, [51, 102, 153, 204, 255]);
    expect(raster, everyElement(0));
    expect(h.cachedImages.single, same(image));
    expect(h.debugCacheEpoch, epoch);
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(fontScale: 1.3));
    expect(image.debugDisposed, isTrue);
    await t.pump();
    final scaled = h.cachedImages.single;
    await mount(t, dpr: 2);
    expect(scaled.debugDisposed, isTrue);
    final previous = h.cachedImages.single;
    await load('replacement');
    expect(previous.debugDisposed, isTrue);
    await t.pump();
    expect(h.spriteCacheKeys.single, startsWith('replacement|'));
  });

  testWidgets('same timeline remount, visibility, policy, and explicit seek', (t) async {
    var h = await mount(t);
    double x() => h.debugHitTest(const Offset(620, 30))!.paintedLeft;
    final start = x();
    final speed = h.debugHitTest(const Offset(620, 30))!.velocity;
    pipeline.setPlaybackRate(1.5);
    position.value = const Duration(milliseconds: 1010);
    await t.pump();
    final old = h.cachedImages.single;
    position.value = const Duration(milliseconds: 1055);
    h = await mount(t, key: 2);
    expect(old.debugDisposed, isTrue);
    expect(x(), closeTo(start - speed * .055 / 1.5, .001));
    final retained = x();
    await mount(t, key: 2, visible: false);
    expect(h.cachedImages, isEmpty);
    position.value = const Duration(milliseconds: 1085);
    h = await mount(t, key: 2);
    expect(x(), closeTo(retained - speed * .020, .001));
    pipeline.markPlaybackSeek();
    position.value = const Duration(milliseconds: 1090);
    await t.pump();
    expect(x(), closeTo(start + speed * (1 - 1.090 / 1.5), .001));
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(followPlaybackSpeed: true));
    await t.pump();
    expect(x(), closeTo(start - speed * .090, .001));
  });

  testWidgets('pause, resize, glyph invalidation and publication age', (t) async {
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.binding.setSurfaceSize(const Size(800, 600));
    var h = await mount(t);
    pipeline.setPlaybackRate(1.5);
    position.value = const Duration(milliseconds: 1150);
    await t.pump();
    double age(double width) {
      for (var x = 0.0; x < width; x += 4) {
        final item = h.debugHitTest(Offset(x, 32));
        if (item == null) continue;
        final style = pipeline.filterConfig;
        final pad = style.strokeEnabled ? style.strokeWidth * 1.5 + 2 : 2;
        return (width - item.paintedLeft - pad) / item.velocity;
      }
      throw StateError('missing rolling comment');
    }
    expect(age(800), closeTo(1.1, .000001));
    final image = h.cachedImages.single;
    h = await mount(t, paused: true);
    await t.pump(const Duration(seconds: 2));
    expect(h.cachedImages.single, same(image));
    expect(age(800), closeTo(1.1, .000001));
    await t.binding.setSurfaceSize(const Size(1100, 720));
    h = await mount(t, paused: true);
    expect(age(1100), closeTo(1.1, .000001));
    for (final (dpr, family) in [(2.0, 'Microsoft YaHei UI'), (2.0, 'Ahem')]) {
      final old = h.cachedImages.single;
      h = await mount(t, dpr: dpr, family: family, paused: true);
      expect(old.debugDisposed, isTrue);
      expect(age(1100), closeTo(1.1, .000001));
    }
    final old = h.cachedImages.single;
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(
      fontScale: 1.25, strokeEnabled: false, lineHeightScale: 1.6,
    ));
    await t.pump();
    expect(old.debugDisposed, isTrue);
    expect(age(1100), closeTo(1.1, .000001));
    position.value = const Duration(milliseconds: 1300);
    h = await mount(t, dpr: 2, family: 'Ahem');
    expect(age(1100), closeTo(1.2, .000001));
    await mount(t, visible: false);
    pipeline.setPlaybackRate(1.25, position: const Duration(milliseconds: 1450));
    position.value = const Duration(milliseconds: 1700);
    h = await mount(t, key: 2);
    expect(age(1100), closeTo(1.5, .000001));
    final last = h.cachedImages.single;
    await load('next');
    await t.pump();
    expect(last.debugDisposed, isTrue);
    expect(age(1100), closeTo(1.7 / 1.25, .000001));
  });
}
