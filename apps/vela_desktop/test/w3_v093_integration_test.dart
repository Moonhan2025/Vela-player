import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/vela_loading_indicator.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/playback_loading_overlay.dart';
import 'package:vela_desktop/src/ui/slot_labels.dart';

import 'control_center_ui_test.dart';

const String _w3ProfileConf = '''
[global]
config_version=3
backend=DirectML
native=off
backend_auto_fallback=yes
[slot_1]
profile_name=Default Dual
chain_1_upscale=yes
chain_1_model_1_name=BaseModel
chain_1_rife=yes
chain_1_rife_model=426
[slot_5]
profile_name=Balanced
chain_1_upscale=yes
chain_1_model_1_name=BaseModel
[slot_8]
profile_name=Alternate RIFE
chain_1_rife=yes
chain_1_rife_model=426
chain_7_rife=yes
chain_7_rife_model=425
chain_7_min_resolution=960x540
chain_7_max_fps=31
chain_7_rife_factor_numerator=3
''';

const GpuAdapterInfo _rtx4070 = GpuAdapterInfo(
  description: 'NVIDIA GeForce RTX 4070',
  vendorId: 0x10DE,
  deviceId: 0,
  driverVersion: '1',
  driverDate: '',
  active: true,
);

const String _alternateRifeOptionId = 'byor:s8:chain_7';

const MediaItem _testEpisode = MediaItem(
  id: 'w3-ep-01',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'W3 Integration Episode 01.mkv',
  locator: 'C:/videos/W3 Integration Episode 01.mkv',
);

