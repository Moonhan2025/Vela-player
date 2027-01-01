// Run explicitly with VELA_QA_ROOT pointing to the isolated QA fixture.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/libmpv_thumbnail_worker.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'shell_osd_v091_wiring_test.dart'
    show buildLocalThumbnailController, thumbnailShellApp;

void main() {
  final root =
      Platform.environment['VELA_QA_ROOT'] ??
      (throw StateError('Set VELA_QA_ROOT to the isolated fixture directory.'));
  final dll = p.join(root, 'dev', 'libmpv-2.dll');
  test(
    'real worker reports missing media without revealing its name',
    () async {
      final worker = LibmpvThumbnailFrameDecoder(libmpvPath: dll);
      addTearDown(worker.dispose);
      expect(
        await worker.open(p.join(root, 'missing-private-video.mkv')),
        isFalse,
      );
      expect(worker.lastError, 'open.file');
    },
  );
  for (final name in ['Vela-PQ-01.mkv', 'VelaTest-E02.mkv']) {
    final source = p.join(root, name);
    for (final route in ['picker', 'argv', 'drop', 'forward', 'enter']) {
      testWidgets('real $name $route seekbar displays decoded pixels', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final controller = buildLocalThumbnailController(p.dirname(dll));
        addTearDown(controller.dispose);
        final resolved = controller.runtimeConfig.resolveLibmpvPath();
        expect(resolved, isNotNull);
        final service = DefaultThumbnailPreviewService(libmpvPath: resolved);

        Future<void> spin(bool Function() until) async {
          for (var i = 0; i < 160 && !until(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(until(), isTrue, reason: service.diagnostics);
        }

        try {
          await tester.pumpWidget(
            thumbnailShellApp(
              VelaShellPage(
                controller: controller,
                startupArgs: route == 'argv' ? [source] : const ['skip'],
                thumbnailService: service,
              ),
            ),
          );
          await tester.pump();
          final provider =
              controller.mediaProvider as LocalFileMediaSourceProvider;
          switch (route) {
            case 'enter':
            case 'picker':
              controller.openMediaItem(
                provider.createLocalPlaybackItem(source),
                showToast: false,
              );
            case 'drop':
              controller.handleDroppedPaths([source]);
            case 'forward':
              controller.dispatchForwardedLaunch(
                SingleInstanceLaunchPayload([source]),
              );
          }
          await spin(
            () =>
                controller.playbackState.isPlaying &&
                !controller.openingMediaNotifier.value.isOpening,
          );
          await tester.pump(const Duration(milliseconds: 120));
          expect(
            controller.currentItem?.locator,
            p.posix.join(root.replaceAll(Platform.pathSeparator, '/'), name),
          );
          await tester.pump(const Duration(seconds: 5));
          await tester.pump(const Duration(milliseconds: 300));
          if (route == 'enter' || route == 'forward') {
            await controller.playerBackend.pause();
            await tester.pump();
            expect(controller.playbackState.isPlaying, isFalse);
          }
          final bar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: Offset.zero);
          await mouse.moveTo(const Offset(200, 300));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          addTearDown(mouse.removePointer);
          final rect = tester.getRect(
            find.byKey(const ValueKey('osd-seekbar')),
          );
          final target = Offset(bar.left + bar.width * .35, rect.center.dy);
          final card = find.byKey(
            const ValueKey('seekbar-thumbnail-preview-card'),
          );
          if (route == 'enter') {
            await mouse.removePointer();
            await mouse.addPointer(location: target);
          } else if (route == 'picker') {
            await mouse.moveTo(target);
          } else if (route == 'argv') {
            await mouse.down(target);
            await mouse.up();
          } else {
            await mouse.down(target);
            await mouse.moveBy(Offset(bar.width * .12, 0));
            await mouse.moveBy(Offset(bar.width * .13, 0));
          }
          await spin(() => card.evaluate().isNotEmpty);
          expect(card, findsOneWidget, reason: service.diagnostics);
          expect(
            controller.readThumbnailDiagnostics?.call(),
            contains('displayed=1'),
          );
          final raw = tester.widget<RawImage>(
            find.descendant(of: card, matching: find.byType(RawImage)),
          );
          expect(raw.image?.width, 168);
          expect(raw.image?.height, 94);
          if (route == 'drop' || route == 'forward') await mouse.up();
          await mouse.moveTo(Offset.zero);
          if (route == 'enter' || route == 'forward') {
            expect(controller.playbackState.isPlaying, isFalse);
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          var done = false;
          service.dispose().then((_) => done = true);
          await spin(() => done);
          expect(done, isTrue);
        }
      });
    }
    test('real libmpv $name opens and renders 10s', () async {
      expect(File(dll).existsSync(), isTrue);
      expect(File(source).existsSync(), isTrue);
      final worker = LibmpvThumbnailFrameDecoder(libmpvPath: dll);
      addTearDown(worker.dispose);
      expect(await worker.open(source), isTrue, reason: worker.lastError);
      await Future<void>.delayed(const Duration(seconds: 5));
      final frame = await worker.decodeFrameAt(
        const Duration(seconds: 10),
        width: 168,
        height: 94,
      );
      expect(frame, isNotNull, reason: worker.lastError);
      expect(frame!, hasLength(168 * 94 * 4));
      final red = <int>{};
      for (var i = 0; i < frame.length; i += 4) {
        red.add(frame[i]);
        if (frame[i + 3] != 255) fail('non-opaque pixel');
      }
      expect(red.length, greaterThan(1));
    });
  }
}
