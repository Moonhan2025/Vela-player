import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/startup/startup_env_cache_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_gate.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

/// Reproducible startup benchmark for Vela v0.10.5 Wave 1.
///
/// Measures both:
/// 1) End-to-end virtual-clock boot milestones (`gateReadyMs`, `appFirstFrameMs`,
///    `homePostersReadyMs`, `splashFinishedMs`) with realistic simulated native
///    probe latency (45 ms full probe / 1 ms fast signature) and populated
///    disk stores + 6 cover thumbnails.
/// 2) Real wall-clock store & preflight I/O median across 5 runs.
///
/// Usage (from `apps/vela_desktop`):
///   flutter test ../../tool/v0105_bench_startup.dart
void main() {
  const channel = MethodChannel(velaStartupChannelName);

  testWidgets('Vela v0.10.5 Cold-Start Timeline Benchmark', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final fixture = _createTempFixture('vela_v0105_timeline_');
    addTearDown(() => fixture.dispose());

    _installNativeMock(
      channel,
      fullProbeDelay: const Duration(milliseconds: 45),
      signatureDelay: const Duration(milliseconds: 1),
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    var virtualMs = 0;
    String? emittedJsonLine;
    StartupTimingRecorder.instance.resetForTest(
      elapsedMsProvider: () => virtualMs,
      benchEmitter: (line) => emittedJsonLine = line,
    );

    final settings = AppSettingsStore(stateFilePath: fixture.settingsPath);
    final appearance = AppearanceStore(file: File(fixture.appearancePath));
    final shortcuts = ShortcutCoordinator(file: File(fixture.shortcutsPath));
    final history = LocalWatchHistoryStore(stateFilePath: fixture.historyPath);
    final blockRules = DanmakuBlockRuleStore(file: File(fixture.filtersPath));
    final backend = _BenchPlayerBackend();
    final audio = AudioCoordinator(
      playerBackend: backend,
      file: File(fixture.audioPath),
    );
    final media = _BenchMediaProvider();
    final controller = VelaPlayerController(
      runtimeConfig: fixture.runtimeConfig,
      playerBackend: backend,
      qualityEngine: _BenchQualityEngine(),
      danmakuPipeline: _BenchDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: history,
      settingsStore: settings,
      danmakuBlockRuleStore: blockRules,
      audioCoordinator: audio,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      controller.dispose();
      appearance.dispose();
      shortcuts.dispose();
      blockRules.dispose();
    });

    // Mirror v0.10.5 After warm boot: primed startup cache + concurrent store
    // preloading + 1ms signature check + 360ms splash (no 160ms settle timer).
    final vulkanStubFile = File(p.join(fixture.runtimeDir.path, 'vulkan-1.dll'))
      ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x90, 0x00]);
    final cacheStore = StartupEnvCacheStore(
      file: File(p.join(fixture.rootDir.path, StartupEnvCacheStore.fileName)),
    );
    final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanStubFile.path);
    final primedSig = await tester.runAsync(
      () => probe.readSignature(runtimeConfig: fixture.runtimeConfig),
    );
    expect(primedSig, isNotNull);
    await tester.runAsync(
      () => cacheStore.write(
        StartupEnvCacheRecord(
          signature: primedSig!.signature,
          verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
          lastStatusName: 'ready',
        ),
      ),
    );

    // Reset clock after priming cache so timeline measures cold-start launch.
    virtualMs = 0;
    emittedJsonLine = null;
    StartupTimingRecorder.instance.resetForTest(
      elapsedMsProvider: () => virtualMs,
      benchEmitter: (line) => emittedJsonLine = line,
    );

    unawaited(settings.load());
    unawaited(appearance.load());
    unawaited(shortcuts.load());
    unawaited(controller.ensureHistoryLoaded());

    await tester.pumpWidget(
      StartupGate(
        controller: controller,
        cacheStore: cacheStore,
        probe: probe,
        disposeController: false,
        theme: velaDesktopTheme(),
        readyBuilder: (_) => VelaDesktopApp(
          controller: controller,
          shortcutCoordinator: shortcuts,
          appearanceStore: appearance,
          recentThumbCache: fixture.thumbCache,
          disposeController: false,
        ),
      ),
    );

    var backendInitCallsAtSplashEnd = 0;
    var steps = 0;
    const step = Duration(milliseconds: 16);
    while (steps < 250) {
      // Allow real dart:io micro-hops (e.g. local JSON / image file reads) to
      // settle within the current frame budget without advancing virtual time.
      for (var ioHop = 0; ioHop < 6; ioHop++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      virtualMs += step.inMilliseconds;
      await tester.pump(step);
      steps++;
      final snap = StartupTimingRecorder.instance.snapshot();
      if (snap.isComplete &&
          find.byType(VelaStartupSplash).evaluate().isEmpty &&
          find.byType(VelaShellPage).evaluate().isNotEmpty) {
        backendInitCallsAtSplashEnd = backend.initializeCalls;
        break;
      }
    }

    // Drain any post-splash warmup microtasks cleanly before teardown.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));

    final snap = StartupTimingRecorder.instance.snapshot();
    expect(snap.isComplete, isTrue, reason: 'Startup milestones did not complete');

    // ignore: avoid_print
    print('=== Vela v0.10.5 Startup Timeline Bench ===');
    // ignore: avoid_print
    print(
      'timeline: gateReadyMs=${snap.gateReadyMs} '
      'appFirstFrameMs=${snap.appFirstFrameMs} '
      'homePostersReadyMs=${snap.homePostersReadyMs} '
      'splashFinishedMs=${snap.splashFinishedMs} '
      'fastPass=${snap.fastPass} '
      'nativeProbeMs=${snap.nativeProbeMs} '
      'backendInitAtSplashEnd=$backendInitCallsAtSplashEnd',
    );
    // ignore: avoid_print
    print('benchJson=${emittedJsonLine ?? snap.toJsonLine()}');
  });

  test('Vela v0.10.5 Wall-Clock Store & Gate I/O Benchmark', () async {
    final fixture = _createTempFixture('vela_v0105_wall_');
    addTearDown(() => fixture.dispose());

    const runs = 5;
    final storeLoadSamples = <double>[];
    final gateSamples = <double>[];

    final vulkanStubFile = File(p.join(fixture.runtimeDir.path, 'vulkan-1.dll'))
      ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x90, 0x00]);
    final cacheStore = StartupEnvCacheStore(
      file: File(p.join(fixture.rootDir.path, StartupEnvCacheStore.fileName)),
    );
    final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanStubFile.path);
    final libmpvFile = File(p.join(fixture.runtimeDir.path, 'libmpv-2.dll'));
    final libmpvStat = libmpvFile.statSync();
    final vulkanStat = vulkanStubFile.statSync();
    final warmSignature = StartupEnvSignature(
      osBuild: 26100,
      osUbr: 2314,
      gpuDriverFingerprint: 'ven_10de_dev_2786:32.0.15.6109',
      vulkanLoaderBytes: vulkanStat.size,
      vulkanLoaderMtimeMs: vulkanStat.modified.millisecondsSinceEpoch,
      libmpvBytes: libmpvStat.size,
      libmpvMtimeMs: libmpvStat.modified.millisecondsSinceEpoch,
      appVersion: '0.10.5',
    );
    await cacheStore.write(
      StartupEnvCacheRecord(
        signature: warmSignature,
        verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
        lastStatusName: 'ready',
      ),
    );

    for (var i = 0; i < runs; i++) {
      final swStore = Stopwatch()..start();
      final settings = AppSettingsStore(stateFilePath: fixture.settingsPath);
      final appearance = AppearanceStore(file: File(fixture.appearancePath));
      final shortcuts = ShortcutCoordinator(file: File(fixture.shortcutsPath));
      final history = LocalWatchHistoryStore(stateFilePath: fixture.historyPath);

      // v0.10.5 After pattern: concurrent startup store reads (blockRules deferred).
      await Future.wait(<Future<void>>[
        settings.load(),
        appearance.load(),
        shortcuts.load(),
        history.load(),
      ]);
      swStore.stop();
      storeLoadSamples.add(swStore.elapsedMicroseconds / 1000.0);

      appearance.dispose();
      shortcuts.dispose();

      final swGate = Stopwatch()..start();
      // v0.10.5 After fast-pass gate: read cache + 1ms registry signature + pure evaluation.
      final (cached, _) = await (
        cacheStore.read(),
        Future<void>.delayed(const Duration(milliseconds: 1)),
      ).wait;
      final eval = StartupEnvFastPassPolicy.evaluate(
        cached: cached,
        current: warmSignature,
        nowUtc: DateTime.now().toUtc(),
      );
      expect(eval.allowOptimistic, isTrue);
      expect(probe.vulkanLoaderPath, isNotEmpty);
      swGate.stop();
      gateSamples.add(swGate.elapsedMicroseconds / 1000.0);
    }

    // ignore: avoid_print
    print(
      'wall_io (n=$runs): '
      'store_load_median_ms=${_median(storeLoadSamples).toStringAsFixed(2)} '
      'gate_probe_median_ms=${_median(gateSamples).toStringAsFixed(2)} '
      'combined_median_ms=${(_median(storeLoadSamples) + _median(gateSamples)).toStringAsFixed(2)}',
    );
  });
}

