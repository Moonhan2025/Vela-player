import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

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
      c.setDanmakuAvoidSubtitles(enabled);
      await c.openMediaItem(const MediaItem(
        id: 'dual',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Episode 01',
        locator: 'episode-01.mkv',
      ), showToast: false);
      // Mirror the B17 binding at the controller / canvas boundary.
      final clock = ValueNotifier<int>(0);
      addTearDown(clock.dispose);
      await tester.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(),
          child: ValueListenableBuilder<String?>(
            valueListenable: c.secondarySubtitleTrackIdNotifier,
            builder: (context, secondary, _) => DanmakuCanvasOverlay(
              pipeline: c.danmakuPipeline,
              repaintListenable: clock,
              positionProvider: () => c.interpolatedPosition,
              visible: c.danmakuVisible,
              opacity: c.danmakuOpacity,
              displayAreaFraction: c.danmakuDisplayArea,
              topPadding: 28,
              avoidSubtitles: c.danmakuAvoidSubtitles,
              secondarySubtitleActive: secondary != null,
            ),
          ),
        ),
      ));
      final canvas = find.byType(DanmakuCanvasOverlay);
      final handle = tester.state(canvas) as DanmakuCanvasOverlayDebugHandle;
      expect(tester.widget<DanmakuCanvasOverlay>(canvas).avoidSubtitles, enabled);
      expect(handle.activeTopPadding, 28);
      await c.setSecondarySubtitleTrack('2');
      await tester.pump();
      expect(c.secondarySubtitleTrackIdNotifier.value, '2');
      final height = tester.getSize(canvas).height;
      expect(handle.activeTopPadding, enabled ? height * 0.15 : 28);
      await c.setSecondarySubtitleTrack(null);
      await tester.pump();
      expect(handle.activeTopPadding, 28);
      expect(backend.properties['sid'], '1');
      expect(c.danmakuAvoidSubtitles, enabled);
    });
  }
}
