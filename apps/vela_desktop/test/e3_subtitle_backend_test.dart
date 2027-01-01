import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart';

void main() {
  late _SubtitleBackend backend;
  late VelaPlayerController controller;
  late AppSettingsStore settings;

  setUp(() async {
    final media = ControlCenterFakeMediaProvider();
    backend = _SubtitleBackend();
    settings = AppSettingsStore(persistToDisk: false);
    controller = VelaPlayerController(
      runtimeConfig: const VelaRuntimeConfig(
        ajiRuntimeRoot: '',
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: '',
        danmuApiLauncherPath: '',
      ),
      enableLocalFontProbe: true,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: settings,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
  });

  test('sibling Fonts gets applied before open and cleared on the next file', () async {
    final root = await Directory.systemTemp.createTemp('vela-e3-fonts-');
    addTearDown(() => root.delete(recursive: true));
    final fonts = await Directory(p.join(root.path, 'first', 'fOnTs'))
        .create(recursive: true);
    await controller.openMediaItem(
      _episode(p.join(fonts.parent.path, 'first.mkv')),
      showToast: false,
    );
    await controller.openMediaItem(
      _episode(p.join(root.path, 'second', 'second.mkv')),
      showToast: false,
    );

    expect(backend.propertiesAtOpen, hasLength(2));
    expect(backend.propertiesAtOpen.first['sub-fonts-dir'],
        fonts.path.replaceAll('\\', '/'));
    expect(backend.propertiesAtOpen.last['sub-fonts-dir'], '');
  });

  test('secondary subtitles reject the primary track and reset on reopen', () async {
    await controller.openMediaItem(_episode('first.mkv'), showToast: false);
    await controller.setSecondarySubtitleTrack('1');
    expect(backend.properties['secondary-sid'], 'no');
    await controller.setSecondarySubtitleTrack('2');
    expect(controller.secondarySubtitleTrackIdNotifier.value, '2');
    await controller.selectTrack(TrackType.subtitle, '2');
    expect(backend.properties['secondary-sid'], 'no');
    await controller.setSecondarySubtitleTrack('1');
    expect(controller.secondarySubtitleTrackIdNotifier.value, '1');
    await controller.openMediaItem(_episode('second.mkv'), showToast: false);
    expect(backend.propertiesAtOpen.last['secondary-sid'], 'no');
    expect(controller.secondarySubtitleTrackIdNotifier.value, isNull);
  });

  test('subtitle presentation clamps, persists and is reasserted before open', () async {
    await Future.wait<void>([
      controller.setSubtitleScale(3.0),
      controller.setSubtitleVerticalPos(-1),
      controller.setAutoLoadSiblingFonts(false),
    ]);
    expect(settings.playbackPreferences.subtitlePresentation,
        const SubtitlePresentationConfig(
          scale: 2.0, verticalPos: 0, autoLoadSiblingFonts: false,
        ));
    await controller.openMediaItem(_episode('first.mkv'), showToast: false);
    expect(backend.propertiesAtOpen.last, containsPair('sub-scale', '2.0'));
    expect(backend.propertiesAtOpen.last, containsPair('sub-pos', '0'));
  });

  test('automatic primary selection clears a matching secondary', () async {
    await controller.openMediaItem(_episode('first.mkv'), showToast: false);
    await controller.setSecondarySubtitleTrack('2');

    await controller.selectTrack(TrackType.subtitle, 'auto');

    expect(backend.properties['sid'], '2');
    expect(backend.properties['secondary-sid'], 'no');
    expect(controller.secondarySubtitleTrackIdNotifier.value, isNull);
  });
}

MediaItem _episode(String path) => MediaItem(
  id: path,
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Episode',
  locator: path,
);

class _SubtitleBackend extends ControlCenterFakePlayerBackend {
  final properties = <String, String>{'sid': '1'};
  final propertiesAtOpen = <Map<String, String>>[];

  @override
  PlaybackState get currentState => super.currentState.copyWith(tracks: [
    TrackInfo(id: '1', type: TrackType.subtitle, isSelected: properties['sid'] == '1'),
    TrackInfo(id: '2', type: TrackType.subtitle, isSelected: properties['sid'] == '2'),
  ]);

  @override
  Future<void> open(MediaOpenRequest request) async {
    propertiesAtOpen.add(Map.of(properties));
    await super.open(request);
  }

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    if (type == TrackType.subtitle) {
      properties['sid'] = trackId == 'auto' ? '2' : trackId;
    }
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }
}
