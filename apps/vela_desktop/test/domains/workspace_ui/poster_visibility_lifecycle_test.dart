import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart' show CoverGradientSpec;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';

Widget _host(Widget child, {bool reduced = false}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reduced),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(qualityTier: VisualQualityTier.balanced),
      ),
      child: Center(child: child),
    ),
  ),
);

const _tile = RepaintBoundary(
  child: SizedBox(
    width: 80,
    height: 40,
    child: VelaSkeletonShimmer(active: true, child: SizedBox.expand()),
  ),
);

class _Slice extends CustomClipper<Rect> {
  const _Slice(this.left);
  final double left;
  @override
  Rect getClip(Size size) => Rect.fromLTWH(left, 0, 30, size.height);
  @override
  bool shouldReclip(_Slice oldClipper) => oldClipper.left != left;
}

// Change only a retained clip, without repainting the boundary or its child.
class _RetainedClip extends SingleChildRenderObjectWidget {
  const _RetainedClip({required super.child});
  @override
  _ClipBox createRenderObject(BuildContext context) => _ClipBox();
}

class _ClipBox extends RenderRepaintBoundary {
  int paints = 0;
  late ClipRectLayer _clip;

  void reveal(bool visible) {
    _clip.clipRect = visible ? paintBounds : Rect.zero;
    markNeedsCompositedLayerUpdate();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    paints++;
    _clip = context.pushClipRect(true, offset, paintBounds, super.paint)!;
  }
}

