import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';

const String _sampleConf = '''
[global]
config_version=3
backend=TensorRT
backend_auto_fallback=yes
native=on
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16
chain_1_rife=yes
chain_1_rife_model=426
[slot_3]
profile_name=V3.1Sharp1 Balanced
chain_1_upscale=yes
[slot_5]
profile_name=RIFE 4.26 only
chain_1_rife=yes
''';

const VelaRuntimeConfig _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const MediaItem _item = MediaItem(
  id: 'enhancement-ep',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Enhancement EP01.mkv',
  locator: 'C:/videos/Enhancement EP01.mkv',
);

const List<GpuAdapterInfo> _gpuAdapters = <GpuAdapterInfo>[
  GpuAdapterInfo(
    description: 'NVIDIA GeForce RTX 4070 SUPER',
    vendorId: 0x10DE,
    deviceId: 0,
    driverVersion: '31.0.15.5222',
    driverDate: '2025-01-01',
    active: true,
  ),
];

typedef _EnhancementContext = ({
  VelaPlayerController controller,
  _FakePlayerBackend backend,
  _RecordingQualityEngine engine,
  VelaEnhancementService service,
  Directory byor,
  Directory data,
});

void main() {
  final createdDirs = <Directory>[];

  tearDown(() async {
    for (final dir in createdDirs) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
    createdDirs.clear();
  });

  Future<Directory> createByorTree() async {
    final root = await Directory.systemTemp.createTemp('vela_ctrl_byor_');
    createdDirs.add(root);
    final animejanai = Directory(p.join(root.path, 'animejanai'))
      ..createSync(recursive: true);
    final inference = Directory(p.join(animejanai.path, 'inference'))
      ..createSync(recursive: true);
    File(p.join(animejanai.path, 'animejanai.conf'))
        .writeAsStringSync(_sampleConf);
    File(p.join(inference.path, 'aji.dll')).writeAsBytesSync(<int>[1]);
    final runtime = Directory(p.join(animejanai.path, 'runtime', 'trt'))
      ..createSync(recursive: true);
    File(p.join(runtime.path, 'nvinfer_11.dll')).writeAsBytesSync(<int>[0]);
    final onnx = Directory(p.join(animejanai.path, 'onnx'))
      ..createSync(recursive: true);
    File(p.join(onnx.path, 'model.onnx')).writeAsBytesSync(<int>[0]);
    final rife = Directory(p.join(animejanai.path, 'rife'))
      ..createSync(recursive: true);
    File(p.join(rife.path, 'rife_v4.26.onnx')).writeAsBytesSync(<int>[0]);
    return root;
  }

  Future<_EnhancementContext> createContext() async {
    final byor = await createByorTree();
    final data = await Directory.systemTemp.createTemp('vela_ctrl_data_');
    createdDirs.add(data);
    final backend = _FakePlayerBackend();
    final engine = _RecordingQualityEngine(
      slots: <QualitySlotSpec>[
        AnimeJaNaiQualityEngine.passthroughSlot,
        ...AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(_sampleConf),
      ],
    );
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: VelaEnhancementStore(
        filePath: p.join(data.path, 'vela_enhancement.json'),
      ),
      overlayPath: p.join(data.path, 'vela_enhancement.conf'),
      directoryPicker: () async => byor.path,
    )..updateGpuAdapters(_gpuAdapters);
    final media = _FakeMediaSourceProvider();
    final controller = VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: backend,
      qualityEngine: engine,
      danmakuPipeline: _FakeDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      enhancementService: service,
      danmakuBindingCache: DiskDanmakuBindingStore(
        filePath: p.join(data.path, 'vela_danmaku_bindings.json'),
      ),
      danmakuBlockRuleStore: DanmakuBlockRuleStore(directory: data),
    );
    await controller.initialize();
    await controller.refreshEnhancementPreflight();
    return (
      controller: controller,
      backend: backend,
      engine: engine,
      service: service,
      byor: byor,
      data: data,
    );
  }

  for (final byor in [true, false]) {
    test('profile reload preserves local runtime and reads slots (byor=$byor)', () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      if (byor) await ctx.controller.importEnhancementRuntime();
      final local = ctx.service.preferences;
      final file = File(p.join(ctx.data.path, 'in.vela-profile'));
      await file.writeAsString(const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        enhancementEnabled: true,
        enhancementPreset: 's2AjiBalanced',
        customEnhancementSlots: [CustomEnhancementSlot(id: 'new-slot', name: 'New')],
      ).encodePrettyJson());
      final backup = VelaProfileBackupService(directory: ctx.data);
      expect((await backup.importFromFile(file)).success, isTrue);
      final disk = File(p.join(ctx.data.path, 'vela_enhancement.json'));
      final before = await disk.readAsBytes();
      await ctx.controller.reloadAfterProfileImport();
      expect(ctx.service.preferences.runtimeSource, local.runtimeSource);
      expect(ctx.service.preferences.byorRoot, local.byorRoot);
      expect(ctx.service.preferences.enabled, isTrue);
      expect(ctx.service.preferences.preset, EnhancementPreset.s2AjiBalanced);
      expect(ctx.controller.customSlotsNotifier.value.single.id, 'new-slot');
      final menu = ctx.controller.enhancementCoordinator.qualitySlotsNotifier;
      expect(menu.value.where((slot) => slot.customSlotId != null)
          .map((slot) => slot.customSlotId), ['new-slot']);
      expect(await disk.readAsBytes(), before);
    });
  }

  test('profile reload applies filters and block rules immediately', () async {
    final ctx = await createContext();
    addTearDown(ctx.controller.dispose);
    final file = File(p.join(ctx.data.path, 'in.vela-profile'));
    await file.writeAsString(const VelaProfileBackup(
      exportedAtUtcIso: '2026-12-12T00:00:00Z',
      appVersion: '1.0.0',
      danmakuPreferences: {'opacity': 0.72},
      danmakuBlockRules: DanmakuBlockListConfig(
        rules: [DanmakuBlockRule(id: 'rule-a', pattern: 'blocked')],
      ),
    ).encodePrettyJson());
    final backup = VelaProfileBackupService(directory: ctx.data);
    expect((await backup.importFromFile(file)).success, isTrue);
    await ctx.controller.reloadAfterProfileImport();
    expect(ctx.controller.danmakuFilterConfig.opacity, 0.72);
    expect(ctx.controller.danmakuBlockRuleStore.current.rules.single.pattern, 'blocked');
  });

  group('controller enhancement API without a service', () {
    test('legacy controller stays inert and backward compatible', () async {
      final backend = _FakePlayerBackend();
      final engine = _RecordingQualityEngine(
        slots: const <QualitySlotSpec>[
          AnimeJaNaiQualityEngine.passthroughSlot,
        ],
      );
      final media = _FakeMediaSourceProvider();
      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: backend,
        qualityEngine: engine,
        danmakuPipeline: _FakeDanmakuPipeline(),
        mediaProvider: media,
        identityResolver: media,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.disabled,
      );
      final preflight = await controller.refreshEnhancementPreflight();
      expect(preflight.ready, isTrue);

      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      await controller.removeEnhancementRuntime();

      expect(controller.enhancementStatus.value.enabled, isFalse);
      expect(controller.activeSlot, 0);
      expect(backend.playPauseToggles, 0);
    });
  });

  group('controller enhancement wiring', () {
    test('import → enable → S1 activates and locks speed at 1.0x', () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      expect(
        ctx.service.preferences.byorRoot,
        ctx.byor.path.replaceAll('\\', '/'),
      );

      await controller.setEnhancementEnabled(true);
      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.ready,
      );

      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.active,
      );
      expect(
        controller.enhancementStatus.value.effectivePreset,
        EnhancementPreset.s1UpscaleRife,
      );
      expect(controller.activeSlot, 1);
      expect(ctx.engine.switchCalls.last, 1);
      expect(controller.speedLocked, isTrue);
      expect(File(p.join(ctx.data.path, 'vela_enhancement.conf')).existsSync(),
          isTrue);
    });

    test('4K / 60 fps media open auto-bypasses to S0 with the exact message',
        () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(controller.activeSlot, 1);

      ctx.backend.properties['width'] = '3840';
      ctx.backend.properties['height'] = '2160';
      ctx.backend.properties['container-fps'] = '60';

      await controller.openMediaItem(_item, showToast: false);

      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.bypassed,
      );
      expect(
        controller.enhancementStatus.value.resolvedSlot,
        0,
      );
      expect(
        controller.enhancementStatus.value.detail,
        EnhancementStatus.sourceOutOfRangeMessage,
      );
      expect(controller.enhancementStatus.value.isBypassed, isTrue);
      expect(controller.activeSlot, 0);
      expect(controller.speedLocked, isFalse);
    });

    test(
        'D2 preset=超分 → open 1080p60 bypasses before mounting @aji with 100% synced state → open 1080p24 auto-restores 超分',
        () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s2AjiBalanced,
      );
      expect(controller.activeSlot, 3);
      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.active,
      );
      expect(controller.speedLocked, isTrue);

      // Record engine calls specifically during 1080p60 open.
      final callsBefore1080p60 = ctx.engine.switchCalls.length;
      ctx.backend.properties['width'] = '1920';
      ctx.backend.properties['height'] = '1080';
      ctx.backend.properties['container-fps'] = '60';

      await controller.openMediaItem(_item, showToast: false);

      // Must evaluate EnhancementRangePolicy before mounting any non-zero slot:
      // only park/bypass to slot 0, never mount slot 3 on 1080p60.
      final callsDuring1080p60 =
          ctx.engine.switchCalls.sublist(callsBefore1080p60);
      expect(callsDuring1080p60.every((slot) => slot == 0), isTrue);

      // Single-source-of-truth parity across service, controller status, engine, and speed lock.
      final bypassed = controller.enhancementStatus.value;
      expect(bypassed.activation, EnhancementActivation.bypassed);
      expect(bypassed.requestedPreset, EnhancementPreset.s2AjiBalanced);
      expect(bypassed.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(bypassed.resolvedSlot, 0);
      expect(bypassed.bypassReason, EnhancementBypassReason.sourceOutOfRange);
      expect(ctx.service.status.activation, EnhancementActivation.bypassed);
      expect(
        ctx.service.status.effectivePreset,
        EnhancementPreset.s0Passthrough,
      );
      expect(ctx.service.status.resolvedSlot, 0);
      expect(controller.activeSlot, 0);
      expect(ctx.engine.activeSlot, 0);
      expect(controller.speedLocked, isFalse);

      // Switch back to in-range 1080p24 -> automatically restores 超分 (slot 3).
      ctx.backend.properties['width'] = '1920';
      ctx.backend.properties['height'] = '1080';
      ctx.backend.properties['container-fps'] = '23.976';

      await controller.openMediaItem(_item, showToast: false);

      final restored = controller.enhancementStatus.value;
      expect(restored.activation, EnhancementActivation.active);
      expect(restored.requestedPreset, EnhancementPreset.s2AjiBalanced);
      expect(restored.effectivePreset, EnhancementPreset.s2AjiBalanced);
      expect(restored.resolvedSlot, 3);
      expect(restored.bypassReason, isNull);
      expect(ctx.service.status.activation, EnhancementActivation.active);
      expect(ctx.service.status.resolvedSlot, 3);
      expect(controller.activeSlot, 3);
      expect(ctx.engine.activeSlot, 3);
      expect(controller.speedLocked, isTrue);
    });

    test('within-range media open hot-mounts the requested preset', () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );

      ctx.backend.properties['width'] = '1920';
      ctx.backend.properties['height'] = '1080';
      ctx.backend.properties['container-fps'] = '23.976';

      await controller.openMediaItem(_item, showToast: false);

      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.active,
      );
      expect(controller.activeSlot, 1);
    });

    test('No Chains Activated log fails open through the status stream',
        () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(controller.activeSlot, 1);

      ctx.backend.properties['width'] = '1920';
      ctx.backend.properties['height'] = '1080';
      ctx.backend.properties['container-fps'] = '23.976';
      await controller.openMediaItem(_item, showToast: false);
      expect(controller.activeSlot, 1);

      ctx.backend.emitLog(
        BackendLogEntry(
          level: BackendLogLevel.warn,
          prefix: 'aji',
          message: '[aji] No Chains Activated (slot 1)',
          timestamp: DateTime.now(),
        ),
      );
      await pumpEventQueue();

      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.blocked,
      );
      expect(
        controller.enhancementStatus.value.lastError,
        contains('No Chains Activated'),
      );
      expect(controller.activeSlot, 0);
    });

    test('600ms range retry is fenced by closeCurrentMedia', () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(controller.activeSlot, 1);

      // Unknown metadata keeps S1 active and schedules the 600 ms retry.
      await controller.openMediaItem(_item, showToast: false);
      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.active,
      );

      // Hold the retry's width probe and seed out-of-range stale values.
      ctx.backend.widthReadGate = Completer<String?>();
      ctx.backend.properties['height'] = '2160';
      ctx.backend.properties['container-fps'] = '60';
      await Future<void>.delayed(const Duration(milliseconds: 700));
      // Initial probe + the retry probe suspended on the gate.
      expect(ctx.backend.widthReads, greaterThanOrEqualTo(2));

      await controller.closeCurrentMedia();
      final statusAfterClose = controller.enhancementStatus.value;
      final callsAfterClose = List<int>.of(ctx.engine.switchCalls);
      // Closing only parks the session; the stale retry is what would have
      // switched the engine to S0 for the old out-of-range probe.
      expect(ctx.engine.activeSlot, 1);

      ctx.backend.widthReadGate!.complete('3840');
      ctx.backend.widthReadGate = null;
      await pumpEventQueue();

      // The stale probe must not bypass/activate or switch after close.
      expect(
        identical(controller.enhancementStatus.value, statusAfterClose),
        isTrue,
      );
      expect(controller.enhancementStatus.value.isBypassed, isFalse);
      expect(ctx.engine.activeSlot, 1);
      expect(ctx.engine.switchCalls, callsAfterClose);
    });

    test('refreshEnhancementPreflight updates status without notifyListeners',
        () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      var notifications = 0;
      controller.addListener(() => notifications++);

      final report = await controller.refreshEnhancementPreflight();
      // Disabled S0: the engine already sits on slot 0, so this refresh is a
      // pure status write and must not rebuild the playback stage.
      expect(notifications, 0);
      expect(report.ready, isTrue);
      expect(
        controller.enhancementStatus.value.activation,
        EnhancementActivation.disabled,
      );
    });

    test('removing the runtime restores S0 and redacted diagnostics', () async {
      final ctx = await createContext();
      addTearDown(ctx.controller.dispose);
      final controller = ctx.controller;

      await controller.importEnhancementRuntime();
      await controller.setEnhancementEnabled(true);
      await controller.setEnhancementPreset(
        EnhancementPreset.s1UpscaleRife,
      );

      final report = controller.formatDiagnosticsReport(0);
      expect(report, contains('<BYOR>'));
      expect(
        report.toLowerCase(),
        isNot(contains(ctx.byor.path.toLowerCase())),
      );

      await controller.removeEnhancementRuntime();
      expect(
        controller.enhancementStatus.value.effectivePreset,
        EnhancementPreset.s0Passthrough,
      );
      expect(controller.activeSlot, 0);
      expect(ctx.service.preferences.byorRoot, isEmpty);
    });
  });
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final StreamController<WindowStateSnapshot> _controller =
      StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 1234;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async => false;

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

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
  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController =
      StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController =
      StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  final Map<String, String> properties = <String, String>{};
  int playPauseToggles = 0;

  /// Test seam: when set, `width` reads stay in flight until completed,
  /// letting a test interleave `closeCurrentMedia()` with the 600 ms retry.
  Completer<String?>? widthReadGate;

  /// Number of `width` reads issued (initial probe + retry probes).
  int widthReads = 0;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  void emitLog(BackendLogEntry entry) {
    if (!_logController.isClosed) _logController.add(entry);
  }

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {}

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
  Future<void> selectTrack(TrackType type, String trackId) async {}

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
    if (name == 'width') {
      widthReads++;
      final gate = widthReadGate;
      if (gate != null) return gate.future;
    }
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

class _RecordingQualityEngine implements QualityProfileEngine {
  _RecordingQualityEngine({required this.slots});

  final List<QualitySlotSpec> slots;
  final List<int> switchCalls = <int>[];
  final StreamController<int> _slotController =
      StreamController<int>.broadcast();
  int _activeSlot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => slots;

  @override
  int get activeSlot => _activeSlot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      slots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    switchCalls.add(slotIndex);
    if (_activeSlot != slotIndex) {
      _activeSlot = slotIndex;
      _slotController.add(slotIndex);
    }
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 1,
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

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final StreamController<List<DanmakuSourceInfo>> _sourcesController =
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