double _median(List<double> values) {
  final sorted = List<double>.from(values)..sort();
  final mid = sorted.length ~/ 2;
  if (sorted.length.isOdd) {
    return sorted[mid];
  }
  return (sorted[mid - 1] + sorted[mid]) / 2.0;
}

void _installNativeMock(
  MethodChannel channel, {
  required Duration fullProbeDelay,
  required Duration signatureDelay,
}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (MethodCall call) async {
    if (call.method == velaStartupProbeMethod) {
      await Future<void>.delayed(fullProbeDelay);
      return _healthyProbePayload(elapsedMs: fullProbeDelay.inMilliseconds);
    }
    if (call.method == 'getStartupEnvironmentSignature') {
      await Future<void>.delayed(signatureDelay);
      return <String, Object?>{
        'osBuild': 26100,
        'osUbr': 2314,
        'gpuDriverFingerprint': 'ven_10de_dev_2786:32.0.15.6109',
        'elapsedMs': signatureDelay.inMilliseconds,
      };
    }
    return null;
  });
}

Map<String, Object?> _healthyProbePayload({required int elapsedMs}) =>
    <String, Object?>{
      'os': <String, Object?>{
        'productName': 'Windows 11 Pro',
        'displayVersion': '24H2',
        'major': 10,
        'minor': 0,
        'build': 26100,
        'ubr': 2314,
        'architecture': 'x64',
      },
      'gpuAdapters': <Object?>[
        <String, Object?>{
          'description': 'NVIDIA GeForce RTX 4070',
          'deviceIdString': r'PCI\VEN_10DE&DEV_2786',
          'vendorId': 0x10DE,
          'deviceId': 0x2786,
          'driverVersion': '32.0.15.6109',
          'driverDate': '2026-04-01',
          'active': true,
        },
      ],
      'vulkan': <String, Object?>{
        'loaderFound': true,
        'loaderPath': r'C:\Windows\System32\vulkan-1.dll',
        'loaderApiVersion': '1.3.280',
        'icds': <Object?>[
          <String, Object?>{
            'name': 'nvoglv64.json',
            'jsonPath': r'C:\Windows\System32\nvoglv64.json',
          },
        ],
        'instanceCreated': true,
        'vkResult': 0,
        'vkResultValid': true,
        'vkResultName': 'VK_SUCCESS',
        'deviceEnumerationOk': true,
        'physicalDeviceCount': 1,
        'error': '',
        'elapsedMs': elapsedMs,
      },
    };

