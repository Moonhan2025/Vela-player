import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/diagnostics_drawer.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/settings_drawer.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _item = MediaItem(
  id: 'minor-fix-ep',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Minor Fix EP01.mkv',
  locator: 'C:/videos/Minor Fix EP01.mkv',
);

void main() {
  group('empty-stage slot preview strip', () {
    testWidgets(
      'every slot chip stays fully inside the strip at the drawer-narrowed width',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // A real (empty) conf file makes `toQualityRuntimeConfig()` non-null, so
        // `initialize()` loads the fake engine's five slots into the controller.
        final createdDir = await tester.runAsync<Directory>(() async {
          final created =
              await Directory.systemTemp.createTemp('vela_slot_strip_');
          await File(p.join(created.path, 'animejanai.conf')).writeAsString('');
          return created;
        });
        final dir = createdDir!;
        addTearDown(() => dir.deleteSync(recursive: true));

        final controller = _buildController(
          engine: _MultiSlotQualityEngine(),
          runtimeConfig: VelaRuntimeConfig(
            ajiRuntimeRoot: dir.path.replaceAll('\\', '/'),
            animejanaiConfPath:
                p.join(dir.path, 'animejanai.conf').replaceAll('\\', '/'),
            defaultHwdec: 'nvdec',
            defaultMediaDir: '',
            danmuApiEndpoint: '',
            danmuApiLauncherPath: '',
          ),
        );
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 120));

        expect(find.byType(EmptyStageHome), findsOneWidget);
        expect(controller.qualitySlots, hasLength(5));

        // The right-side diagnostics drawer takes 380 logical px away from the
        // stage, which is exactly the width that used to clip the tail chips of
        // the old horizontal `SingleChildScrollView`.
        controller.toggleDiagnosticsDrawer();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(DiagnosticsDrawer), findsOneWidget);
        expect(tester.takeException(), isNull);

        final stripRect = tester.getRect(
          find.byKey(const ValueKey<String>('empty-slot-strip')),
        );
        expect(stripRect.width, lessThan(840));
        for (final slot in controller.qualitySlots) {
          final chipFinder = find.byKey(
            ValueKey<String>('empty-slot-chip-${slot.slotIndex}'),
          );
          expect(chipFinder, findsOneWidget);
          final chipRect = tester.getRect(chipFinder);
          expect(
            chipRect.left,
            greaterThanOrEqualTo(stripRect.left - 0.5),
            reason: 'S${slot.slotIndex} clipped on the left',
          );
          expect(
            chipRect.right,
            lessThanOrEqualTo(stripRect.right + 0.5),
            reason: 'S${slot.slotIndex} clipped on the right',
          );
          expect(
            chipRect.top,
            greaterThanOrEqualTo(stripRect.top - 0.5),
            reason: 'S${slot.slotIndex} clipped on the top',
          );
          expect(
            chipRect.bottom,
            lessThanOrEqualTo(stripRect.bottom + 0.5),
            reason: 'S${slot.slotIndex} clipped on the bottom',
          );
        }
        // No RenderFlex overflow / unbounded constraint error was reported.
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OSD subtitle menu', () {
    testWidgets(
      'opens with the mpv-active sid checked and 关闭字幕 turns off in one tap',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        // mpv auto-selected subtitle track 2 at load, but the frozen `TrackInfo`
        // snapshot still reports `isSelected: false` for every track.
        backend.seedTracks(
          subtitleTracks: <TrackInfo>[
            const TrackInfo(
              id: '2',
              type: TrackType.subtitle,
              title: '简体中文',
              language: 'zh',
            ),
            const TrackInfo(
              id: '3',
              type: TrackType.subtitle,
              title: 'English',
              language: 'en',
            ),
          ],
          sid: '2',
        );

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 120));
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // The speed pill is the only '1.0x' label while the popover is closed.
        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('关闭字幕'), findsOneWidget);

        expect(_checked(tester, 'osd-subtitle-track-2'), isTrue);
        expect(_checked(tester, 'osd-subtitle-track-3'), isFalse);
        expect(_checked(tester, 'osd-subtitle-off'), isFalse);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('osd-subtitle-off')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('osd-subtitle-off')),
        );
        await tester.pump();

        // One tap reaches the backend and moves the check mark right away.
        expect(backend.selectedTracks, <String>['subtitle:no']);
        expect(_checked(tester, 'osd-subtitle-off'), isTrue);
        expect(_checked(tester, 'osd-subtitle-track-2'), isFalse);
        expect(_checked(tester, 'osd-subtitle-track-3'), isFalse);
      },
    );

    testWidgets(
      'no/empty/0 sid echoes 关闭字幕 as the checked entry',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        for (final sid in <String>['no', '', '0']) {
          final backend = _FakePlayerBackend();
          final controller = _buildController(backend: backend);
          addTearDown(controller.dispose);
          await tester.runAsync(() => controller.initialize());
          backend.seedTracks(
            subtitleTracks: <TrackInfo>[
              const TrackInfo(
                id: '2',
                type: TrackType.subtitle,
                title: '简体中文',
                language: 'zh',
              ),
            ],
            sid: sid,
          );

          await tester.pumpWidget(VelaDesktopApp(controller: controller));
          await tester.pump(const Duration(milliseconds: 120));
          await controller.openMediaItem(_item, showToast: false);
          await tester.pump(const Duration(milliseconds: 120));

          await tester.tap(find.text('1.0x'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));

          expect(
            _checked(tester, 'osd-subtitle-off'),
            isTrue,
            reason: "sid '$sid' must echo 关闭字幕 as checked",
          );
          expect(
            _checked(tester, 'osd-subtitle-track-2'),
            isFalse,
            reason: "sid '$sid' must not check any subtitle track",
          );

          // Tear the tree down before the next iteration so the popover state
          // never leaks between sid scenarios.
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'a slow sid read never overwrites a pick made after a quick switch',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        List<TrackInfo> tracks() => <TrackInfo>[
              const TrackInfo(
                id: '2',
                type: TrackType.subtitle,
                title: '简体中文',
                language: 'zh',
              ),
              const TrackInfo(
                id: '3',
                type: TrackType.subtitle,
                title: 'English',
                language: 'en',
              ),
            ];
        backend.seedTracks(subtitleTracks: tracks(), sid: '2');

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 120));
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // Freeze the popover's opening `sid` read so it resolves only after the
        // user's next pick.
        final gate = Completer<String?>();
        backend.sidReadGate = gate;

        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('关闭字幕'), findsOneWidget);

        // Quick episode switch while the read is still in flight: the next
        // episode ships a fresh, still all-false track snapshot.
        backend.seedTracks(subtitleTracks: tracks(), sid: '3');
        await tester.pump();

        // The user immediately picks the new episode's English track.
        final english =
            find.byKey(const ValueKey<String>('osd-subtitle-track-3'));
        await tester.ensureVisible(english);
        await tester.tap(english);
        await tester.pump();
        expect(_checked(tester, 'osd-subtitle-track-3'), isTrue);

        // The stale read from before the switch finally lands.
        gate.complete('2');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        expect(
          _checked(tester, 'osd-subtitle-track-3'),
          isTrue,
          reason: 'the optimistic pick must beat the stale sid write-back',
        );
        expect(_checked(tester, 'osd-subtitle-track-2'), isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'closing the tracks popover drops the in-flight sid write-back',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        backend.seedTracks(
          subtitleTracks: <TrackInfo>[
            const TrackInfo(
              id: '2',
              type: TrackType.subtitle,
              title: '简体中文',
              language: 'zh',
            ),
          ],
          sid: '2',
        );

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 120));
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        final gate = Completer<String?>();
        backend.sidReadGate = gate;

        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('音轨'), findsOneWidget);

        // Close the card (outside click) before the sid read resolves.
        await tester.tapAt(const Offset(640, 200));
        await _settlePopover(tester);
        expect(find.text('音轨'), findsNothing);

        // The late resolution must be dropped and must never write through a
        // disposed State.
        gate.complete('2');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));
        expect(tester.takeException(), isNull);

        // Reopening performs a fresh read and reflects the active track again.
        backend.sidReadGate = null;
        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(_checked(tester, 'osd-subtitle-track-2'), isTrue);
        expect(_checked(tester, 'osd-subtitle-off'), isFalse);
      },
    );
  });

  group('OSD popover dismissal (S-01)', () {
    testWidgets(
      'clicking the stage dismisses the popover and never toggles playback',
      (WidgetTester tester) async {
        final harness = await _pumpPlaybackShell(tester);
        await _openQualityPopover(tester);

        await tester.tapAt(const Offset(640, 200));
        await _settlePopover(tester);

        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('osd-popover-scrim')),
          findsNothing,
        );
        expect(
          harness.backend.playPauseToggles,
          0,
          reason: 'the dismissal click must not reach the stage gesture',
        );
      },
    );

    testWidgets(
      'clicking the empty title strip dismisses the popover',
      (WidgetTester tester) async {
        final harness = await _pumpPlaybackShell(tester);
        await _openQualityPopover(tester);

        // Title strip is above the stage; the popover scrim cannot cover it.
        await tester.tapAt(const Offset(420, 24));
        // Single tap resolves only after the double-tap window (maximize).
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 240));

        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);

        // Title-bar window gestures keep working after the added tap handler.
        await tester.drag(
          find.byType(CustomTitleBar),
          const Offset(40, 0),
        );
        await tester.pump();
        expect(harness.surfaceHost.dragStarts, 1);

        await tester.tapAt(const Offset(420, 24));
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(const Offset(420, 24));
        await tester.pump(const Duration(milliseconds: 350));
        expect(harness.surfaceHost.maximizeToggles, 1);
      },
    );

    testWidgets(
      'Escape closes the popover without touching playback',
      (WidgetTester tester) async {
        final harness = await _pumpPlaybackShell(tester);
        await _openQualityPopover(tester);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settlePopover(tester);

        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
        expect(
          harness.backend.playPauseToggles,
          0,
          reason: 'Escape must never fall through to the Space/K handler',
        );
      },
    );

    testWidgets(
      'trigger pill still toggles and a second trigger switches in one tap',
      (WidgetTester tester) async {
        await _pumpPlaybackShell(tester);

        await _openQualityPopover(tester);
        await tester.tap(find.text('原画直通'));
        await _settlePopover(tester);
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);

        await _openQualityPopover(tester);
        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
        expect(find.text('倍速'), findsOneWidget);
        expect(find.text('音轨'), findsOneWidget);
      },
    );

    testWidgets(
      'opening the episode queue or the settings drawer dismisses the popover',
      (WidgetTester tester) async {
        await _pumpPlaybackShell(tester);

        await _openQualityPopover(tester);
        await tester.tap(
          find.byKey(const ValueKey<String>('osd-episode-queue')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.byType(EpisodeQueueDrawer), findsOneWidget);
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);

        // Drawer priority: its autofocus scope owns the first Escape.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.byType(EpisodeQueueDrawer), findsNothing);

        await _openQualityPopover(tester);
        await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.byType(SettingsDrawer), findsOneWidget);
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
      },
    );

    testWidgets(
      'Escape order: popover, then the i/T stats panel, then fullscreen',
      (WidgetTester tester) async {
        final harness = await _pumpPlaybackShell(tester);

        MediaStatsOverlayMode statsMode() => tester
            .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
            .mode;

        await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
        await tester.pump();
        expect(statsMode(), MediaStatsOverlayMode.temporary);

        await _openQualityPopover(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settlePopover(tester);
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
        expect(
          statsMode(),
          MediaStatsOverlayMode.temporary,
          reason: 'the popover must win the first Escape',
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(statsMode(), MediaStatsOverlayMode.hidden);

        await harness.controller.toggleFullscreen();
        await tester.pump();
        expect(harness.controller.windowState.isFullscreen, isTrue);

        await _openQualityPopover(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await _settlePopover(tester);
        expect(find.text('AnimeJaNai 画质与补帧'), findsNothing);
        expect(harness.controller.windowState.isFullscreen, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(
          harness.controller.windowState.isFullscreen,
          isFalse,
          reason: 'the second Escape keeps the original fullscreen exit',
        );
      },
    );

    testWidgets(
      'Escape closes an open card before the focused capsule consumes it',
      (WidgetTester tester) async {
        await _pumpPlaybackShell(tester);

        await tester.enterText(find.byType(TextField), '测试弹幕');
        await tester.pump();
        final capsuleFocus = tester
            .widget<TextField>(find.byType(TextField))
            .focusNode!;
        expect(capsuleFocus.hasFocus, isTrue);

        // Hovering the speaker does not blur a focused capsule, so the volume
        // card and the input focus genuinely coexist.
        final mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(
          tester.getCenter(find.byIcon(Icons.volume_up_rounded)),
        );
        await tester.pump(const Duration(milliseconds: 60));
        expect(find.byType(Slider), findsOneWidget);
        expect(capsuleFocus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byType(Slider), findsNothing);
        expect(
          capsuleFocus.hasFocus,
          isTrue,
          reason: 'the first Escape must only close the card',
        );

        // The original input-focus Escape behavior is untouched once no card
        // is open.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(capsuleFocus.hasFocus, isFalse);
      },
    );

    testWidgets(
      'volume card keeps hover open / 250ms close, and closes on Escape or '
      'an outside click',
      (WidgetTester tester) async {
        final harness = await _pumpPlaybackShell(tester);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        final volumeIcon = find.byIcon(Icons.volume_up_rounded);
        expect(volumeIcon, findsOneWidget);

        await mouse.moveTo(tester.getCenter(volumeIcon));
        await tester.pump(const Duration(milliseconds: 60));
        expect(find.byType(Slider), findsOneWidget);

        // Leaving both the speaker and the card keeps the 250ms grace.
        await mouse.moveTo(const Offset(640, 200));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(Slider), findsOneWidget);
        // 250ms close timer + the 180ms AnimatedSwitcher fade-out.
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byType(Slider), findsNothing);

        // Hover re-opens, Escape closes the card without playback changes.
        await mouse.moveTo(tester.getCenter(volumeIcon));
        await tester.pump(const Duration(milliseconds: 60));
        expect(find.byType(Slider), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byType(Slider), findsNothing);
        expect(harness.backend.playPauseToggles, 0);

        // Hover re-opens again, an outside click closes it as well.
        await mouse.moveTo(const Offset(640, 200));
        await tester.pump(const Duration(milliseconds: 300));
        await mouse.moveTo(tester.getCenter(volumeIcon));
        await tester.pump(const Duration(milliseconds: 60));
        expect(find.byType(Slider), findsOneWidget);

        await tester.tapAt(const Offset(640, 200));
        await _settlePopover(tester);
        expect(find.byType(Slider), findsNothing);
        expect(harness.backend.playPauseToggles, 0);
      },
    );
  });
}

