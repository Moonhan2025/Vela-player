import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        createControlCenterTestController,
        kTestRuntimeConfig;

final _jpegBytes = base64Decode(
  '/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB'
  'AQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAA'
  'AAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=',
);

RecentWatchEntry _makeEntry(int index) => RecentWatchEntry(
  locator: 'C:/videos/Anime_$index - 01.mkv',
  displayTitle: 'Anime $index',
  episodeKey: 'anime-$index-ep1',
  lastPosition: const Duration(minutes: 5),
  duration: const Duration(minutes: 24),
  lastOpenedAt: DateTime.utc(2026, 1, 1, 0, index),
);

class _WindowStateController extends VelaPlayerController {
  _WindowStateController({
    WindowStateSnapshot windowState = const WindowStateSnapshot(),
  }) : _windowState = windowState, // ignore: prefer_initializing_formals
       super(
         runtimeConfig: kTestRuntimeConfig,
         playerBackend: ControlCenterFakePlayerBackend(),
         qualityEngine: ControlCenterFakeQualityEngine(),
         danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
         mediaProvider: ControlCenterFakeMediaProvider(),
         identityResolver: ControlCenterFakeMediaProvider(),
         historyStore: LocalWatchHistoryStore(persistToDisk: false),
       );

  WindowStateSnapshot _windowState;

  @override
  WindowStateSnapshot get windowState => _windowState;

  void setWindowState(WindowStateSnapshot next) {
    _windowState = next;
    notifyListeners();
  }
}

