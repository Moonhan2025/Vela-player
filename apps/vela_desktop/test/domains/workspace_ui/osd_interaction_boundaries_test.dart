import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/danmaku_inline_action_bar.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import '../../shell_osd_v091_wiring_test.dart' show thumbnailShellApp;

const _item = MediaItem(
  id: 'episode', providerId: 'fake', kind: MediaSourceKind.localFile,
  displayTitle: 'Episode 01', locator: 'episode-01.mkv',
);

// Keep the text-only preview path independent of any native decoder.
class _NoImages implements ThumbnailPreviewService {
  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(Duration position, {
    bool exact = true, int? bucketStepSeconds, bool immediate = false,
  }) async => null;
  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {}
  @override
  void cancelPending() {}
  @override
  Future<void> dispose() async {}
}

class _Player extends VelaPlayerController {
  _Player(MultiSourceTestBackend backend, ControlCenterFakeMediaProvider source)
      : super(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: source,
          identityResolver: source,
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
        );

  final seeks = <Duration>[];
  final picks = <(TrackType, String)>[];
  final occlusion = <(bool, int)>[];
  final played = <int>[];
  int pauseToggles = 0;
  int fullscreenToggles = 0;
  String audio = '1';

  @override
  Future<void> toggleFullscreen() {
    fullscreenToggles++;
    return super.toggleFullscreen();
  }

  @override
  Future<void> togglePlayPause() async {
    pauseToggles++;
  }

  @override
  Future<void> seekTo(Duration pos, {bool exact = false}) {
    seeks.add(pos);
    return super.seekTo(pos, exact: exact);
  }

  @override
  PlaybackState get playbackState => super.playbackState.copyWith(tracks: [
    for (final id in ['1', '2'])
      TrackInfo(id: id, type: TrackType.audio, isSelected: id == audio),
    const TrackInfo(id: '3', type: TrackType.subtitle),
  ]);

  @override
  Future<String?> readSubtitleSelection() async => 'no';

  @override
  Future<void> selectTrack(TrackType type, String id) async {
    picks.add((type, id));
    if (type == TrackType.audio) audio = id;
    notifyListeners();
  }

  @override
  Future<void> setOsdSubtitleOcclusion({
    required bool visible, required int occludedHeightPx,
  }) async {
    occlusion.add((visible, occludedHeightPx));
  }

  @override
  PlaybackQueue localQueueSnapshot() => PlaybackQueue(
    entries: const [
      PlaybackQueueEntry(item: _item, localPath: 'episode-01.mkv'),
      PlaybackQueueEntry(
        item: MediaItem(
          id: 'second', providerId: 'fake', kind: MediaSourceKind.localFile,
          displayTitle: 'Episode 02', locator: 'episode-02.mkv',
        ),
        localPath: 'episode-02.mkv',
      ),
    ],
    currentIndex: 0,
  );

  @override
  Future<void> playLocalQueueIndex(int index) async => played.add(index);
}

Finder _key(String value) => find.byKey(ValueKey(value));
Finder _inside(String key, Finder target) =>
    find.descendant(of: _key(key), matching: target);

Future<TestGesture> _mouse(WidgetTester t) async {
  final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: const Offset(22, 50));
  addTearDown(mouse.removePointer);
  return mouse;
}

Future<void> _transition(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 240));
  await t.pump();
}

