import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/danmaku/danmaku_style.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/danmaku_inline_action_bar.dart';

DanmakuComment _comment(
  String id,
  int timeMs,
  String text, {
  String source = 'remote',
  DanmakuMode mode = DanmakuMode.scrollRtl,
  int color = 0xFFFFFFFF,
  bool isSelf = false,
}) => DanmakuComment(
  id: id,
  sourceId: source,
  timestamp: Duration(milliseconds: timeMs),
  text: text,
  mode: mode,
  colorArgb: color,
  isSelf: isSelf,
);

Future<DanmakuLoadResult> _apply(
  VelaDanmakuPipeline pipeline,
  String sourceId,
  List<DanmakuComment> comments, {
  String label = '',
}) => pipeline.applyRemoteComments(
  episodeKey: 'episode',
  comments: comments,
  label: label,
  serverUrl: '',
  serverLabel: '',
  sourceId: sourceId,
);

DanmakuCanvasOverlayDebugHandle _debug(WidgetTester tester) =>
    tester.state(find.byType(DanmakuCanvasOverlay))
        as DanmakuCanvasOverlayDebugHandle;

Future<Uint8List> _readRgbaBytes(WidgetTester tester, ui.Image image) async {
  final byteData = await tester.runAsync(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  );
  return byteData!.buffer.asUint8List();
}

({int maxAbsDiff, int changedPixels}) _diffRgba(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var maxDiff = 0;
  var changed = 0;
  for (var i = 0; i < a.length; i += 4) {
    var pixelChanged = false;
    for (var c = 0; c < 4; c++) {
      final d = (a[i + c] - b[i + c]).abs();
      if (d > maxDiff) maxDiff = d;
      if (d > 0) pixelChanged = true;
    }
    if (pixelChanged) changed++;
  }
  return (maxAbsDiff: maxDiff, changedPixels: changed);
}