void main() {
  group('VelaPosterCard', () {
    testWidgets(
      'renders edge-to-edge 3:4 poster without outer padding, supports posterFile and fallbackThumbnailFile vignette',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('vela_poster_card_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final posterFile = File(p.join(dir.path, 'poster.jpg'))
          ..writeAsBytesSync(_jpegBytes);
        final thumbFile = File(p.join(dir.path, 'thumb.jpg'))
          ..writeAsBytesSync(_jpegBytes);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 240,
                  child: VelaPosterCard(
                    title: '葬送的芙莉莲',
                    subtitle: '第 2 集 · 04:00 / 24:00',
                    posterFile: posterFile,
                    fallbackThumbnailFile: thumbFile,
                    progress: 0.4,
                    onTap: () {},
                  ),
                ),
              ),
            ),
          ),
        );

        final cardRect = tester.getRect(find.byType(VelaPosterCard));
        final posterRect = tester.getRect(find.byType(AspectRatio));
        expect(posterRect.topLeft, cardRect.topLeft);
        expect(posterRect.width, cardRect.width);
        expect(posterRect.width / posterRect.height, closeTo(0.72, 0.01));

        final posterImg = tester.widget<Image>(find.byType(Image));
        expect(posterImg.fit, BoxFit.cover);
        expect(posterImg.alignment, Alignment.topCenter);
        expect(posterImg.gaplessPlayback, isTrue);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);

        // Switch to 16:9 fallbackThumbnailFile only: center crop + soft vignette.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 240,
                  child: VelaPosterCard(
                    title: '纯截图番剧',
                    fallbackThumbnailFile: thumbFile,
                    onTap: () {},
                  ),
                ),
              ),
            ),
          ),
        );

        final fallbackImg = tester.widget<Image>(find.byType(Image));
        expect(fallbackImg.fit, BoxFit.cover);
        expect(fallbackImg.alignment, Alignment.center);
        expect(fallbackImg.gaplessPlayback, isTrue);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(
          find.descendant(
            of: find.byType(AspectRatio),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is DecoratedBox &&
                  w.decoration is BoxDecoration &&
                  (w.decoration as BoxDecoration).gradient is LinearGradient,
            ),
          ),
          findsOneWidget,
        );

        // No images -> placeholder key preserved.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 240,
                  child: VelaPosterCard(
                    title: '无封面番剧',
                    onTap: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('recent-cover-placeholder')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'hover delete button invokes onDelete without triggering onTap or cover transition',
      (tester) async {
        var tapped = 0;
        var deleted = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 220,
                  child: VelaPosterCard(
                    title: 'Hover Delete Test',
                    subtitle: '第 1 集 · 01:00 / 24:00',
                    progress: 0.1,
                    onTap: () => tapped++,
                    onDelete: () => deleted++,
                  ),
                ),
              ),
            ),
          ),
        );

        expect(find.byIcon(Icons.close_rounded), findsNothing);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(find.byType(VelaPosterCard)));
        await tester.pump();

        final deleteIcon = find.byIcon(Icons.close_rounded);
        expect(deleteIcon, findsOneWidget);
        await tester.tap(deleteIcon);
        await tester.pump();

        expect(deleted, 1);
        expect(tapped, 0);
        expect(
          find.byKey(const ValueKey<String>('home-cover-transition-overlay')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'tapping card fires onTap at 0ms, aligns transition overlay to poster rect, and respects reduceMotion',
      (tester) async {
        var tapped = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 220,
                    child: VelaPosterCard(
                      title: 'Transition Test',
                      subtitle: '第 3 集 · 10:00 / 24:00',
                      progress: 0.42,
                      onTap: () => tapped++,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final expectedPosterRect = tester.getRect(find.byType(AspectRatio));
        await tester.tap(find.byType(VelaPosterCard));
        expect(tapped, 1);

        await tester.pump();
        final overlay = find.byKey(
          const ValueKey<String>('home-cover-transition-overlay'),
        );
        expect(overlay, findsOneWidget);
        final positioned = tester.widget<Positioned>(
          find.descendant(of: overlay, matching: find.byType(Positioned)),
        );
        expect(
          Rect.fromLTWH(
            positioned.left!,
            positioned.top!,
            positioned.width!,
            positioned.height!,
          ),
          expectedPosterRect,
        );
        final clip = tester.widget<ClipRRect>(
          find.descendant(of: overlay, matching: find.byType(ClipRRect)),
        );
        expect(
          clip.borderRadius,
          const BorderRadius.vertical(top: Radius.circular(12)),
        );

        await tester.pump(const Duration(milliseconds: 240));
        expect(overlay, findsNothing);
        expect(tester.binding.transientCallbackCount, 0);

        // Under reduceMotion, onTap still fires synchronously with zero overlay.
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(reduceMotion: true),
              ),
              child: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: 220,
                    child: VelaPosterCard(
                      title: 'Reduce Motion Test',
                      onTap: () => tapped++,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byType(VelaPosterCard));
        expect(tapped, 2);
        await tester.pump();
        expect(overlay, findsNothing);
      },
    );
  });

  group('EmptyStageHome 4 <-> 10 responsive layout', () {
    testWidgets(
      '1280x720 default window uses maxWidth 1040 and strictly renders 4 cards in 1 row',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        for (var i = 1; i <= 10; i++) {
          await controller.historyStore.upsert(_makeEntry(i));
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => EmptyStageHome(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(VelaPosterCard), findsNWidgets(4));
        for (var i = 7; i <= 10; i++) {
          expect(
            find.byKey(ValueKey('C:/videos/Anime_$i - 01.mkv')),
            findsOneWidget,
          );
        }
        for (var i = 1; i <= 6; i++) {
          expect(
            find.byKey(ValueKey('C:/videos/Anime_$i - 01.mkv')),
            findsNothing,
          );
        }

        final constrained = tester.widget<ConstrainedBox>(
          find.descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.byType(ConstrainedBox),
          ).first,
        );
        expect(constrained.constraints.maxWidth, 1040.0);

        final topYs = tester
            .widgetList<VelaPosterCard>(find.byType(VelaPosterCard))
            .map((card) => tester.getTopLeft(find.byWidget(card)).dy)
            .toSet();
        expect(topYs, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'wide 1440x900 viewport expands maxWidth to 1320 and renders 10 cards in 5x2 grid',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1440, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        for (var i = 1; i <= 10; i++) {
          await controller.historyStore.upsert(_makeEntry(i));
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => EmptyStageHome(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(VelaPosterCard), findsNWidgets(10));
        final constrained = tester.widget<ConstrainedBox>(
          find.descendant(
            of: find.byType(SingleChildScrollView),
            matching: find.byType(ConstrainedBox),
          ).first,
        );
        expect(constrained.constraints.maxWidth, 1320.0);

        final cards = tester.widgetList<VelaPosterCard>(
          find.byType(VelaPosterCard),
        );
        final topYs = cards
            .map((card) => tester.getTopLeft(find.byWidget(card)).dy.round())
            .toSet();
        final leftXs = cards
            .map((card) => tester.getTopLeft(find.byWidget(card)).dx.round())
            .toSet();
        expect(topYs, hasLength(2));
        expect(leftXs, hasLength(5));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'maximized or fullscreen window expands 1280x720 layout from 4 to 10 cards reactively',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = _WindowStateController();
        addTearDown(controller.dispose);
        for (var i = 1; i <= 10; i++) {
          await controller.historyStore.upsert(_makeEntry(i));
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => EmptyStageHome(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(VelaPosterCard), findsNWidgets(4));

        controller.setWindowState(
          const WindowStateSnapshot(isMaximized: true),
        );
        await tester.pump();
        expect(find.byType(VelaPosterCard), findsNWidgets(10));

        controller.setWindowState(
          const WindowStateSnapshot(isFullscreen: true),
        );
        await tester.pump();
        expect(find.byType(VelaPosterCard), findsNWidgets(10));

        controller.setWindowState(const WindowStateSnapshot());
        await tester.pump();
        expect(find.byType(VelaPosterCard), findsNWidgets(4));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'narrow 360x640 window degrades gracefully to 1 column with zero overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        for (var i = 1; i <= 5; i++) {
          await controller.historyStore.upsert(_makeEntry(i));
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => EmptyStageHome(controller: controller),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(VelaPosterCard), findsNWidgets(4));
        final xs = tester
            .widgetList<VelaPosterCard>(find.byType(VelaPosterCard))
            .map((card) => tester.getTopLeft(find.byWidget(card)).dx)
            .toSet();
        expect(xs, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