/// Pumps the real shell with a playing fake episode and returns the fakes the
/// dismissal tests need to observe side effects.
Future<
    ({
      _FakePlayerBackend backend,
      _FakeSurfaceHost surfaceHost,
      VelaPlayerController controller,
    })> _pumpPlaybackShell(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));

  final backend = _FakePlayerBackend();
  final controller = _buildController(backend: backend);
  addTearDown(controller.dispose);
  await tester.runAsync(() => controller.initialize());
  await tester.pumpWidget(VelaDesktopApp(controller: controller));
  await tester.pump(const Duration(milliseconds: 120));
  await controller.openMediaItem(_item, showToast: false);
  await tester.pump(const Duration(milliseconds: 120));
  return (
    backend: backend,
    surfaceHost: backend.surfaceHost as _FakeSurfaceHost,
    controller: controller,
  );
}

Future<void> _openQualityPopover(WidgetTester tester) async {
  await tester.tap(find.text('原画直通'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  expect(find.text('AnimeJaNai 画质与补帧'), findsOneWidget);
  expect(
    find.byKey(const ValueKey<String>('osd-popover-scrim')),
    findsOneWidget,
  );
}

/// Taps are followed by the 180ms AnimatedSwitcher fade-out.
Future<void> _settlePopover(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 240));
}

