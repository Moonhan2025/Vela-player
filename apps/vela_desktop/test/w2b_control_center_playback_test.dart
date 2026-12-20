import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/playback_loading_overlay.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart';

const _episode = MediaItem(
  id: 'sample-episode-1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Sample Show - 01.mkv',
  locator: 'videos/Sample Show - 01.mkv',
);
const _nextEpisode = MediaItem(
  id: 'sample-episode-2',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Sample Show - 02.mkv',
  locator: 'videos/Sample Show - 02.mkv',
);
const _otherSeries = MediaItem(
  id: 'another-episode',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Another Show - 01.mkv',
  locator: 'videos/Another Show - 01.mkv',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('settings migrate legacy auto-next and persist preferences with 200 LRU entries', () async {
    final dir = await Directory.systemTemp.createTemp('vela-w2b-settings-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'vela_settings.json'));
    await file.writeAsString(
      '{"playback":{"autoNextEpisode":false,"allowSpeedWithEnhancement":true}}',
    );
    final store = AppSettingsStore(stateFilePath: file.path);
    await store.load();
    expect(store.autoNextEpisode, isFalse);
    expect(store.allowSpeedWithEnhancement, isTrue);
    expect(store.playbackPreferences.seekThumbnailPreviewEnabled, isTrue);
    await store.setPlaybackPreferences(store.playbackPreferences.copyWith(
      defaultAspectPreset: VideoAspectPreset.ratio4x3,
      pauseOnMinimize: true,
    ));
    for (var i = 0; i < 200; i++) {
      await store.rememberSeriesTracks('series-$i', audioTrackHint: 'id:2');
    }
    await store.rememberSeriesTracks('series-0', subtitleTrackHint: 'no');
    await store.rememberSeriesTracks('series-200', audioTrackHint: 'id:1');

    final reloaded = AppSettingsStore(stateFilePath: file.path);
    await reloaded.load();
    expect(reloaded.playbackPreferences.defaultAspectPreset, VideoAspectPreset.ratio4x3);
    expect(reloaded.playbackPreferences.pauseOnMinimize, isTrue);
    expect(reloaded.autoNextEpisode, isFalse);
    expect(reloaded.allowSpeedWithEnhancement, isTrue);
    expect(reloaded.seriesTrackMemory, hasLength(200));
    final keys = reloaded.seriesTrackMemory.map((entry) => entry.seriesKey);
    expect(keys.take(2), ['series-200', 'series-0']);
    expect(keys, isNot(contains('series-1')));
    final remembered = reloaded.seriesTrackMemory[1];
    expect(remembered.audioTrackHint, 'id:2');
    expect(remembered.subtitleTrackHint, 'no');
    expect(File('${file.path}.tmp').existsSync(), isFalse);
  });

  test('native track reads use numeric aid or actual track-list selection and drop a stale result', () async {
    const tracks = mk.Tracks(audio: [
      mk.AudioTrack('auto', null, null),
      mk.AudioTrack('1', 'Japanese', 'jpn', isDefault: true),
      mk.AudioTrack('2', 'English', 'eng'),
    ]);
    for (final aid in ['2', 'auto']) {
      final result = await LibmpvPlanBPlayerBackend.readSelectedTracks(
        tracks,
        videoId: 'auto',
        readProperty: (name) async => switch (name) {
          'aid' => aid,
          'current-tracks/audio/id' => '2',
          _ => 'no',
        },
        isCurrent: () => true,
      );
      expect(result!.map((track) => track.id), ['1', '2']);
      expect(result.where((track) => track.isSelected).single.id, '2');
    }

    final delayedAid = Completer<String?>();
    var generation = 1;
    final read = LibmpvPlanBPlayerBackend.readSelectedTracks(
      tracks,
      videoId: 'auto',
      readProperty: (name) => name == 'aid'
          ? delayedAid.future
          : Future.value('no'),
      isCurrent: () => generation == 1,
    );
    generation++;
    delayedAid.complete('1');
    expect(await read, isNull);
  });

  test('R1 applies nvdec before slot switch and restores the latest preference at S0', () async {
    final backend = _PlaybackBackend();
    final quality = _RecordingQuality(backend);
    final controller = _controller(backend, quality: quality);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlaybackPreferences(const PlaybackPreferences(
      hwdecMode: PlanBHwdecMode.d3d11vaCopy,
    ));
    await controller.switchQualitySlot(1);
    expect(quality.hwdecAtSwitch, ['nvdec']);
    expect(controller.hwdecPolicyNotifier.value.forcedByEnhancement, isTrue);
    expect(backend.properties['hwdec'], 'nvdec');
    await controller.setPlaybackPreferences(const PlaybackPreferences(
      hwdecEnabled: false,
    ));
    expect(backend.properties['hwdec'], 'nvdec');
    await controller.switchQualitySlot(0);
    expect(quality.hwdecAtSwitch, ['nvdec', 'nvdec']);
    expect(backend.properties['hwdec'], 'no');
    expect(controller.hwdecPolicyNotifier.value.forcedByEnhancement, isFalse);
  });

  for (final (vendorId, active, expected) in [
    (0x10de, true, 'nvdec'),
    (0x1002, true, 'auto-safe'),
    (0x10de, false, 'auto-safe'),
  ]) {
    test('auto selects $expected for GPU $vendorId with active=$active', () async {
      const channel = MethodChannel('test/vela/gpu_diagnostics');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        return switch (call.method) {
          'getGpuDiagnostics' => [
            {'vendorId': vendorId, 'active': active},
          ],
          'getWid' => 4222,
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final backend = _PlaybackBackend(
        surfaceHost: Win32PlanBSurfaceHost(channel: channel),
      );
      final quality = _RecordingQuality(backend);
      final controller = _controller(backend, quality: quality);
      addTearDown(controller.dispose);

      await controller.initialize();
      expect(backend.properties['hwdec'], expected);
      expect(controller.hwdecPolicyNotifier.value.effectiveMpvHwdec, expected);
      expect(controller.hwdecPolicyNotifier.value.forcedByEnhancement, isFalse);

      await controller.switchQualitySlot(1);
      expect(quality.hwdecAtSwitch, ['nvdec']);
      expect(controller.hwdecPolicyNotifier.value.forcedByEnhancement, isTrue);
      await controller.switchQualitySlot(0);
      expect(backend.properties['hwdec'], expected);
      expect(controller.hwdecPolicyNotifier.value.forcedByEnhancement, isFalse);
      expect(
        backend.hwdecWrites,
        expected == 'nvdec' ? <String>[] : ['nvdec', expected],
      );
    });
  }

  test('waits for nvdec and playback restart before activating enhancement', () async {
    final backend = _PlaybackBackend();
    final quality = _RecordingQuality(backend);
    final controller = _controller(backend, quality: quality);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlaybackPreferences(const PlaybackPreferences(
      hwdecMode: PlanBHwdecMode.d3d11va,
    ));
    await controller.openMediaItem(_episode, showToast: false);

    final waitingForSeek = Completer<void>();
    final seekDone = Completer<String>();
    var decoderReads = 0;
    backend.readProperty = (name) {
      if (name == 'hwdec-current') {
        return ++decoderReads == 1 ? 'd3d11va' : 'nvdec';
      }
      if (name == 'seeking') {
        waitingForSeek.complete();
        return seekDone.future;
      }
      return backend.properties[name];
    };

    final switching = controller.switchQualitySlot(1);
    await waitingForSeek.future.timeout(const Duration(seconds: 2));
    expect(backend.properties['hwdec'], 'nvdec');
    expect(decoderReads, 2);
    expect(quality.hwdecAtSwitch, isEmpty);
    seekDone.complete('no');
    await switching;
    expect(quality.hwdecAtSwitch, ['nvdec']);
    expect(controller.activeSlot, 1);
  });

  test('continues activation when decoder readiness cannot be confirmed', () async {
    final backend = _PlaybackBackend();
    final quality = _RecordingQuality(backend);
    final controller = _controller(backend, quality: quality);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlaybackPreferences(const PlaybackPreferences(
      hwdecEnabled: false,
    ));
    await controller.openMediaItem(_episode, showToast: false);

    final decoder = Completer<String>();
    backend.readProperty = (name) => name == 'hwdec-current'
        ? decoder.future
        : backend.properties[name];
    await controller.switchQualitySlot(1).timeout(const Duration(seconds: 2));
    expect(quality.hwdecAtSwitch, ['nvdec']);
    expect(controller.activeSlot, 1);
    decoder.complete('no');
  });

  test('opening at S0 clears the previous failure and preserves a new one', () async {
    final backend = _PlaybackBackend();
    final quality = AnimeJaNaiQualityEngine(backend: backend);
    final controller = _controller(backend, quality: quality);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    quality.markFilterFailed();
    expect(quality.isFilterFailed, isTrue);

    await controller.openMediaItem(_nextEpisode, showToast: false);
    expect(quality.isFilterFailed, isFalse);

    quality.markFilterFailed();
    var failedAtOpen = true;
    backend.onOpen = () {
      failedAtOpen = quality.isFilterFailed;
      quality.markFilterFailed();
    };
    await controller.openMediaItem(_otherSeries, showToast: false);
    expect(failedAtOpen, isFalse);
    expect(quality.isFilterFailed, isTrue);
  });

  test('opening applies defaults, same-series track memory wins, and minimize pauses', () async {
    final backend = _PlaybackBackend();
    final controller = _controller(backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.setPlaybackPreferences(const PlaybackPreferences(
      defaultAspectPreset: VideoAspectPreset.fillCrop,
      preferredAudioLanguages: ['eng', 'jpn'],
      preferredSubtitleLanguages: ['zh-Hans'],
      autoResumeLastPosition: false,
      pauseOnMinimize: true,
    ));
    backend.tracks = const [
      TrackInfo(id: '1', type: TrackType.audio, title: 'Japanese', language: 'jpn'),
      TrackInfo(id: '2', type: TrackType.audio, title: 'English', language: 'eng', isSelected: true),
      TrackInfo(id: '3', type: TrackType.subtitle, language: 'chs', isSelected: true),
    ];
    await controller.openMediaItem(_episode, showToast: false);
    expect(backend.lastRequest?.startPosition, Duration.zero);
    expect(backend.propertiesAtOpen, containsPair('alang', 'eng,jpn'));
    expect(backend.propertiesAtOpen, containsPair('slang', 'zh-Hans'));
    expect(backend.propertiesAtOpen, containsPair('panscan', '1.0'));
    expect(backend.selected, isEmpty);
    await controller.selectTrack(TrackType.audio, '1');
    await controller.selectTrack(TrackType.subtitle, 'no');
    await controller.setVideoAspectPreset(VideoAspectPreset.stretchFill);
    expect(backend.properties, containsPair('keepaspect', 'no'));
    expect(backend.properties, containsPair('panscan', '0.0'));

    backend.selected.clear();
    backend.tracks = const [
      TrackInfo(id: '1', type: TrackType.audio, title: 'English', language: 'eng', isSelected: true),
      TrackInfo(id: '4', type: TrackType.audio, title: 'Japanese', language: 'jpn'),
      TrackInfo(id: '3', type: TrackType.subtitle, language: 'chs', isSelected: true),
    ];
    await controller.openMediaItem(_nextEpisode, showToast: false);
    expect(backend.selected, [(TrackType.audio, '4'), (TrackType.subtitle, 'no')]);
    expect(backend.propertiesAtOpen, containsPair('keepaspect', 'yes'));
    expect(controller.videoAspectPresetNotifier.value, VideoAspectPreset.fillCrop);

    backend.selected.clear();
    await controller.openMediaItem(_otherSeries, showToast: false);
    expect(backend.selected, isEmpty);
    await controller.minimizeWindow();
    await Future<void>.delayed(Duration.zero);
    expect(backend.pauseCalls, 1);
  });

  testWidgets('narrow control center has frozen navigation, About actions and IME-safe text editing', (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    var closes = 0;
    Uri? opened;
    await tester.pumpWidget(MaterialApp(
      theme: velaDesktopTheme(),
      home: Scaffold(body: ControlCenterOverlay(
        controller: controller,
        enhancementStatus: controller.enhancementStatus,
        onClose: () => closes++,
        onImportRuntime: () async {},
        onRemoveRuntime: () async {},
        onSetEnhancementEnabled: (_) async {},
        onSelectEnhancementPreset: (_) async {},
        onRefreshPreflight: () async {},
        onOpenProjectLink: (uri) async { opened = uri; },
      )),
    ));
    const sections = [
      'playback', 'startup', 'appearance', 'video', 'enhancement', 'audio',
      'subtitles', 'danmaku', 'shortcuts', 'library',
      'updatesAndDiagnostics', 'about',
    ];
    final navY = [
      for (final name in sections)
        tester.getCenter(find.byKey(ValueKey('control-center-nav-$name'))).dy,
    ];
    expect(navY, orderedEquals(navY.toList()..sort()));
    expect(find.byKey(const ValueKey('control-center-playback-pane')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('control-center-nav-audio')));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byKey(const ValueKey('playback-audio-languages')),
      matching: find.byType(TextField),
    );
    await tester.ensureVisible(field);
    await tester.enterText(field, 'eng, jpn');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.ensureVisible(field);
    await tester.pumpAndSettle();
    expect(field.hitTestable(), findsOneWidget);
    await tester.tap(field);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(closes, 0);

    final about = find.byKey(const ValueKey('control-center-nav-about'));
    await tester.ensureVisible(about);
    await tester.tap(about);
    await tester.pump();
    expect(find.text('v$kAppVersion'), findsOneWidget);
    expect(find.byKey(const ValueKey('about-check-updates')), findsNothing);
    final projectCard = find.text('项目');
    final supportCard = find.text('开源与支持');
    expect(tester.getTopLeft(projectCard).dy, lessThan(tester.getTopLeft(supportCard).dy));
    await tester.binding.setSurfaceSize(const Size(900, 600));
    await tester.pump();
    expect(tester.getTopLeft(projectCard).dy, tester.getTopLeft(supportCard).dy);
    await tester.binding.setSurfaceSize(const Size(600, 600));
    await tester.pump();
    final project = find.text('项目主页');
    await tester.ensureVisible(project);
    await tester.tap(project);
    expect(opened?.path, '/Moonhan2025/Vela-player');
    final changelog = find.byKey(const ValueKey('about-show-changelog'));
    await tester.ensureVisible(changelog);
    await tester.tap(changelog);
    await tester.pumpAndSettle();
    expect(find.text('更新日志').hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('changelog-close')));
    await tester.pumpAndSettle();

    final diagnostics = find.text('运行诊断摘要');
    await tester.ensureVisible(diagnostics);
    await tester.tap(diagnostics);
    await tester.pump();
    expect(find.byKey(const ValueKey('diagnostics-copy-summary')).hitTestable(), findsOneWidget);
    await tester.pumpAndSettle();
    final checkUpdates = find.byKey(const ValueKey('general-check-update'));
    await tester.ensureVisible(checkUpdates);
    await tester.pumpAndSettle();
    expect(checkUpdates.hitTestable(), findsOneWidget);
    expect(find.byKey(const ValueKey('control-center-general-pane')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('loading overlay and app font update live without replacing the shell', (tester) async {
    final backend = _PlaybackBackend()..openGate = Completer<void>();
    final controller = _controller(backend);
    await tester.pumpWidget(VelaDesktopApp(controller: controller));
    final opening = controller.openMediaItem(_episode, showToast: false);
    await tester.pump();
    expect(find.descendant(
      of: find.byType(PlaybackLoadingOverlay),
      matching: find.byType(CircularProgressIndicator),
    ), findsOneWidget);
    expect(find.descendant(
      of: find.byType(PlaybackLoadingOverlay),
      matching: find.text(_episode.displayTitle),
    ), findsNothing);
    backend.openGate!.complete();
    await opening;
    await tester.pump();
    expect(find.descendant(
      of: find.byType(PlaybackLoadingOverlay),
      matching: find.byType(CircularProgressIndicator),
    ), findsNothing);

    final shell = tester.element(find.byType(VelaShellPage));
    const font = AppFontConfig(preset: AppFontPreset.custom, customFamilyName: 'Local UI Sans');
    await controller.setPlaybackPreferences(const PlaybackPreferences(fontConfig: font));
    await tester.pump();
    expect(tester.element(find.byType(VelaShellPage)), same(shell));
    final style = Theme.of(shell).textTheme.bodyMedium!;
    expect(style.fontFamily, font.effectivePrimaryFamily);
    expect(style.fontFamilyFallback, font.fallbackChain);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('default audio is checked, aspect quick-switches, and scrub thumbnails follow while held', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final backend = _PlaybackBackend()..tracks = const [
      TrackInfo(id: '1', type: TrackType.audio, title: 'Japanese', isSelected: true),
      TrackInfo(id: '2', type: TrackType.audio, title: 'English'),
    ];
    final controller = _controller(backend);
    addTearDown(controller.dispose);
    final thumbnails = _RecordingThumbnails();
    await tester.pumpWidget(MaterialApp(
      home: VelaShellPage(
        controller: controller,
        startupArgs: const ['skip'],
        imeGuard: const NoopImeGuard(),
        thumbnailService: thumbnails,
      ),
    ));
    await controller.openMediaItem(_episode, showToast: false);
    await tester.pump(const Duration(milliseconds: 240));
    await tester.tap(find.byKey(const ValueKey<String>('osd-subtitle-pill')));
    await tester.pump(const Duration(milliseconds: 240));
    final checkedAudioRow = find.ancestor(
      of: find.text('Japanese'),
      matching: find.byType(InkWell),
    ).first;
    expect(find.descendant(
      of: checkedAudioRow,
      matching: find.byIcon(Icons.check_circle_rounded),
    ), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 240));
    await tester.tap(find.byTooltip('画面比例'));
    await tester.pump(const Duration(milliseconds: 240));
    await tester.tap(find.text('21:9'));
    await tester.pump(const Duration(milliseconds: 240));
    expect(backend.properties, containsPair('video-aspect-override', '21:9'));

    final bar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
    final drag = await tester.startGesture(bar.centerLeft + const Offset(40, 0));
    await drag.moveBy(const Offset(180, 0));
    await _pumpDecodedPreview(tester);
    final preview = find.byKey(const ValueKey('seekbar-thumbnail-preview-card'));
    expect(preview, findsOneWidget);
    final firstRequest = thumbnails.requests.last;
    final firstLeft = tester.getTopLeft(preview).dx;
    await drag.moveBy(const Offset(260, 0));
    await _pumpDecodedPreview(tester);
    expect(thumbnails.requests.last, greaterThan(firstRequest));
    expect(tester.getTopLeft(preview).dx, greaterThan(firstLeft));

    await controller.setPlaybackPreferences(const PlaybackPreferences(
      seekThumbnailPreviewEnabled: false,
    ));
    await tester.pump();
    final requests = thumbnails.requests.length;
    expect(preview, findsNothing);
    await drag.moveBy(const Offset(180, 0));
    await drag.up();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: bar.center);
    await mouse.moveBy(const Offset(30, 0));
    await _pumpDecodedPreview(tester);
    await mouse.removePointer();
    expect(thumbnails.requests, hasLength(requests));
    expect(preview, findsNothing);
    expect(backend.seekCalls, 1);
    expect(tester.takeException(), isNull);
  });
}

Future<void> _pumpDecodedPreview(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
  await tester.pump();
}

VelaPlayerController _controller(
  _PlaybackBackend backend, {
  QualityProfileEngine? quality,
}) {
  final media = _ResumeProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: quality ?? ControlCenterFakeQualityEngine(),
    mediaProvider: media,
    identityResolver: media,
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

class _ResumeProvider extends ControlCenterFakeMediaProvider {
  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async => MediaOpenRequest(
    uri: item.locator,
    startPosition: const Duration(seconds: 12),
  );
}

class _RecordingQuality extends ControlCenterFakeQualityEngine {
  _RecordingQuality(this.backend);

  final _PlaybackBackend backend;
  final hwdecAtSwitch = <String?>[];

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) {
    hwdecAtSwitch.add(backend.properties['hwdec']);
    return super.switchSlot(slotIndex);
  }
}

class _MinimizingSurface extends ControlCenterFakeSurfaceHost {
  final changes = StreamController<WindowStateSnapshot>.broadcast();

  @override
  Stream<WindowStateSnapshot> get windowStateStream => changes.stream;

  @override
  Future<void> minimizeWindow() async {
    changes.add(currentWindowState.copyWith(isMinimized: true));
  }

  @override
  Future<void> dispose() async {
    await changes.close();
    await super.dispose();
  }
}

class _PlaybackBackend extends LibmpvPlanBPlayerBackend {
  _PlaybackBackend({NativeVideoSurfaceHost? surfaceHost})
    : super(surfaceHost: surfaceHost ?? _MinimizingSurface());

  final _states = StreamController<PlaybackState>.broadcast();
  final properties = <String, String>{};
  final hwdecWrites = <String>[];
  final selected = <(TrackType, String)>[];
  FutureOr<String?> Function(String)? readProperty;
  void Function()? onOpen;
  List<TrackInfo> tracks = const [];
  Map<String, String> propertiesAtOpen = const {};
  MediaOpenRequest? lastRequest;
  Completer<void>? openGate;
  int pauseCalls = 0;
  int seekCalls = 0;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    properties['hwdec'] = config.hwdec;
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    onOpen?.call();
    lastRequest = request;
    propertiesAtOpen = Map.of(properties);
    await openGate?.future;
    _state = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: request.startPosition,
      duration: const Duration(minutes: 5),
      tracks: tracks,
    );
    _states.add(_state);
  }

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    selected.add((type, trackId));
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
    if (name == 'hwdec') hwdecWrites.add(value);
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    final read = readProperty;
    return read == null ? properties[name] : read(name);
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seekCalls++;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    _state = _state.copyWith(status: PlaybackStatus.paused);
    _states.add(_state);
  }

  @override
  Future<void> dispose() async {
    await _states.close();
    await super.dispose();
  }
}

class _RecordingThumbnails implements ThumbnailPreviewService {
  final requests = <Duration>[];

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  }) async {
    requests.add(position);
    return ThumbnailPreviewResult(
      bucketSeconds: position.inSeconds,
      width: 2,
      height: 2,
      rgbaBytes: Uint8List.fromList(List.filled(16, 255)),
    );
  }

  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {}

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {}
}