class _BenchFixture {
  _BenchFixture({
    required this.rootDir,
    required this.runtimeDir,
    required this.settingsPath,
    required this.appearancePath,
    required this.shortcutsPath,
    required this.historyPath,
    required this.filtersPath,
    required this.audioPath,
    required this.thumbCache,
    required this.runtimeConfig,
  });

  final Directory rootDir;
  final Directory runtimeDir;
  final String settingsPath;
  final String appearancePath;
  final String shortcutsPath;
  final String historyPath;
  final String filtersPath;
  final String audioPath;
  final RecentThumbCache thumbCache;
  final VelaRuntimeConfig runtimeConfig;

  void dispose() {
    try {
      if (rootDir.existsSync()) {
        rootDir.deleteSync(recursive: true);
      }
    } catch (_) {
      // Best-effort temp cleanup.
    }
  }
}

_BenchFixture _createTempFixture(String prefix) {
  final rootDir = Directory.systemTemp.createTempSync(prefix);
  final runtimeDir = Directory(p.join(rootDir.path, 'runtime'))..createSync();
  final dataDir = VelaDataDir.resolve(<String, String>{
    'LOCALAPPDATA': rootDir.path,
  });
  Directory(dataDir.rootPath).createSync(recursive: true);

  // Stand-in libmpv-2.dll so startup gate binary metadata check succeeds.
  File(p.join(runtimeDir.path, 'libmpv-2.dll'))
      .writeAsBytesSync(<int>[0x4D, 0x5A, 0x90, 0x00, 0x03, 0x00]);

  final settingsPath = dataDir.child('vela_settings.json');
  final appearancePath = dataDir.child('vela_appearance.json');
  final shortcutsPath = dataDir.child('vela_shortcuts.json');
  final historyPath = dataDir.child('vela_state.json');
  final filtersPath = dataDir.child('vela_danmaku_filters.json');
  final audioPath = dataDir.child('vela_audio.json');

  File(settingsPath).writeAsStringSync(
    jsonEncode(<String, Object?>{
      'runtime': AppRuntimePreferences.defaults.toJson(),
      'playback': PlaybackPreferences.defaults.toJson(),
    }),
  );
  File(appearancePath).writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: AppearancePreferences.currentSchemaVersion,
      payload: AppearancePreferences.defaults.toJson(),
    ),
  );
  File(shortcutsPath).writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: ShortcutConfig.currentSchemaVersion,
      payload: ShortcutConfig.defaults.toJson(),
    ),
  );
  File(filtersPath).writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: DanmakuBlockListConfig.currentSchemaVersion,
      payload: DanmakuBlockListConfig.defaults.toJson(),
    ),
  );
  File(audioPath).writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: AudioPreferences.currentSchemaVersion,
      payload: AudioPreferences.defaults.toJson(),
    ),
  );

  // Populate 6 recent watch entries with valid cached cover PNGs.
  final thumbsDir = Directory(dataDir.child('thumbs'))..createSync(recursive: true);
  final onePxPng = Uint8List.fromList(<int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x01, 0xE2, 0x21, 0xBC, 0x33, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
  ]);
  final recentEntries = <Map<String, Object?>>[];
  for (var i = 1; i <= 6; i++) {
    final key = deriveThumbnailCacheKey('bench_cover_$i');
    File(p.join(thumbsDir.path, '$key.jpg')).writeAsBytesSync(onePxPng);
    recentEntries.add(<String, Object?>{
      'locator': 'D:/VelaBench/Series_$i/EP0$i.mkv',
      'title': 'Series $i EP0$i',
      'positionMs': 120000,
      'durationMs': 1440000,
      'lastOpenedAt': DateTime.utc(2026, 12, 1, 12, i).toIso8601String(),
      'thumbnailKey': key,
    });
  }
  File(historyPath).writeAsStringSync(
    encodeVersionedJsonEnvelope(
      schemaVersion: 1,
      payload: <String, Object?>{'recent': recentEntries},
    ),
  );

  return _BenchFixture(
    rootDir: rootDir,
    runtimeDir: runtimeDir,
    settingsPath: settingsPath,
    appearancePath: appearancePath,
    shortcutsPath: shortcutsPath,
    historyPath: historyPath,
    filtersPath: filtersPath,
    audioPath: audioPath,
    thumbCache: RecentThumbCache(dataDir: dataDir),
    runtimeConfig: VelaRuntimeConfig(
      ajiRuntimeRoot: runtimeDir.path,
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    ),
  );
}

