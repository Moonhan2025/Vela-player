// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/control_center/playback_settings_pane.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

import 'control_center_ui_test.dart' show
    createControlCenterTestController, kTestRuntimeConfig,
    ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
    ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine;

void main() {
  testWidgets('subtitle controls and reset fit a 600 px window', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: PlaybackOsdOverlay(
        controller: controller,
        visible: true,
        danmakuFocusNode: focus,
        onUserInteraction: () {},
        onLockAutoHideChanged: (_) {},
      )),
    ));
    await tester.tap(find.byKey(const ValueKey<String>('osd-subtitle-pill')));
    await tester.pumpAndSettle();
    await tester.binding.setSurfaceSize(const Size(600, 600));
    await tester.pumpAndSettle();
    expect(find.text('副字幕'), findsOneWidget);
    final scale = find.byKey(const ValueKey('osd-subtitle-scale'));
    final position = find.byKey(const ValueKey('osd-subtitle-position'));
    expect(tester.widget<Slider>(scale).min, 0.5);
    expect(tester.widget<Slider>(scale).max, 2);
    expect(tester.widget<Slider>(position).min, 0);
    expect(tester.widget<Slider>(position).max, 150);
    tester.widget<Slider>(scale).onChangeEnd!(1.5);
    tester.widget<Slider>(position).onChangeEnd!(45);
    await tester.pumpAndSettle();
    final reset = find.text('复位字幕样式');
    await tester.ensureVisible(reset);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    final config = controller.playbackPreferencesNotifier.value.subtitlePresentation;
    expect(config.scale, 1);
    expect(config.verticalPos, 100);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sibling fonts default on and can be disabled', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: PlaybackSettingsPane(controller: controller)),
    ));
    final toggle = find.byKey(const ValueKey('playback-sibling-fonts'));
    expect(
      tester
          .widget<Switch>(
            find.descendant(of: toggle, matching: find.byType(Switch)),
          )
          .value,
      isTrue,
    );
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(controller.playbackPreferencesNotifier.value.subtitlePresentation.autoLoadSiblingFonts, isFalse);
  });

  testWidgets('secondary track menu follows the controller and can turn off', (tester) async {
    final backend = _TrackBackend();
    final media = ControlCenterFakeMediaProvider();
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await controller.initialize();
    await controller.openMediaItem(const MediaItem(
      id: 'example',
      providerId: 'fake',
      kind: MediaSourceKind.localFile,
      displayTitle: 'Example',
      locator: 'example.mkv',
    ), showToast: false);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlaybackOsdOverlay(
      controller: controller,
      visible: true,
      danmakuFocusNode: focus,
      onUserInteraction: () {},
      onLockAutoHideChanged: (_) {},
    ))));
    await tester.tap(find.byKey(const ValueKey<String>('osd-subtitle-pill')));
    await tester.pumpAndSettle();

    final menu = find.byKey(const ValueKey('osd-secondary-subtitle'));
    expect(tester.widget<DropdownButton<String>>(menu).items!.map((item) => item.value),
        ['', '2']);
    await controller.setSecondarySubtitleTrack('2');
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<String>>(menu).value, '2');
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭').last);
    await tester.pumpAndSettle();
    expect(backend.properties['secondary-sid'], 'no');
    expect(controller.secondarySubtitleTrackIdNotifier.value, isNull);
    expect(tester.widget<DropdownButton<String>>(menu).value, '');
  });

  testWidgets('home shows the approved subtitle', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(VelaDesktopApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.descendant(
      of: find.byType(EmptyStageHome),
      matching: find.text('拖放本地番剧、字幕或弹幕开始播放'),
    ), findsOneWidget);
  });
}

class _TrackBackend extends ControlCenterFakePlayerBackend {
  final properties = <String, String>{'sid': '1'};
  static const _tracks = [
    TrackInfo(id: '1', type: TrackType.subtitle, title: '主轨', isSelected: true),
    TrackInfo(id: '2', type: TrackType.subtitle, title: '副轨'),
  ];

  @override
  PlaybackState get currentState => super.currentState.copyWith(tracks: _tracks);

  @override
  Stream<PlaybackState> get stateStream =>
      super.stateStream.map((state) => state.copyWith(tracks: _tracks));

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }
}
