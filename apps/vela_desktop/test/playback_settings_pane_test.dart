import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/ui/control_center/playback_settings_pane.dart';

import 'control_center_ui_test.dart' show createControlCenterTestController;

class _SettingsStore extends AppSettingsStore {
  _SettingsStore({required super.stateFilePath});

  final writes = <Future<void>>[];
  bool failOverlayWrite = false;
  bool Function()? overlayCanWrite;

  @override
  Future<void> setAllowOverwolfOverlay(
    bool value, {
    bool Function()? canWrite,
  }) {
    overlayCanWrite = canWrite;
    if (failOverlayWrite) return Future<void>.error(const FileSystemException());
    final write = super.setAllowOverwolfOverlay(value, canWrite: canWrite);
    writes.add(write);
    return write;
  }

  @override
  Future<void> setPlaybackPreferences(PlaybackPreferences value) {
    final write = super.setPlaybackPreferences(value);
    writes.add(write);
    return write;
  }
}

void main() {
  testWidgets('four switches round-trip to disk and preserve other preferences',
      (tester) async {
    final dir = Directory.systemTemp.createTempSync('vela-playback-pane');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/settings.json';
    final store = _SettingsStore(stateFilePath: path);
    final controller = createControlCenterTestController(settingsStore: store);
    addTearDown(controller.dispose);

    final initial = PlaybackPreferences.defaults.copyWith(
      hwdecMode: PlanBHwdecMode.vulkan,
      pauseOnMinimize: true,
      preferredAudioLanguages: ['en'],
      holdBoostRate: 3.0,
      screenshotIncludeSubtitles: false,
    );
    await tester.runAsync(() => controller.setPlaybackPreferences(initial));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlaybackSettingsPane(
      controller: controller,
      detectInstallMode: () async => null,
    ))));

    const labels = [
      '音频设备断开时自动暂停',
      '锁屏或系统休眠时自动暂停',
      '自动连播跳过非正片',
      '截图同时复制到系统剪贴板',
    ];
    const keys = [
      'playback-pause-on-audio-disconnect-switch',
      'playback-pause-on-system-lock-switch',
      'playback-skip-non-main-feature-switch',
      'playback-screenshot-copy-to-clipboard-switch',
    ];
    List<Switch> switches() => [
      for (final key in keys)
        tester.widget<Switch>(
          find.descendant(
            of: find.byKey(ValueKey(key)),
            matching: find.byType(Switch),
          ),
        ),
    ];

    for (final label in labels) {
      expect(find.text(label), findsOneWidget);
    }
    expect(tester.getTopLeft(find.text(labels.last)).dy,
        greaterThan(tester.getTopLeft(find.text('截图包含字幕')).dy));

    for (final expected in [
      initial.copyWith(
        pauseOnAudioDeviceDisconnect: false,
        pauseOnSystemLock: false,
        skipNonMainFeatureOnAutoNext: false,
        screenshotCopyToClipboard: true,
      ),
      initial,
    ]) {
      final toggles = switches();
      expect(toggles.map((toggle) => toggle.value),
          expected == initial ? [false, false, false, true] : [true, true, true, false]);
      final writesBefore = store.writes.length;
      // A burst of callbacks can run before the next build publishes new values.
      await tester.runAsync(() async {
        for (final toggle in toggles) {
          toggle.onChanged!(!toggle.value);
        }
        expect(store.writes.length - writesBefore, 4);
        await Future.wait(store.writes.skip(writesBefore));
        final reloaded = AppSettingsStore(stateFilePath: path);
        await reloaded.load();
        expect(reloaded.playbackPreferences, expected);
      });
      expect(controller.playbackPreferencesNotifier.value, expected);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('Overwolf setting on a narrow video page reflects only saved values',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(380, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('vela-overlay-pane');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/settings.json';
    final store = _SettingsStore(stateFilePath: path);
    final controller = createControlCenterTestController(settingsStore: store);
    addTearDown(controller.dispose);
    await tester.runAsync(store.load);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlaybackSettingsPane(
      controller: controller,
      page: PlaybackPage.video,
      detectInstallMode: () async => null,
    ))));

    final row = find.byKey(const ValueKey('playback-allow-overwolf-overlay-switch'));
    final toggle = find.descendant(of: row, matching: find.byType(Switch));
    final label = find.text('允许 Overwolf 游戏叠加层');
    final description = find.text(
      '部分环境下，Overwolf 叠加层可能导致播放器启动异常。建议保持关闭，仅影响 Vela。下次启动 Vela 时生效。',
    );
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(label, findsOneWidget);
    expect(description, findsOneWidget);
    expect(tester.getRect(description).right, lessThanOrEqualTo(tester.getRect(toggle).left));
    expect(tester.takeException(), isNull);
    expect(tester.widget<Switch>(toggle).value, isFalse);

    for (final enabled in [true, false]) {
      final before = tester.widget<Switch>(toggle);
      await tester.runAsync(() async {
        before.onChanged!(enabled);
        expect(store.overlayCanWrite?.call(), isTrue);
        expect(store.allowOverwolfOverlay.value, !enabled);
        await store.writes.last;
        final reloaded = AppSettingsStore(stateFilePath: path);
        try {
          await reloaded.load();
          expect(reloaded.allowOverwolfOverlay.value, enabled);
        } finally {
          reloaded.dispose();
        }
      });
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, enabled);
      if (enabled) {
        store.failOverlayWrite = true;
        await tester.tap(label);
        await tester.pumpAndSettle();
        expect(controller.activeToast?.title, '未能保存 Overwolf 叠加层设置，请重试');
        expect(store.allowOverwolfOverlay.value, isTrue);
        expect(tester.widget<Switch>(toggle).value, isTrue);
        store.failOverlayWrite = false;
      }
    }
  });
}