/// Reads the check state of a track tile by its stable key.
bool _checked(WidgetTester tester, String key) {
  final icon = tester.widget<Icon>(
    find.descendant(
      of: find.byKey(ValueKey<String>(key)),
      matching: find.byType(Icon),
    ),
  );
  return icon.icon == Icons.check_circle_rounded;
}

VelaPlayerController _buildController({
  _FakePlayerBackend? backend,
  _FakeQualityEngine? engine,
  VelaRuntimeConfig runtimeConfig = _runtimeConfig,
}) {
  final media = _FakeMediaSourceProvider();
  return VelaPlayerController(
    runtimeConfig: runtimeConfig,
    playerBackend: backend ?? _FakePlayerBackend(),
    qualityEngine: engine ?? _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  /// Window-gesture counters used by the S-01 title-bar regression test.
  int dragStarts = 0;
  int maximizeToggles = 0;

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 4067078;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible && !logicalRect.isEmpty);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async {
    _state = _state.copyWith(isFullscreen: !_state.isFullscreen);
    if (!_controller.isClosed) _controller.add(_state);
    return _state.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {
    dragStarts++;
  }

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async {
    maximizeToggles++;
    return false;
  }

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend() : surfaceHost = _FakeSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  final Map<String, String> properties = <String, String>{};

  /// `selectTrack` calls in `type:id` form, in order.
  final List<String> selectedTracks = <String>[];

  /// Stage clicks / Space reach this; dismissal tests assert it stays 0.
  int playPauseToggles = 0;

  /// When set, `sid` reads stay in flight until the test completes it,
  /// simulating a slow engine round-trip racing a click / popover close.
  Completer<String?>? sidReadGate;

  List<TrackInfo> _allTracks = const <TrackInfo>[];

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  /// Emits a stale track list: mpv already auto-selected [sid], yet every
  /// `TrackInfo.isSelected` stays false — the real-world race this fix covers.
  void seedTracks({
    required List<TrackInfo> subtitleTracks,
    required String sid,
  }) {
    _allTracks = <TrackInfo>[
      const TrackInfo(
        id: '1',
        type: TrackType.audio,
        title: '日语 2.0',
        language: 'ja',
        isSelected: true,
      ),
      ...subtitleTracks,
    ];
    properties['sid'] = sid;
    _state = _state.copyWith(tracks: _allTracks);
    _stateController.add(_state);
  }

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    _telemetryController.add(
      const PlaybackTelemetry(vo: 'gpu-next', currentVo: 'gpu-next'),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
      position: const Duration(seconds: 12),
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {
    _state = _state.copyWith(status: PlaybackStatus.playing);
    _stateController.add(_state);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {
    playPauseToggles++;
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    selectedTracks.add('${type.name}:$trackId');
    if (type != TrackType.subtitle) return;
    // Mirrors mpv: selecting a subtitle track immediately updates `sid`.
    properties['sid'] = trackId;
    _state = _state.copyWith(
      tracks: <TrackInfo>[
        for (final track in _allTracks)
          if (track.type == TrackType.subtitle)
            TrackInfo(
              id: track.id,
              type: track.type,
              title: track.title,
              language: track.language,
              codec: track.codec,
              isDefault: track.isDefault,
              isSelected: track.id == trackId,
            )
          else
            track,
      ],
    );
    _stateController.add(_state);
  }

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    final gate = sidReadGate;
    if (name == 'sid' && gate != null) return gate.future;
    return properties[name];
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  int _slot = 0;

  List<QualitySlotSpec> _slots = const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
  ];

  @override
  List<QualitySlotSpec> get availableSlots => _slots;

  @override
  int get activeSlot => _slot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      _slots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 42,
    );
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

/// Five realistic slot names so the strip genuinely needs more than one row
/// once the diagnostics drawer narrows the empty stage.
class _MultiSlotQualityEngine extends _FakeQualityEngine {
  _MultiSlotQualityEngine() {
    _slots = const <QualitySlotSpec>[
      QualitySlotSpec(
        slotIndex: 0,
        name: '直通',
        tier: QualityTier.passthrough,
        backend: QualityBackendKind.passthrough,
      ),
      QualitySlotSpec(
        slotIndex: 1,
        name: '1080p 超分',
        tier: QualityTier.upscaleOnly,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
      ),
      QualitySlotSpec(
        slotIndex: 2,
        name: '4K 超分+RIFE',
        tier: QualityTier.flagship,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
        usesRife: true,
      ),
      QualitySlotSpec(
        slotIndex: 3,
        name: '2K 超分+RIFE',
        tier: QualityTier.flagship,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
        usesRife: true,
      ),
      QualitySlotSpec(
        slotIndex: 4,
        name: '实验 RIFE 补帧',
        tier: QualityTier.custom,
        backend: QualityBackendKind.tensorRt,
        usesRife: true,
        isExperimental: true,
      ),
    ];
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) => const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    return DanmakuSendResult(
      comment: DanmakuComment(
        id: 'self',
        sourceId: 'user_local',
        timestamp: request.timestamp,
        text: request.text,
        mode: request.mode,
        colorArgb: request.colorArgb,
        isSelf: true,
      ),
      persistedLocally: true,
      syncedUpstream: false,
    );
  }

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _FakeMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => false;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}