class _BenchSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  final _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;
  @override
  WindowStateSnapshot get currentWindowState => _state;
  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;
  @override
  Future<int?> acquireNativeHandle() async => 1;
  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {}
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
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

class _BenchPlayerBackend implements PlayerBackend {
  _BenchPlayerBackend() : surfaceHost = _BenchSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  int initializeCalls = 0;

  @override
  PlaybackState get currentState =>
      const PlaybackState(status: PlaybackStatus.idle);
  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;
  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;
  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;
  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    initializeCalls++;
  }
  @override
  Future<void> open(MediaOpenRequest request) async {}
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> togglePlayPause() async {}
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
  Future<void> stop() async {}
  @override
  Future<void> setEngineProperty(String name, String value) async {}
  @override
  Future<String?> getEngineProperty(String name) async => '';
  @override
  Future<void> sendEngineCommand(List<String> command) async {}
  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    if (!_stateController.isClosed) await _stateController.close();
    if (!_telemetryController.isClosed) await _telemetryController.close();
    if (!_logController.isClosed) await _logController.close();
  }
}

class _BenchQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
        QualitySlotSpec(
          slotIndex: 0,
          name: '原画',
          tier: QualityTier.passthrough,
          backend: QualityBackendKind.passthrough,
        ),
      ];
  @override
  int get activeSlot => 0;
  @override
  bool get isFilterAttached => false;
  @override
  bool get isFilterFailed => false;
  @override
  Stream<int> get activeSlotStream => _slotController.stream;
  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;
  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);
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
  }) async =>
      null;
  @override
  Future<void> dispose() async {
    if (!_slotController.isClosed) await _slotController.close();
  }
}

class _BenchDanmakuPipeline implements DanmakuPipeline {
  final _sources = StreamController<List<DanmakuSourceInfo>>.broadcast();
  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _sources.stream;
  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async =>
      DanmakuLoadResult(
        episodeKey: episodeKey,
        sources: const <DanmakuSourceInfo>[],
        totalMergedCount: 0,
        densityBuckets: const <DanmakuDensityBucket>[],
      );
  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) =>
      const <DanmakuComment>[];
  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}
  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}
  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}
  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async =>
      DanmakuSendResult(
        comment: DanmakuComment(
          id: 'bench-0',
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
  @override
  Future<void> clear() async {}
  @override
  Future<void> dispose() async {
    if (!_sources.isClosed) await _sources.close();
  }
}

class _BenchMediaProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'bench';
  @override
  String get displayName => 'Bench';
  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;
  @override
  bool get supportsSearch => false;
  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);
  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);
  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);
  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;
  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