void main() {
  testWidgets('retained layer-only clipping stops and wakes in the same frame', (t) async {
    await t.pumpWidget(_host(const _RetainedClip(child: _tile)));
    final box = t.renderObject<_ClipBox>(find.byType(_RetainedClip));
    expect(t.binding.transientCallbackCount, 1);
    final initial = box.paints;
    for (final visible in [false, true, false, true]) {
      box.reveal(visible);
      await t.pump();
      expect(box.paints, initial);
      expect(t.binding.transientCallbackCount, visible ? 1 : 0);
    }
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('nested clips need a common intersection across translated boundaries', (t) async {
    for (final dx in [40.0, 29.0, 30.0, 0.0]) {
      await t.pumpWidget(_host(ClipRect(
        clipper: const _Slice(0),
        child: Transform.translate(
          offset: Offset(dx, 0),
          child: const RepaintBoundary(child: ClipRect(clipper: _Slice(0), child: _tile)),
        ),
      )));
      expect(t.binding.transientCallbackCount, dx < 30 ? 1 : 0, reason: 'dx=$dx');
    }
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('outer scroll alone wakes a retained tile inside an idle inner scroll', (t) async {
    final outer = ScrollController();
    addTearDown(outer.dispose);
    await t.pumpWidget(_host(SizedBox(
      width: 160, height: 120,
      child: SingleChildScrollView(
        controller: outer,
        child: const Column(children: [
          RepaintBoundary(child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: _tile)),
          SizedBox(height: 900),
        ]),
      ),
    )));
    expect(t.binding.transientCallbackCount, 1);
    for (final y in [200.0, 0.0, 200.0, 0.0]) {
      outer.jumpTo(y);
      await t.pump();
      expect(t.binding.transientCallbackCount, y == 0 ? 1 : 0);
    }
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  for (final count in [1, 12]) {
    testWidgets('first frame, offstage, opacity and rapid return x$count', (t) async {
      final tiles = RepaintBoundary(child: Column(children: List.filled(count, _tile)));
      for (final mode in ['off', 'on', 'off', 'on', 'opacity', 'on', 'mute', 'on', 'reduce', 'on']) {
        await t.pumpWidget(_host(
          Offstage(
            offstage: mode == 'off',
            child: TickerMode(
              enabled: mode != 'mute',
              child: Opacity(opacity: mode == 'opacity' ? 0 : 1, child: tiles),
            ),
          ),
          reduced: mode == 'reduce',
        ));
        expect(t.binding.transientCallbackCount, mode == 'on' ? count : 0, reason: mode);
        if (mode != 'on') {
          await t.pump(const Duration(milliseconds: 500));
          expect(t.binding.transientCallbackCount, 0, reason: 'still hidden: $mode');
        }
      }
      await t.pumpWidget(const SizedBox());
      expect(t.binding.transientCallbackCount, 0);
    });
  }

  testWidgets('zero-sized and playback-covered placeholders resume without another pump', (t) async {
    for (final mode in ['empty', 'on', 'play', 'on', 'empty', 'on']) {
      await t.pumpWidget(_host(SizedBox(
        width: mode == 'empty' ? 0 : 100, height: 40,
        child: VelaSkeletonShimmer(active: true, mediaVisible: mode == 'play'),
      )));
      expect(t.binding.transientCallbackCount, mode == 'on' ? 1 : 0, reason: mode);
    }
    await t.pumpWidget(const SizedBox());
    expect(t.binding.transientCallbackCount, 0);
  });

  Widget card(String title, {File? fallback, VoidCallback? more}) => _host(SizedBox(
    width: 144,
    child: VelaPosterCard(
      workKey: 'stable',
      title: title,
      gradientPlaceholder: CoverGradientSpec.fromTitle('Previous full length series title'),
      fallbackThumbnailFile: fallback,
      onMorePressed: more,
      onTap: () {},
    ),
  ));

  final placeholder = find.byKey(const ValueKey('recent-cover-placeholder'));

  testWidgets('late title projection keeps the palette and retires the stale title', (t) async {
    await t.pumpWidget(card('Previous full length series title'));
    final box = t.getRect(placeholder);
    await t.pumpWidget(card('Correct title'));
    expect(t.getRect(placeholder), box);
    expect(find.text('Previous full length series title'), findsNothing);
    expect(find.descendant(of: placeholder, matching: find.text('Correct title')), findsOneWidget);
  });

  testWidgets('opening poster actions never moves or covers the long fallback title', (t) async {
    var taps = 0;
    await t.pumpWidget(card('Previous full length series title', more: () => taps++));
    final title = find.descendant(of: placeholder, matching: find.byType(Text));
    final before = t.getRect(title);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(t.getCenter(placeholder));
    await t.pump();
    final action = find.byWidgetPredicate((w) =>
        w is Semantics && w.properties.label == '更多操作' &&
        w.properties.button == true && w.properties.onTap != null);
    expect(action, findsOneWidget);
    final icon = find.descendant(of: action, matching: find.byType(Icon));
    expect(icon, findsOneWidget);
    expect(t.widget<Icon>(icon).icon, isNotNull);
    expect(t.getRect(title), before);
    expect(before.overlaps(t.getRect(icon)), isFalse);
    expect(before.overlaps(t.getRect(action)), isFalse);
    await t.tap(icon);
    expect(taps, 1);
  });

  testWidgets('failed thumbnail removes its vignette without moving the poster', (t) async {
    final cache = PaintingBinding.instance.imageCache;
    final image = FileImage(File('controlled-fallback.png'));
    final pending = Completer<ImageInfo>();
    cache.putIfAbsent(image, () => OneFrameImageStreamCompleter(pending.future));
    addTearDown(() => cache.evict(image));
    await t.pumpWidget(card('Previous full length series title', fallback: image.file));
    final cover = find.byType(AspectRatio);
    final initial = t.getRect(cover);
    expect(find.byType(VelaSkeletonShimmer), findsOneWidget);
    pending.completeError(StateError('bad frame'));
    await t.pump();
    await t.pump();
    expect(t.getRect(cover), initial);
    expect(placeholder, findsOneWidget);
    expect(t.binding.transientCallbackCount, 0);
    expect(find.descendant(of: cover, matching: find.byWidgetPredicate((w) =>
        w is DecoratedBox && w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).gradient is LinearGradient)), findsOneWidget);
  });
}
