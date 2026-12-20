import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';
import 'package:vela_desktop/src/quality/enhancement_runtime_inspector.dart';
import 'package:vela_desktop/src/ui/playback_loading_overlay.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory scratch;
  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('vela_w1a_');
  });
  tearDown(() => scratch.delete(recursive: true));

  test('opening is immediate and stale identity cannot replace a newer item', () async {
    final media = _GatedIdentity();
    final backend = _RecordingBackend();
    final controller = _makeController(backend, media, media);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 900, 600), 1);

    var controllerChanges = 0;
    controller.addListener(() => controllerChanges++);
    final first = controller.openMediaItem(_item('First'));
    expect(controller.openingMediaNotifier.value.isOpening, isTrue);
    expect(controller.openingMediaNotifier.value.displayTitle, 'First');
    expect(controllerChanges, 0);
    await backend.firstOpen.future;
    expect(backend.hostVisibleOnOpen, [true]);

    final firstReady = Completer<void>();
    controller.openingMediaNotifier.addListener(() {
      if (!controller.openingMediaNotifier.value.isOpening && !firstReady.isCompleted) {
        firstReady.complete();
      }
    });
    backend.finishFirst.complete();
    await firstReady.future;
    final second = controller.openMediaItem(_item('Second'));
    expect(controller.openingMediaNotifier.value.displayTitle, 'Second');
    await second;
    expect(controller.openingMediaNotifier.value.isOpening, isFalse);
    expect(controller.currentIdentity?.episodeKey, 'Second');

    media.firstIdentity.complete(_identity('First'));
    await first;
    expect(controller.currentIdentity?.episodeKey, 'Second');
    expect(backend.requestUris, ['First.mkv', 'Second.mkv']);
  });

  test('cancel clears the loading state before an in-flight open settles', () async {
    final media = ControlCenterFakeMediaProvider();
    final backend = _RecordingBackend();
    final controller = _makeController(backend, media, media);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 900, 600), 1);
    final pending = controller.openMediaItem(_item('First'));
    await backend.firstOpen.future;
    final close = controller.closeCurrentMedia();
    expect(controller.openingMediaNotifier.value.isOpening, isFalse);
    backend.finishFirst.complete();
    await Future.wait([pending, close]);
    expect(controller.mediaVisible, isFalse);
    expect(backend.host.visible, isFalse);
  });

  test('an open failure restores the hidden host and dismisses loading', () async {
    final media = ControlCenterFakeMediaProvider();
    final backend = _RecordingBackend();
    final controller = _makeController(backend, media, media);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 900, 600), 1);
    final pending = controller.openMediaItem(_item('First'));
    await backend.firstOpen.future;
    backend.finishFirst.completeError(StateError('open failed'));
    await pending;
    expect(controller.openingMediaNotifier.value.isOpening, isFalse);
    expect(controller.mediaVisible, isFalse);
    expect(backend.host.visible, isFalse);
  });

  test('desktop local identity hashes exactly the first 16 MiB', () async {
    final bytes = Uint8List(LocalFileMediaSourceProvider.partialHashByteLimit);
    bytes[0] = 17;
    bytes[bytes.length - 1] = 211;
    final file = File(p.join(scratch.path, 'Show EP02.mkv'));
    await file.writeAsBytes(bytes);
    await file.writeAsBytes([19, 29], mode: FileMode.append);
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final media = LocalFileMediaSourceProvider(historyStore: history);
    final controller = _makeController(ControlCenterFakePlayerBackend(), media, media);
    addTearDown(controller.dispose);

    await controller.handleDroppedPaths([file.path]);
    final expected = md5.convert(bytes).toString();
    expect(controller.currentIdentity?.partialFileHash16Mb, expected);
    expect(controller.currentIdentity?.episodeKey, 'md5-$expected');
    expect(controller.currentIdentity?.episodeIndex, 2);
    final empty = await File(p.join(scratch.path, 'empty.mkv')).create();
    expect(await LocalFileMediaSourceProvider.computePartial16MbMd5(empty.path), isNull);
  });

  test('runtime inspection returns nested scan results and parsed conf slots', () async {
    final aj = p.join(scratch.path, 'animejanai');
    final conf = File(p.join(aj, 'animejanai.conf'));
    final rife = File(p.join(aj, 'rife', 'rife_v4.26.onnx'));
    const contents = '[slot_1]\nname=RIFE\nchain_1_rife=yes\n';
    for (final path in [
      p.join(aj, 'inference', 'aji.dll'),
      p.join(aj, 'runtime', 'packs', 'trt-runtime', '1', 'nvinfer_11.dll'),
      p.join(aj, 'onnx', 'nested', 'model.ONNX'),
      rife.path,
    ]) {
      await File(path).create(recursive: true);
    }
    await conf.writeAsString(contents);

    final empty = await inspectEnhancementRuntime(scratch.path);
    expect(empty.verified, isFalse);
    expect(empty.rife426ModelPresent, isFalse);
    expect(empty.unavailableRifeSlots, contains(1));

    await rife.writeAsBytes([1]);
    final result = await inspectEnhancementRuntime(scratch.path);
    expect(result.verified, isTrue);
    expect(result.confContent, contents);
    expect(result.onnxModelCount, 1);
    expect(result.slots.single.usesRife, isTrue);
  });

  test('window geometry survives other preferences and corrupt bounds fall back', () async {
    final file = File(p.join(scratch.path, 'vela_settings.json'));
    final store = AppSettingsStore(stateFilePath: file.path);
    const bounds = WindowRectBounds(
      left: -1200, top: -140, width: 1000, height: 650, maximized: true,
    );
    await Future.wait([
      store.setWindowBounds(bounds),
      store.setAutoNextEpisode(false),
      store.setUpdateChannel(UpdateChannel.prerelease),
    ]);
    final reader = AppSettingsStore(stateFilePath: file.path);
    await reader.load();
    expect(reader.windowBounds, bounds);
    expect(reader.autoNextEpisode, isFalse);
    expect(reader.updateChannel, UpdateChannel.prerelease);
    expect(await File('${file.path}.tmp').exists(), isFalse);

    await file.writeAsString(jsonEncode({
      'playback': {'autoNextEpisode': false},
      'windowBounds': {...bounds.toJson(), 'width': 'bad'},
    }));
    final invalid = AppSettingsStore(stateFilePath: file.path);
    await invalid.load();
    expect(invalid.windowBounds, isNull);
    expect(invalid.autoNextEpisode, isFalse);
  });

  test('Win32 host coalesces hidden and physically identical stage updates', () async {
    const channel = MethodChannel('vela/w1a_surface_test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getMonitorWorkAreas') {
        return [
          {'left': -1600, 'top': -200, 'width': 1600, 'height': 900},
        ];
      }
      if (call.method == 'setWindowBounds') return true;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final host = Win32PlanBSurfaceHost(channel: channel);
    addTearDown(host.dispose);

    const a = SurfaceRect(left: 1, top: 1, width: 999, height: 600);
    const b = SurfaceRect(left: 1.1, top: 1, width: 999, height: 600);
    await host.syncStageRect(a, 1, visible: false);
    await host.syncStageRect(b, 1, visible: false);
    await host.syncStageRect(a, 1, visible: true);
    await host.syncStageRect(b, 1, visible: true);
    await host.syncStageRect(a, 1, visible: false);
    expect(calls.map((call) => call.method), List.filled(3, 'setStageRect'));

    const restored = WindowRectBounds(left: -1500, top: -100, width: 900, height: 600);
    const removedDisplay = WindowRectBounds(left: 100, top: 100, width: 900, height: 600);
    expect(await host.setWindowBounds(restored), isTrue);
    expect(await host.setWindowBounds(removedDisplay), isFalse);
    expect(calls.where((call) => call.method == 'setWindowBounds').single.arguments,
        restored.toJson());
  });

  test('native state and settled events only persist normalized bounds', () async {
    const channel = MethodChannel('vela/w1a_geometry_events');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final settings = AppSettingsStore(
      stateFilePath: p.join(scratch.path, 'vela_settings.json'),
    );
    var maximized = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'getWindowBounds') {
        return WindowRectBounds(
          left: 756, top: 265, width: 2568, height: 1444, maximized: maximized,
        ).toJson();
      }
      if (call.method == 'getMonitorWorkAreas') {
        return [
          {'left': 0, 'top': 0, 'width': 2560, 'height': 1368},
        ];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final host = Win32PlanBSurfaceHost(channel: channel);
    final media = ControlCenterFakeMediaProvider();
    final controller = _makeController(
      _RecordingBackend(surface: host), media, media, settings: settings,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    for (final event in [
      const MethodCall('onWindowStateChanged', {'isMaximized': true}),
      const MethodCall('onWindowGeometrySettled'),
    ]) {
      calls.clear();
      await messenger.handlePlatformMessage(
        channel.name, channel.codec.encodeMethodCall(event), (_) {},
      );
      final expected = WindowRectBounds(
        left: 0, top: 0, width: 2560, height: 1368, maximized: maximized,
      );
      // Wait for the real 300 ms debounce and asynchronous settings write.
      for (var i = 0; i < 100 && settings.windowBounds != expected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(calls, containsAllInOrder(['getWindowBounds', 'getMonitorWorkAreas']));
      expect(calls, isNot(contains('setWindowBounds')));
      expect(settings.windowBounds, expected);
      maximized = false;
    }
  });

  test('closing waits for signed window placement to reach settings', () async {
    const channel = MethodChannel('vela/w1a_close_test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final path = p.join(scratch.path, 'vela_settings.json');
    final settings = AppSettingsStore(stateFilePath: path);
    const bounds = WindowRectBounds(
      left: -1300, top: -100, width: 1100, height: 700, maximized: true,
    );
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'getWindowBounds':
          return bounds.toJson();
        case 'getMonitorWorkAreas':
          return [
            {'left': -1600, 'top': -200, 'width': 1600, 'height': 900},
          ];
        case 'close':
          final saved = AppSettingsStore(stateFilePath: path);
          await saved.load();
          expect(saved.windowBounds, bounds);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final host = Win32PlanBSurfaceHost(channel: channel);
    final backend = _RecordingBackend(surface: host);
    final media = ControlCenterFakeMediaProvider();
    final controller = _makeController(backend, media, media, settings: settings);
    addTearDown(controller.dispose);
    await controller.closeWindow();
    expect(calls, ['getWindowBounds', 'getMonitorWorkAreas', 'close']);
  });

  testWidgets('the loading overlay follows its listenable', (tester) async {
    final value = ValueNotifier(const MediaOpeningState());
    addTearDown(value.dispose);
    await tester.pumpWidget(MaterialApp(
      home: PlaybackLoadingOverlay(openingMediaNotifier: value),
    ));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    value.value = const MediaOpeningState(
      isOpening: true, displayTitle: 'Show EP02', phaseLabel: '正在打开',
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('playback-loading-spinner')),
      findsOneWidget,
    );
    expect(find.text('Show EP02'), findsNothing);
    expect(find.text('正在打开'), findsNothing);
    value.value = const MediaOpeningState();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });
}

VelaPlayerController _makeController(
  PlayerBackend backend,
  MediaSourceProvider media,
  MediaIdentityResolver identity, {
  AppSettingsStore? settings,
}) => VelaPlayerController(
  runtimeConfig: const VelaRuntimeConfig(
    ajiRuntimeRoot: '',
    animejanaiConfPath: '',
    defaultHwdec: 'nvdec',
    defaultMediaDir: '',
    danmuApiEndpoint: '',
    danmuApiLauncherPath: '',
  ),
  playerBackend: backend,
  qualityEngine: ControlCenterFakeQualityEngine(),
  danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
  mediaProvider: media,
  identityResolver: identity,
  historyStore: LocalWatchHistoryStore(persistToDisk: false),
  settingsStore: settings,
);

MediaItem _item(String title) => MediaItem(
  id: title, providerId: 'fake', kind: MediaSourceKind.localFile,
  displayTitle: title, locator: '$title.mkv',
);

MediaEpisodeIdentity _identity(String title) => MediaEpisodeIdentity(
  episodeKey: title,
  series: MediaIdentity(canonicalId: title, title: title),
  episodeIndex: 1,
);

class _GatedIdentity extends ControlCenterFakeMediaProvider {
  final firstIdentity = Completer<MediaEpisodeIdentity>();

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      item.id == 'First' ? firstIdentity.future : _identity(item.id);
}

class _RecordingHost extends ControlCenterFakeSurfaceHost {
  bool visible = false;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    this.visible = visible;
  }
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  _RecordingBackend({this.surface});

  final NativeVideoSurfaceHost? surface;
  final host = _RecordingHost();
  final firstOpen = Completer<void>();
  final finishFirst = Completer<void>();
  final requestUris = <String>[];
  final hostVisibleOnOpen = <bool>[];

  @override
  NativeVideoSurfaceHost get surfaceHost => surface ?? host;

  @override
  Future<void> open(MediaOpenRequest request) async {
    requestUris.add(request.uri);
    hostVisibleOnOpen.add(host.visible);
    if (requestUris.length == 1) {
      firstOpen.complete();
      await finishFirst.future;
    }
    await super.open(request);
  }
}