void main() {
  group('Zero-allocation painted hit-testing', () {
    test('hitTestPainted scans active items in reverse order and requires matching frameSeq', () {
      final engine = DanmakuLayoutEngine(
        comments: <DanmakuComment>[
          _comment('c1', 1000, '第一条', mode: DanmakuMode.topFixed),
          _comment('c2', 1000, '第二条', mode: DanmakuMode.topFixed),
          _comment('c3', 1000, '跳过渲染', mode: DanmakuMode.topFixed),
        ],
        canvasWidth: 1280,
        canvasHeight: 720,
        measureWidth: (_, _) => 120,
      );

      final items = engine.advance(const Duration(seconds: 1));
      expect(items, hasLength(3));

      // Simulate overlapping painted bounds for c1 (frame 1) and c2 (frame 1),
      // while c3 keeps stale frame 0 (e.g. skipped by raster quota).
      items[0]
        ..lastPaintedFrame = 1
        ..paintedLeft = 100
        ..paintedTop = 20
        ..paintedRight = 220
        ..paintedBottom = 60;
      items[1]
        ..lastPaintedFrame = 1
        ..paintedLeft = 140
        ..paintedTop = 20
        ..paintedRight = 260
        ..paintedBottom = 60;
      items[2]
        ..lastPaintedFrame = 0
        ..paintedLeft = 140
        ..paintedTop = 20
        ..paintedRight = 260
        ..paintedBottom = 60;

      // Overlap point (180, 40) must resolve to last-painted item c2, never c3.
      expect(engine.hitTestPainted(180, 40, frameSeq: 1)?.comment.id, 'c2');
      // Non-overlapping part of c1 hits c1.
      expect(engine.hitTestPainted(110, 40, frameSeq: 1)?.comment.id, 'c1');
      // Stale frameSeq returns null for items painted in frame 1.
      expect(engine.hitTestPainted(110, 40, frameSeq: 2), isNull);
      // Outside bounds & non-finite inputs return null.
      expect(engine.hitTestPainted(50, 40, frameSeq: 1), isNull);
      expect(engine.hitTestPainted(double.nan, 40, frameSeq: 1), isNull);
      expect(engine.hitTestPainted(180, double.infinity, frameSeq: 1), isNull);
    });

    testWidgets(
      'skipped sprites (raster quota) and clipped-out items are never hittable',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final pipeline = VelaDanmakuPipeline();
        final position = ValueNotifier<Duration>(const Duration(seconds: 1));
        addTearDown(pipeline.dispose);
        addTearDown(position.dispose);
        await pipeline.updateFilter(
          pipeline.filterConfig.copyWith(
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
            displayArea: 1.0,
            maxVisibleLanes: 14,
          ),
        );
        // 13 distinct top-fixed comments -> raster quota is 10 per frame,
        // so first frame paints 10 and skips the remaining 3.
        await _apply(pipeline, 'remote', <DanmakuComment>[
          for (var i = 0; i < 13; i++)
            _comment('item-$i', 1000, '弹幕内容-$i', mode: DanmakuMode.topFixed),
        ]);

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(devicePixelRatio: 1),
              child: DanmakuCanvasOverlay(
                repaintListenable: position,
                pipeline: pipeline,
                positionProvider: () => position.value,
                visible: true,
                opacity: 1.0,
                displayAreaFraction: 1.0,
                maxVisibleLanes: 14,
                maxScreenDanmaku: 20,
                scaleWithScreen: false,
                topPadding: 16,
                isPaused: true,
              ),
            ),
          ),
        );

        final handle = _debug(tester);
        expect(handle.rasterizedLastFrame, 10);
        final frame1 = handle.paintFrameSeq;
        expect(frame1, greaterThan(0));

        // 10th item (index 9) was painted; 11th item (index 10) was skipped.
        final item9Center = Offset(640, 16 + 9 * (34 * 1.35) + 14);
        final item10Center = Offset(640, 16 + 10 * (34 * 1.35) + 14);
        expect(handle.debugHitTest(item9Center)?.comment.id, 'item-9');
        expect(handle.debugHitTest(item10Center), isNull);

        // Outside clip rect is never hittable.
        expect(handle.debugHitTest(const Offset(-5, 30)), isNull);
        expect(handle.debugHitTest(const Offset(1285, 30)), isNull);
      },
    );
  });

  group('Inline interaction, selection bar, passthrough & clamping', () {
    testWidgets(
      'playing without Alt passes all taps & double-taps through to stage; Alt enables hover/click & blank tap consumes without play/pause',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final pipeline = VelaDanmakuPipeline();
        final position = ValueNotifier<Duration>(const Duration(seconds: 2));
        final selectionCtrl = DanmakuInlineSelectionController();
        addTearDown(pipeline.dispose);
        addTearDown(position.dispose);
        addTearDown(selectionCtrl.dispose);

        await pipeline.updateFilter(
          pipeline.filterConfig.copyWith(
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
          ),
        );
        await _apply(
          pipeline,
          'bilibili_1',
          <DanmakuComment>[
            _comment(
              'top-1',
              1000,
              '前方高能 ×5',
              source: 'bilibili_1',
              mode: DanmakuMode.topFixed,
            ),
          ],
          label: 'B站',
        );

        var stageTaps = 0;
        var stageDoubleTaps = 0;
        String? blockedKeyword;
        String? blockedSimilar;
        String? copiedText;

        Widget buildStage({
          required bool isPaused,
          required bool isAltPressed,
        }) {
          return Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(devicePixelRatio: 1),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  GestureDetector(
                    key: const ValueKey<String>('stage-gesture'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => stageTaps++,
                    onDoubleTap: () => stageDoubleTaps++,
                    child: const ColoredBox(color: Color(0xFF0D0D0D)),
                  ),
                  DanmakuCanvasOverlay(
                    repaintListenable: position,
                    pipeline: pipeline,
                    positionProvider: () => position.value,
                    visible: true,
                    opacity: 1.0,
                    displayAreaFraction: 0.55,
                    scaleWithScreen: false,
                    topPadding: 28,
                    isPaused: isPaused,
                    isAltModifierPressed: isAltPressed,
                    selectionController: selectionCtrl,
                    onBlockKeyword: (text) => blockedKeyword = text,
                    onBlockSimilar: (text) => blockedSimilar = text,
                    onCopyText: (text) => copiedText = text,
                  ),
                ],
              ),
            ),
          );
        }

        // 1. Playing without Alt: tapping directly on danmaku passes through to stage!
        await tester.pumpWidget(buildStage(isPaused: false, isAltPressed: false));
        final handle = _debug(tester);
        const target = Offset(640, 42);
        expect(handle.debugHitTest(target)?.comment.id, 'top-1');

        await tester.tapAt(target);
        await tester.pump(const Duration(milliseconds: 350));
        expect(stageTaps, 1);
        expect(selectionCtrl.hasSelection, isFalse);
        expect(find.byType(DanmakuInlineActionBar), findsNothing);

        // Double tap also passes through to stage.
        await tester.tapAt(target);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(target);
        await tester.pump(const Duration(milliseconds: 100));
        expect(stageDoubleTaps, 1);

        // 2. Playing with Alt held: hover shows hover box, tap selects danmaku and blocks stage tap.
        await tester.pumpWidget(buildStage(isPaused: false, isAltPressed: true));
        final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: const Offset(10, 10));
        await tester.pump();
        await mouse.moveTo(target);
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('danmaku-inline-hover-box')),
          findsOneWidget,
        );

        await tester.tapAt(target);
        await tester.pump();
        expect(stageTaps, 1);
        expect(selectionCtrl.hasSelection, isTrue);
        expect(
          find.byKey(const ValueKey<String>('danmaku-inline-selection-box')),
          findsOneWidget,
        );
        expect(find.byType(DanmakuInlineActionBar), findsOneWidget);
        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.text('B站'), findsOneWidget);
        expect(find.text('00:01'), findsOneWidget);

        // Release Alt while bar is open, then tap blank stage space:
        // must consume pointer click and only close bar, NEVER trigger stage tap!
        await tester.pumpWidget(buildStage(isPaused: false, isAltPressed: false));
        await tester.tapAt(const Offset(100, 600));
        await tester.pump(const Duration(milliseconds: 350));
        expect(selectionCtrl.hasSelection, isFalse);
        expect(find.byType(DanmakuInlineActionBar), findsNothing);
        expect(stageTaps, 1);

        // Next tap on stage passes through normally.
        await tester.tapAt(const Offset(100, 600));
        await tester.pump(const Duration(milliseconds: 350));
        expect(stageTaps, 2);

        // 3. Paused mode without Alt: blank area passes through to stage,
        // direct tap on danmaku opens bar, copy/block actions strip ×N.
        await tester.pumpWidget(buildStage(isPaused: true, isAltPressed: false));
        await tester.tapAt(const Offset(100, 600));
        await tester.pump(const Duration(milliseconds: 350));
        expect(stageTaps, 3);

        await tester.tapAt(target);
        await tester.pump();
        expect(stageTaps, 3);
        expect(selectionCtrl.hasSelection, isTrue);

        // Copy strips ×5 decoration.
        String? clipboardText;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboardText = (call.arguments as Map)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );

        await tester.tap(find.byKey(const ValueKey<String>('danmaku-inline-copy')));
        await tester.pump();
        expect(copiedText, '前方高能');
        expect(clipboardText, '前方高能');
        expect(selectionCtrl.hasSelection, isFalse);

        // Re-select and test block keyword + block similar + Esc controller clear.
        await tester.tapAt(target);
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('danmaku-inline-block-keyword')),
        );
        await tester.pump();
        expect(blockedKeyword, '前方高能');
        expect(selectionCtrl.hasSelection, isFalse);

        await tester.tapAt(target);
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('danmaku-inline-block-similar')),
        );
        await tester.pump();
        expect(blockedSimilar, '前方高能');
        expect(selectionCtrl.hasSelection, isFalse);

        await tester.tapAt(target);
        await tester.pump();
        expect(selectionCtrl.hasSelection, isTrue);
        expect(selectionCtrl.clearSelection(), isTrue);
        await tester.pump();
        expect(selectionCtrl.hasSelection, isFalse);
        expect(selectionCtrl.clearSelection(), isFalse);
      },
    );

    testWidgets(
      'hides source label when source is unknown/untrusted and clamps action bar inside bottom-edge stage',
      (tester) async {
        tester.view.physicalSize = const Size(640, 360);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final pipeline = VelaDanmakuPipeline();
        final position = ValueNotifier<Duration>(const Duration(seconds: 65));
        addTearDown(pipeline.dispose);
        addTearDown(position.dispose);

        await pipeline.updateFilter(
          pipeline.filterConfig.copyWith(
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
            displayArea: 1.0,
          ),
        );
        await _apply(
          pipeline,
          'danmu_api',
          <DanmakuComment>[
            _comment(
              'bottom-1',
              64000,
              '底部边界弹幕 1920x1080',
              source: 'danmu_api',
              mode: DanmakuMode.bottomFixed,
            ),
          ],
          label: '',
        );

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(devicePixelRatio: 1),
              child: DanmakuCanvasOverlay(
                repaintListenable: position,
                pipeline: pipeline,
                positionProvider: () => position.value,
                visible: true,
                opacity: 1.0,
                displayAreaFraction: 1.0,
                scaleWithScreen: false,
                isPaused: true,
              ),
            ),
          ),
        );

        final handle = _debug(tester);
        // Bottom-fixed comment sits near bottom of 360px stage.
        const hitPos = Offset(320, 344);
        final hit = handle.debugHitTest(hitPos);
        expect(hit?.comment.id, 'bottom-1');

        await tester.tapAt(hitPos);
        await tester.pump();

        final barFinder = find.byType(DanmakuInlineActionBar);
        expect(barFinder, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('danmaku-inline-source-label')),
          findsNothing,
        );
        expect(find.text('01:04'), findsOneWidget);

        final barRect = tester.getRect(barFinder);
        expect(barRect.left, greaterThanOrEqualTo(0));
        expect(barRect.top, greaterThanOrEqualTo(0));
        expect(barRect.right, lessThanOrEqualTo(640));
        expect(barRect.bottom, lessThanOrEqualTo(360));
      },
    );

    testWidgets(
      'HardwareKeyboard Alt key activates inline interaction during playback',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final pipeline = VelaDanmakuPipeline();
        final position = ValueNotifier<Duration>(const Duration(seconds: 2));
        final selectionCtrl = DanmakuInlineSelectionController();
        addTearDown(pipeline.dispose);
        addTearDown(position.dispose);
        addTearDown(selectionCtrl.dispose);

        await _apply(pipeline, 'remote', <DanmakuComment>[
          _comment('k1', 1000, 'Alt快捷键测试', mode: DanmakuMode.topFixed),
        ]);

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(devicePixelRatio: 1),
              child: DanmakuCanvasOverlay(
                repaintListenable: position,
                pipeline: pipeline,
                positionProvider: () => position.value,
                visible: true,
                opacity: 1.0,
                displayAreaFraction: 0.55,
                scaleWithScreen: false,
                topPadding: 24,
                isPaused: false,
                selectionController: selectionCtrl,
              ),
            ),
          ),
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        addTearDown(() => tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft));
        await tester.tapAt(const Offset(400, 38));
        await tester.pump();
        expect(selectionCtrl.hasSelection, isTrue);
        expect(selectionCtrl.selection?.cleanText, 'Alt快捷键测试');
      },
    );
  });

  group('§4.6 HDR linear-RGB color adaptation & sprite cache invalidation', () {
    test('inactive states are bit-exact identity (diff == 0) and pure black stays 0', () {
      const samples = <int>[
        0xFFFFFFFF,
        0xFFFF0000,
        0xFF00FF00,
        0xFF0000FF,
        0xFF00FFFF,
        0x80FB7299,
        0x6612B5F5,
        0xCC12B5F5,
        0xFF808080,
        0xFF202020,
        0xFF000000,
        0x80000000,
      ];

      for (final state in [DisplayHdrState.sdr, DisplayHdrState.unknown]) {
        for (final argb in samples) {
          expect(
            DanmakuHdrColorAdapter.adaptArgb(
              argb,
              displayHdrState: state,
              hdrAdaptiveEnabled: true,
              hdrAdaptiveStrength: 0.85,
            ),
            argb,
          );
          final color = Color(argb);
          expect(
            identical(
              DanmakuHdrColorAdapter.adaptColor(
                color,
                displayHdrState: state,
                hdrAdaptiveEnabled: true,
                hdrAdaptiveStrength: 0.85,
              ),
              color,
            ),
            isTrue,
          );
        }
      }

      for (final argb in samples) {
        expect(
          DanmakuHdrColorAdapter.adaptArgb(
            argb,
            displayHdrState: DisplayHdrState.hdr,
            hdrAdaptiveEnabled: false,
            hdrAdaptiveStrength: 1.0,
          ),
          argb,
        );
        for (final strength in [0.0, -0.5, double.nan]) {
          expect(
            DanmakuHdrColorAdapter.adaptArgb(
              argb,
              displayHdrState: DisplayHdrState.hdr,
              hdrAdaptiveEnabled: true,
              hdrAdaptiveStrength: strength,
            ),
            argb,
          );
        }
      }

      // Pure black stays strictly 0 even at max HDR adaptive strength.
      expect(
        DanmakuHdrColorAdapter.adaptArgb(
          0xFF000000,
          displayHdrState: DisplayHdrState.hdr,
          hdrAdaptiveEnabled: true,
          hdrAdaptiveStrength: 1.0,
        ),
        0xFF000000,
      );
      expect(
        DanmakuHdrColorAdapter.adaptArgb(
          0x80000000,
          displayHdrState: DisplayHdrState.hdr,
          hdrAdaptiveEnabled: true,
          hdrAdaptiveStrength: 1.0,
        ),
        0x80000000,
      );
    });

    test('HDR adaptation reduces luminance monotonically without hue drift and protects dark tones', () {
      double lumOf(int argb) {
        final r = DanmakuHdrColorAdapter.srgbChannelToLinear(((argb >> 16) & 0xFF) / 255.0);
        final g = DanmakuHdrColorAdapter.srgbChannelToLinear(((argb >> 8) & 0xFF) / 255.0);
        final b = DanmakuHdrColorAdapter.srgbChannelToLinear((argb & 0xFF) / 255.0);
        return DanmakuHdrColorAdapter.relativeLuminanceLinear(r, g, b);
      }

      // White monotonic convergence + exact R==G==B balance.
      double prevLum = double.infinity;
      for (final strength in [0.0, 0.2, 0.5, 0.8, 1.0]) {
        final out = DanmakuHdrColorAdapter.adaptArgb(
          0xFFFFFFFF,
          displayHdrState: DisplayHdrState.hdr,
          hdrAdaptiveEnabled: true,
          hdrAdaptiveStrength: strength,
        );
        final r = (out >> 16) & 0xFF;
        final g = (out >> 8) & 0xFF;
        final b = out & 0xFF;
        expect(r, g);
        expect(g, b);
        expect((out >> 24) & 0xFF, 0xFF);
        final l = lumOf(out);
        expect(l, lessThan(prevLum));
        prevLum = l;
      }

      // Mixed bright color preserves linear channel ratios (zero hue drift) and alpha.
      const warmOrange = 0xAAFF8040;
      final outOrange = DanmakuHdrColorAdapter.adaptArgb(
        warmOrange,
        displayHdrState: DisplayHdrState.hdr,
        hdrAdaptiveEnabled: true,
        hdrAdaptiveStrength: 0.6,
      );
      expect((outOrange >> 24) & 0xFF, 0xAA);
      final inLr = DanmakuHdrColorAdapter.srgbChannelToLinear(1.0);
      final inLg = DanmakuHdrColorAdapter.srgbChannelToLinear(0x80 / 255.0);
      final inLb = DanmakuHdrColorAdapter.srgbChannelToLinear(0x40 / 255.0);
      final outLr = DanmakuHdrColorAdapter.srgbChannelToLinear(((outOrange >> 16) & 0xFF) / 255.0);
      final outLg = DanmakuHdrColorAdapter.srgbChannelToLinear(((outOrange >> 8) & 0xFF) / 255.0);
      final outLb = DanmakuHdrColorAdapter.srgbChannelToLinear((outOrange & 0xFF) / 255.0);
      expect(outLg / outLr, closeTo(inLg / inLr, 0.02));
      expect(outLb / outLr, closeTo(inLb / inLr, 0.02));

      // Dark tones experience far gentler relative drop than pure white.
      const dark = 0xFF303030;
      final outDark = DanmakuHdrColorAdapter.adaptArgb(
        dark,
        displayHdrState: DisplayHdrState.hdr,
        hdrAdaptiveEnabled: true,
        hdrAdaptiveStrength: 0.5,
      );
      final whiteDrop = 255 - (DanmakuHdrColorAdapter.adaptArgb(
            0xFFFFFFFF,
            displayHdrState: DisplayHdrState.hdr,
            hdrAdaptiveEnabled: true,
            hdrAdaptiveStrength: 0.5,
          ) &
          0xFF);
      final darkDrop = 0x30 - (outDark & 0xFF);
      expect(darkDrop, lessThan(whiteDrop));
    });

    test('DanmakuPresentationExtension defaults & never persists DisplayHdrState', () {
      const prefs = DanmakuPresentationExtension.defaults;
      expect(prefs.inlineInteractionEnabled, isTrue);
      expect(prefs.hdrAdaptiveEnabled, isFalse);
      expect(prefs.hdrAdaptiveStrength, 0.5);
      expect(prefs.toJson().containsKey('displayHdrState'), isFalse);
      expect(
        const DanmakuPresentationExtension(hdrAdaptiveStrength: 1.8)
            .hdrAdaptiveStrength,
        1.0,
      );
      expect(
        const DanmakuPresentationExtension(hdrAdaptiveStrength: -0.4)
            .hdrAdaptiveStrength,
        0.0,
      );
    });

    testWidgets(
      'sprite cache invalidates cleanly across SDR -> HDR -> SDR with bit-exact SDR restoration',
      (tester) async {
        final pipeline = VelaDanmakuPipeline();
        final position = ValueNotifier<Duration>(const Duration(seconds: 2));
        addTearDown(pipeline.dispose);
        addTearDown(position.dispose);

        await _apply(pipeline, 'remote', <DanmakuComment>[
          _comment('hdr-1', 1000, '白色HDR测试弹幕', mode: DanmakuMode.topFixed),
        ]);

        Widget overlay(DisplayHdrState hdrState, bool enabled, double strength) =>
            Directionality(
              textDirection: TextDirection.ltr,
              child: MediaQuery(
                data: const MediaQueryData(devicePixelRatio: 1),
                child: DanmakuCanvasOverlay(
                  repaintListenable: position,
                  pipeline: pipeline,
                  positionProvider: () => position.value,
                  visible: true,
                  opacity: 1.0,
                  displayAreaFraction: 0.55,
                  scaleWithScreen: false,
                  displayHdrState: hdrState,
                  hdrAdaptiveEnabled: enabled,
                  hdrAdaptiveStrength: strength,
                ),
              ),
            );

        // 1. Initial SDR frame (even with enabled=true & strength=0.75, HDR adaptation MUST stay off).
        await tester.pumpWidget(overlay(DisplayHdrState.sdr, true, 0.75));
        final handle = _debug(tester);
        expect(handle.debugHdrAdaptiveActive, isFalse);
        expect(handle.spriteCacheKeys.single, contains('|4294967295|'));
        final sdrImage = handle.cachedImages.single;
        final sdrBytes = await _readRgbaBytes(tester, sdrImage);
        final epoch1 = handle.debugCacheEpoch;

        // 2. Switch to HDR: old SDR sprite is disposed, epoch increments, HDR sprite is dimmer.
        await tester.pumpWidget(overlay(DisplayHdrState.hdr, true, 0.75));
        expect(sdrImage.debugDisposed, isTrue);
        expect(handle.debugHdrAdaptiveActive, isTrue);
        expect(handle.debugCacheEpoch, greaterThan(epoch1));
        expect(handle.spriteCacheKeys.single, isNot(contains('|4294967295|')));
        final hdrImage = handle.cachedImages.single;
        final hdrBytes = await _readRgbaBytes(tester, hdrImage);
        final hdrDiff = _diffRgba(sdrBytes, hdrBytes);
        expect(hdrDiff.changedPixels, greaterThan(0));
        expect(hdrDiff.maxAbsDiff, greaterThan(20));

        // 3. Switch back to SDR: HDR sprite disposed, restored SDR pixels have maxAbsDiff == 0!
        await tester.pumpWidget(overlay(DisplayHdrState.sdr, true, 0.75));
        expect(hdrImage.debugDisposed, isTrue);
        expect(handle.debugHdrAdaptiveActive, isFalse);
        expect(handle.spriteCacheKeys.single, contains('|4294967295|'));
        final restoredBytes = await _readRgbaBytes(
          tester,
          handle.cachedImages.single,
        );
        final roundTripDiff = _diffRgba(sdrBytes, restoredBytes);
        expect(roundTripDiff.maxAbsDiff, 0);
        expect(roundTripDiff.changedPixels, 0);
      },
    );
  });
}