void _writeRuntimeFixture(String root) {
  void write(String relative, List<int> bytes) {
    final file = File(p.join(root, 'animejanai', relative));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  write('animejanai.conf', utf8.encode(_w3ProfileConf.replaceAll('\n', '\r\n')));
  write('inference/aji.dll', <int>[1]);
  write('runtime/nvinfer_11.dll', <int>[2]);
  write('onnx/BaseModel.onnx', <int>[3]);
  write('rife/rife_v4.26.onnx', <int>[5]);
  write('rife/rife_v4.25.onnx', <int>[6]);
  write('currentanimejanai.log', <int>[7]);
}

class _W3RecordingBackend extends ControlCenterFakePlayerBackend {
  final Map<String, String> props = <String, String>{
    'width': '1920',
    'height': '1080',
    'container-fps': '23.976',
  };
  final List<String> vfWrites = <String>[];
  final List<List<String>> commands = <List<String>>[];
  Completer<void>? openGate;

  @override
  Future<void> open(MediaOpenRequest request) async {
    final gate = openGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    await super.open(request);
  }

  @override
  Future<String?> getEngineProperty(String name) async => props[name] ?? '';

  @override
  Future<void> setEngineProperty(String name, String value) async {
    props[name] = value;
    if (name == 'vf') vfWrites.add(value);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
  }
}

Future<void> _awaitRealAsync(WidgetTester tester, Future<void> future) async {
  var done = false;
  Object? error;
  StackTrace? stack;
  future.then(
    (_) => done = true,
    onError: (Object e, StackTrace st) {
      error = e;
      stack = st;
      done = true;
    },
  );
  for (var i = 0; i < 200 && !done; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  expect(done, isTrue, reason: 'Async operation did not complete');
}

Future<void> _waitForEnhancementStatusUpdate(
  WidgetTester tester,
  VelaPlayerController controller,
  Future<void> Function() trigger,
) async {
  var updated = false;
  void onStatus() => updated = true;

  controller.enhancementStatus.addListener(onStatus);
  try {
    await trigger();
    for (var i = 0; i < 200 && !updated; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(updated, isTrue, reason: 'EnhancementStatus did not update');
  } finally {
    controller.enhancementStatus.removeListener(onStatus);
  }
  await tester.pump(const Duration(milliseconds: 220));
}

void main() {
  testWidgets(
    'control center three-slot bridge updates bindings, RIFE sync, and semantic OSD without rebuilding stage',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final temp = Directory.systemTemp.createTempSync('vela_w3_');
      addTearDown(() {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      });
      final data = VelaDataDir.resolve(
        <String, String>{'LOCALAPPDATA': p.join(temp.path, 'data')},
      );
      final byorRoot = p.join(temp.path, 'byor_runtime');
      _writeRuntimeFixture(byorRoot);

      late VelaEnhancementStore enhancementStore;
      late _W3RecordingBackend backend;
      late AnimeJaNaiQualityEngine engine;
      late VelaEnhancementService service;
      late VelaPlayerController controller;

      await tester.runAsync(() async {
        final managedStore = ManagedRuntimeStore(
          rootDir: data.child('enhancement_runtime'),
          persistToDisk: false,
        );
        enhancementStore = VelaEnhancementStore(
          filePath: data.child('vela_enhancement.json'),
        );
        backend = _W3RecordingBackend();
        engine = AnimeJaNaiQualityEngine(backend: backend);
        service = VelaEnhancementService(
          qualityEngine: engine,
          store: enhancementStore,
          managedStore: managedStore,
          overlayPath: data.child('vela_enhancement.conf'),
          statsLogPath: data.child('vela_aji_stats.log'),
        );
        service.updateGpuAdapters(const <GpuAdapterInfo>[_rtx4070]);

        final history = LocalWatchHistoryStore(persistToDisk: false);
        controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: engine,
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: history,
          enhancementService: service,
        );
        await service.importRuntime(byorRoot);
        await service.setPreset(EnhancementPreset.s2AjiBalanced);
        await service.setEnabled(true);
        await controller.initialize();
        await controller.openMediaItem(_testEpisode, showToast: false);
      });
      addTearDown(controller.dispose);
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 120));

      expect(controller.activeSlot, 5);
      expect(backend.props['video-sync'], 'display-resample');

      // Open Control Center -> 画质增强 via OSD settings button.
      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 160));
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pump();

      for (final slot in EnhancementConfigurableSlot.values) {
        expect(
          find.byKey(ValueKey<String>('enhancement-chain-${slot.name}')),
          findsOneWidget,
        );
      }

      // Count controller.notifyListeners() during slot binding: must stay 0
      // so the playback stage and danmaku canvas never rebuild.
      var controllerNotifications = 0;
      void countListener() => controllerNotifications++;
      controller.addListener(countListener);

      final upscaleDropdown = find.byKey(
        const ValueKey<String>('enhancement-chain-upscale'),
      );
      await tester.ensureVisible(upscaleDropdown);
      await tester.pump();
      await tester.tap(upscaleDropdown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      await _waitForEnhancementStatusUpdate(tester, controller, () async {
        await tester.tap(find.text('Alternate RIFE · 链 7 · 自备目录').last);
        await tester.pump();
      });

      controller.removeListener(countListener);
      expect(controllerNotifications, 0);
      expect(
        controller.slotBindingsNotifier.value.upscaleOptionId,
        _alternateRifeOptionId,
      );
      expect(backend.props['video-sync'], 'audio');
      expect(backend.props['interpolation'], 'no');
      expect(
        qualitySlotPrimaryLabel(controller.activeSlotSpec),
        QualityTierLabels.upscale,
      );
      expect(find.text('RIFE 已启用'), findsWidgets);

      // Verify persistence to disk.
      final reloadedStore = VelaEnhancementStore(
        filePath: enhancementStore.filePath,
      );
      await tester.runAsync(reloadedStore.load);
      expect(
        reloadedStore.preferences.slotBindings.upscaleOptionId,
        _alternateRifeOptionId,
      );

      // Esc closes Control Center (S-01 ladder).
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        find.byKey(const ValueKey<String>('control-center-overlay')),
        findsNothing,
      );

      // OSD pill shows the semantic tier ('超分'), not '补帧' or '超分+补帧'.
      final qualityPill = find.byKey(
        const ValueKey<String>('osd-quality-pill'),
      );
      expect(
        find.descendant(
          of: qualityPill,
          matching: find.text(QualityTierLabels.upscale),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('超分+补帧'), findsNothing);

      // Opening quality popover shows semantic label '超分' with bound chain
      // subtitle 'Alternate RIFE · 链 7', and switching via OSD keeps semantic preset.
      await tester.tap(qualityPill);
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('Alternate RIFE · 链 7'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('popover-quality')),
          matching: find.text(QualityTierLabels.upscale),
        ),
        findsOneWidget,
      );

      await _awaitRealAsync(tester, controller.switchQualitySlot(5));
      await tester.pump();
      expect(
        controller.enhancementStatus.value.effectivePreset,
        EnhancementPreset.s2AjiBalanced,
      );
      expect(backend.props['video-sync'], 'audio');

      // Re-open Control Center and reset upscale binding back to default.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 160));
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pump();
      await tester.ensureVisible(upscaleDropdown);
      await tester.pump();
      await tester.tap(upscaleDropdown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      await _waitForEnhancementStatusUpdate(tester, controller, () async {
        await tester.tap(find.text('恢复默认').last);
        await tester.pump();
      });

      expect(controller.slotBindingsNotifier.value.upscaleOptionId, isNull);
      expect(backend.props['video-sync'], 'display-resample');
      expect(backend.props['interpolation'], 'yes');
      expect(backend.props['tscale'], 'oversample');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PlaybackLoadingOverlay is mounted in VelaShellPage above stage without blocking input',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gate = Completer<void>();
      final backend = _W3RecordingBackend()..openGate = gate;
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));

      final overlayFinder = find.byType(PlaybackLoadingOverlay);
      expect(overlayFinder, findsOneWidget);
      expect(
        find.descendant(
          of: overlayFinder,
          matching: find.byType(IgnorePointer),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: overlayFinder,
          matching: find.byType(VelaLoadingIndicator),
        ),
        findsNothing,
      );

      final openFuture = controller.openMediaItem(_testEpisode, showToast: false);
      await tester.pump();

      expect(
        find.descendant(
          of: overlayFinder,
          matching: find.byType(VelaLoadingIndicator),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: overlayFinder,
          matching: find.text(_testEpisode.displayTitle),
        ),
        findsOneWidget,
      );

      gate.complete();
      await openFuture;
      await tester.pump();

      expect(
        find.descendant(
          of: overlayFinder,
          matching: find.byType(VelaLoadingIndicator),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'VelaPlayerController exposes safe fallback slot-binding notifiers without enhancementService',
    () async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      expect(controller.availableChainOptionsNotifier.value, isEmpty);
      expect(
        controller.slotBindingsNotifier.value,
        EnhancementSlotBindings.defaults,
      );
      await controller.setSlotBinding(
        EnhancementConfigurableSlot.upscale,
        'byor:s5:chain_1',
      );
      expect(
        controller.slotBindingsNotifier.value,
        EnhancementSlotBindings.defaults,
      );
    },
  );
}