Future<_Player> _mount(WidgetTester t, {bool narrow = false}) async {
  await t.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final backend = MultiSourceTestBackend()
    ..chaptersJson = '[{"time":282,"title":"Opening"},{"time":372,"title":"Main"}]';
  final player = _Player(backend, ControlCenterFakeMediaProvider());
  addTearDown(player.dispose);
  final dir = Directory.systemTemp.createTempSync('osd-boundary-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final shortcuts = ShortcutCoordinator(directory: dir);
  addTearDown(shortcuts.dispose);
  final appearance = AppearanceStore(file: File('${dir.path}/appearance.json'));
  addTearDown(appearance.dispose);
  await t.runAsync(() async {
    await shortcuts.load();
    await appearance.load();
  });
  await t.pumpWidget(thumbnailShellApp(VelaShellPage(
    controller: player,
    startupArgs: const ['skip'],
    imeGuard: const NoopImeGuard(),
    shortcutCoordinator: shortcuts,
    appearanceStore: appearance,
    thumbnailService: _NoImages(),
  )));
  await t.pump();
  await player.openMediaItem(_item, showToast: false);
  await _transition(t);
  if (narrow) {
    await t.binding.setSurfaceSize(const Size(600, 420));
    await _transition(t);
  }
  return player;
}

void main() {
  testWidgets('bare or early K never toggles playback, left and right Ctrl+K open once', (t) async {
    final player = await _mount(t);
    final panel = find.byType(CommandPaletteOverlay);
    await t.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pump();
    expect(player.pauseToggles, 0);
    expect(panel, findsNothing);
    for (final ctrl in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlRight]) {
      await t.sendKeyDownEvent(ctrl);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(ctrl);
      await _transition(t);
      expect(panel, findsOneWidget);
      expect(player.pauseToggles, 0);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _transition(t);
      expect(panel, findsNothing);
    }
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await t.pump();
    expect(player.pauseToggles, 1);
  });

  for (final narrow in [false, true]) {
    testWidgets('rail endpoints, bucket 23 and one absolute drag, narrow=$narrow', (t) async {
      final player = await _mount(t, narrow: narrow);
      final mouse = await _mouse(t);
      final rail = t.getRect(_key('osd-seekbar'));
      final stage = t.getRect(find.byType(PlaybackOsdOverlay));
      Offset at(double seconds) => Offset(
        rail.left + rail.width * seconds / 1440, rail.center.dy,
      );
      for (final (seconds, label) in [
        (0.0, '00:00'), (282.0, '04:42'), (1439.99965, '24:00'),
      ]) {
        await mouse.moveTo(at(seconds));
        await t.pump();
        final caption = find.descendant(
          of: _key('osd-seekbar'), matching: find.text(label),
        );
        expect(caption, findsOneWidget);
        final rect = t.getRect(caption);
        expect(rect.left, greaterThanOrEqualTo(stage.left));
        expect(rect.right, lessThanOrEqualTo(stage.right));
        expect(rect.bottom, lessThanOrEqualTo(rail.top));
        if (seconds == 282) {
          expect(find.text('Opening'), findsOneWidget);
          expect(rect.center.dx, closeTo(at(seconds).dx, 1));
        }
      }
      await mouse.moveTo(stage.center);
      await t.pump();
      expect(find.text('24:00'), findsNothing);
      expect(player.seeks, isEmpty);
      await mouse.moveTo(at(30));
      await mouse.down(at(30));
      await mouse.moveTo(at(180));
      await mouse.moveTo(at(282));
      await t.pump();
      expect(find.text('04:42'), findsOneWidget);
      expect(player.seeks, isEmpty);
      await mouse.up();
      await t.pump();
      expect(player.seeks, [const Duration(seconds: 282)]);
      expect(player.pauseToggles, 0);
    });
  }

  testWidgets('track selection follows audio echo, subtitle off and outside dismissal', (t) async {
    final player = await _mount(t);
    await t.tap(_key('osd-subtitle-pill'));
    await _transition(t);
    void check(String key, bool selected) {
      final status = _inside(key, find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.selected == selected,
      ));
      expect(status, findsOneWidget);
      expect(_inside(key, find.byIcon(Icons.check_circle_rounded)),
          selected ? findsOneWidget : findsNothing);
    }

    check('osd-audio-track-1', true);
    check('osd-subtitle-off', true);
    for (final key in ['osd-audio-track-2', 'osd-subtitle-track-3', 'osd-subtitle-off']) {
      await t.ensureVisible(_key(key));
      await t.tap(_key(key));
      await t.pump();
      check(key, true);
    }
    check('osd-audio-track-1', false);
    check('osd-subtitle-track-3', false);
    expect(player.picks, [
      (TrackType.audio, '2'), (TrackType.subtitle, '3'), (TrackType.subtitle, 'no'),
    ]);
    await t.tapAt(const Offset(64, 130));
    await _transition(t);
    expect(_key('popover-tracks'), findsNothing);
    expect(player.pauseToggles, 0);
  });

  for (final fullscreen in [false, true]) {
    testWidgets('Esc leaves Tab navigation before fullscreen, fullscreen=$fullscreen', (t) async {
      final player = await _mount(t);
      final host = player.playerBackend.surfaceHost as ControlCenterFakeSurfaceHost;
      host.emitWindowState(host.currentWindowState.copyWith(isFullscreen: fullscreen));
      await _transition(t);
      final shell = FocusManager.instance.primaryFocus!;
      Future<void> tabToButton() async {
        for (var i = 0; i < 24; i++) {
          await t.sendKeyEvent(LogicalKeyboardKey.tab);
          await t.pump();
          final target = FocusManager.instance.primaryFocus?.context;
          if (target?.findAncestorWidgetOfExactType<PlaybackOsdOverlay>() != null &&
              target?.findAncestorWidgetOfExactType<VelaFocusableButton>() != null) {
            return;
          }
        }
        fail('Tab must reach a player button');
      }
      await tabToButton();
      expect(shell.hasPrimaryFocus, isFalse);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _transition(t);
      expect(FocusManager.instance.primaryFocus, same(shell));
      expect(player.windowState.isFullscreen, fullscreen);
      expect(player.fullscreenToggles, 0);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(player.pauseToggles, 0);
      await tabToButton();
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(shell.hasPrimaryFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.space);
      await t.pump();
      expect(player.pauseToggles, 1);
      expect(player.fullscreenToggles, 0);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(player.fullscreenToggles, fullscreen ? 1 : 0);
    });
  }

  testWidgets('hover preserves editing and Escape dismisses one layer at a time', (t) async {
    final player = await _mount(t);
    final host = player.playerBackend.surfaceHost as ControlCenterFakeSurfaceHost;
    host.emitWindowState(host.currentWindowState.copyWith(isFullscreen: true));
    await _transition(t);
    final full = _inside('osd-fullscreen', find.byType(VelaFocusableButton));
    expect(t.widget<VelaFocusableButton>(full).selected, isTrue);
    final field = _inside('osd-danmaku-capsule-surface', find.byType(TextField));
    await t.enterText(field, 'hello');
    await t.pump();
    final focus = t.widget<TextField>(field).focusNode!;
    final mouse = await _mouse(t);
    await mouse.moveTo(t.getCenter(_key('osd-danmaku-toggle')));
    await t.pump();
    expect(focus.hasFocus, isTrue);
    final speaker = find.byWidgetPredicate(
      (w) => w is VelaFocusableButton && w.label == '静音',
    );
    await mouse.moveTo(t.getCenter(speaker));
    await _transition(t);
    expect(_key('osd-volume-card'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await _transition(t);
    expect(_key('osd-volume-card'), findsNothing);
    expect(focus.hasFocus, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(focus.hasFocus, isFalse);
    expect(player.windowState.isFullscreen, isTrue);
    expect(player.pauseToggles, 0);
  });

  testWidgets('queue Escape restores shell, occlusion and single keyboard activation', (t) async {
    final player = await _mount(t);
    final before = player.occlusion.last;
    expect(before.$1, isTrue);
    expect(before.$2, greaterThan(0));
    final shell = FocusManager.instance.primaryFocus;
    expect(shell, isNotNull);
    await t.tap(_key('osd-episode-queue'));
    await _transition(t);
    expect(player.occlusion.last, (false, 0));
    final current = _inside('queue-entry-0', find.byType(VelaFocusableButton));
    final next = _inside('queue-entry-1', find.byType(VelaFocusableButton));
    expect(t.widget<VelaFocusableButton>(current).selected, isTrue);
    final mouse = await _mouse(t);
    await mouse.moveTo(t.getCenter(next));
    await t.pump();
    expect(t.widget<VelaFocusableButton>(next).selected, isFalse);
    expect(t.widget<VelaFocusableButton>(current).selected, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await _transition(t);
    expect(player.occlusion.last, before);
    expect(FocusManager.instance.primaryFocus, same(shell));
    expect(player.played, isEmpty);
    await t.tap(_key('osd-episode-queue'));
    await _transition(t);
    Focus.of(t.element(_inside('queue-entry-1', find.byType(AnimatedContainer)).first)).requestFocus();
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.space);
    await _transition(t);
    expect(player.played, [1]);
    expect(player.pauseToggles, 0);
  });

  testWidgets('inline hover, drag cancellation and keyboard copy stay independent', (t) async {
    final actions = <String>[];
    await t.pumpWidget(MaterialApp(home: Center(child: DanmakuInlineActionBar(
      timestamp: const Duration(seconds: 282),
      onBlockKeyword: () => actions.add('block'),
      onBlockSimilar: () => actions.add('similar'),
      onCopy: () => actions.add('copy'),
    ))));
    final mouse = await _mouse(t);
    final copy = _key('danmaku-inline-copy');
    final center = t.getCenter(copy);
    final initial = FocusManager.instance.primaryFocus;
    await mouse.moveTo(center);
    await t.pump();
    expect(FocusManager.instance.primaryFocus, same(initial));
    await mouse.down(center);
    await mouse.moveTo(const Offset(30, 30));
    await mouse.up();
    await t.pump();
    expect(actions, isEmpty);
    Focus.of(t.element(_inside('danmaku-inline-copy', find.byIcon(Icons.content_copy_rounded)))).requestFocus();
    await t.pump();
    expect(t.getCenter(copy), center);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(actions, isEmpty);
    await t.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.enter);
    expect(actions, ['copy']);
  });
}
