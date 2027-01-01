import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import '../../control_center_ui_test.dart';

class _DualBackend extends ControlCenterFakePlayerBackend {
  final properties = <String, String>{'sid': '1'};

  @override
  PlaybackState get currentState => super.currentState.copyWith(tracks: const [
    TrackInfo(id: '1', type: TrackType.subtitle, isSelected: true),
    TrackInfo(id: '2', type: TrackType.subtitle, isSelected: false),
  ]);

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }
}

void main() {
  for (final enabled in [false, true]) {
    testWidgets('secondary track toggles top reservation, avoidance=$enabled', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('vela-dual-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final appearance = AppearanceStore(directory: dir);
      final shortcuts = ShortcutCoordinator(directory: dir);
      addTearDown(appearance.dispose);
      addTearDown(shortcuts.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
      });
      final media = ControlCenterFakeMediaProvider();
      final backend = _DualBackend();
      final c = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: media,
        identityResolver: media,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: VelaShellPage(
            controller: c,
            startupArgs: const ['skip'],
            appearanceStore: appearance,
            shortcutCoordinator: shortcuts,
          ),
        ),
      ));
      await tester.pump();
      c.setDanmakuAvoidSubtitles(enabled);
      await c.openMediaItem(const MediaItem(
        id: 'dual',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Episode 01',
        locator: 'episode-01.mkv',
      ), showToast: false);
      await tester.pump();
      final canvas = find.byType(DanmakuCanvasOverlay);
      final handle = tester.state(canvas) as DanmakuCanvasOverlayDebugHandle;
      void expectTracks(String? secondary, double top) {
        final overlay = tester.widget<DanmakuCanvasOverlay>(canvas);
        expect(c.secondarySubtitleTrackIdNotifier.value, secondary);
        expect(overlay.secondarySubtitleActive, secondary != null);
        expect(backend.properties['sid'], '1');
        expect(c.danmakuAvoidSubtitles, enabled);
        expect(overlay.avoidSubtitles, enabled);
        expect(handle.activeTopPadding, top);
      }

      expectTracks(null, 28);
      await c.setSecondarySubtitleTrack('2');
      await tester.pump();
      final height = tester.getSize(canvas).height;
      expect(height, 720);
      expect(handle.activeTopPadding, enabled ? height * 0.15 : 28);
      expectTracks('2', enabled ? 108 : 28);
      await c.setSecondarySubtitleTrack(null);
      await tester.pump();
      expectTracks(null, 28);
    });
  }
}
