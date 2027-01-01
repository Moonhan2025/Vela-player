import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_cache_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

void main() {
  group('StartupTimingRecorder', () {
    test('records all 5 milestones once and emits path-free JSON line', () {
      var nowMs = 0;
      final emitted = <String>[];
      final recorder = StartupTimingRecorder(
        elapsedMsProvider: () => nowMs,
        benchEmitter: emitted.add,
      );
      recorder.startMain();

      nowMs = 12;
      recorder.markGateReady(fastPass: true, nativeProbeMs: 1);
      nowMs = 99;
      recorder.markGateReady(fastPass: false, nativeProbeMs: 45);

      nowMs = 28;
      recorder.markAppFirstFrame();

      nowMs = 75;
      recorder.markHomePostersReady();
      expect(emitted, isEmpty);

      nowMs = 388;
      recorder.markSplashFinished();
      recorder.markSplashFinished();

      expect(emitted, hasLength(1));
      final decoded = jsonDecode(emitted.single) as Map<String, Object?>;
      expect(decoded['event'], 'vela_startup_timing');
      expect(decoded['mainStartMs'], 0);
      expect(decoded['gateReadyMs'], 12);
      expect(decoded['appFirstFrameMs'], 28);
      expect(decoded['homePostersReadyMs'], 75);
      expect(decoded['splashFinishedMs'], 388);
      expect(decoded['fastPass'], isTrue);
      expect(decoded['nativeProbeMs'], 1);
      expect(emitted.single.contains('C:\\'), isFalse);
      expect(emitted.single.contains('Users'), isFalse);
    });
  });

  group('StartupEnvCacheStore', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('vela_env_cache_test_');
    });

    tearDown(() {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('round-trips valid record and clear removes cache file', () async {
      final file = File(p.join(tempDir.path, StartupEnvCacheStore.fileName));
      final store = StartupEnvCacheStore(file: file);
      const sig = StartupEnvSignature(
        osBuild: 26100,
        osUbr: 2314,
        gpuDriverFingerprint: 'pci\\ven_10de&dev_2786@32.0.15.6109',
        vulkanLoaderBytes: 1500000,
        vulkanLoaderMtimeMs: 1700000000000,
        libmpvBytes: 64000000,
        libmpvMtimeMs: 1700000001000,
        appVersion: '0.10.5',
      );
      final record = StartupEnvCacheRecord(
        signature: sig,
        verifiedAtUtcIso: DateTime.utc(2026, 12, 7, 10, 0).toIso8601String(),
        lastStatusName: 'ready',
      );

      await store.write(record);
      expect(file.existsSync(), isTrue);

      final loaded = await store.read();
      expect(loaded, isNotNull);
      expect(loaded!.signature, sig);
      expect(loaded.lastStatusName, 'ready');

      await store.clear();
      expect(file.existsSync(), isFalse);
      expect(await store.read(), isNull);
    });

    test('archives truncated JSON or invalid UTF-8 and returns null without throwing', () async {
      final file = File(p.join(tempDir.path, StartupEnvCacheStore.fileName));
      file.writeAsStringSync('{"schemaVersion":1,"payload":{"signature":{');
      final store = StartupEnvCacheStore(file: file);

      expect(await store.read(), isNull);
      expect(File('${file.path}.corrupt.bak').existsSync(), isTrue);

      file.writeAsBytesSync(<int>[0xFF, 0xFE, 0x00, 0x80]);
      expect(await store.read(), isNull);
    });
  });

  group('StartupEnvironmentProbe.readSignature', () {
    const channel = MethodChannel(velaStartupChannelName);
    late Directory runtimeDir;

    setUp(() {
      runtimeDir = Directory.systemTemp.createTempSync('vela_sig_probe_');
      File(p.join(runtimeDir.path, 'libmpv-2.dll'))
          .writeAsBytesSync(<int>[0x4D, 0x5A, 0x00, 0x00]);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      try {
        runtimeDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    testWidgets('returns signature when native signature and DLLs are present, and null when channel fails', (
      WidgetTester tester,
    ) async {
      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final config = VelaRuntimeConfig(
        ajiRuntimeRoot: runtimeDir.path,
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: '',
        danmuApiLauncherPath: '',
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        if (call.method == velaStartupSignatureMethod) {
          return <String, Object?>{
            'osBuild': 26100,
            'osUbr': 2314,
            'gpuDriverFingerprint': 'pci\\ven_10de&dev_2786@32.0.15.6109',
            'elapsedMs': 1,
          };
        }
        return null;
      });

      final result = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: config, appVersion: '0.10.5'),
      );
      expect(result, isNotNull);
      expect(result!.elapsedMs, 1);
      expect(result.signature.osBuild, 26100);
      expect(result.signature.vulkanLoaderBytes, 4);
      expect(result.signature.libmpvBytes, 4);
      expect(result.signature.hasRequiredBinaries, isTrue);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        throw PlatformException(code: 'UNAVAILABLE');
      });
      final failed = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: config),
      );
      expect(failed, isNull);
    });
  });

  group('Boot concurrency & post-first-frame deferral', () {
    test('ensureHistoryLoaded coalesces concurrent calls and defers danmakuBlockRuleStore to warm-up', () async {
      final history = _CountingHistoryStore();
      final tempDir = Directory.systemTemp.createTempSync('vela_ctrl_boot_');
      addTearDown(() {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final blockRuleFile = File(p.join(tempDir.path, 'vela_danmaku_filters.json'))
        ..writeAsStringSync(
          encodeVersionedJsonEnvelope(
            schemaVersion: DanmakuBlockListConfig.currentSchemaVersion,
            payload: DanmakuBlockListConfig(
              rules: const <DanmakuBlockRule>[
                DanmakuBlockRule(id: 'r1', pattern: 'spoiler'),
              ],
            ).toJson(),
          ),
        );
      final blockStore = DanmakuBlockRuleStore(file: blockRuleFile);
      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: _StubPlayerBackend(),
        qualityEngine: _StubQualityEngine(),
        danmakuPipeline: _StubDanmakuPipeline(),
        mediaProvider: _StubMediaProvider(),
        identityResolver: _StubMediaProvider(),
        historyStore: history,
        danmakuBlockRuleStore: blockStore,
      );
      addTearDown(() {
        controller.dispose();
        blockStore.dispose();
      });

      await Future.wait(<Future<void>>[
        controller.ensureHistoryLoaded(),
        controller.ensureHistoryLoaded(),
        controller.initialize(dismissEmptyStartup: () => true),
      ]);

      expect(history.loadCalls, 1);
      // Block rules must NOT block _prepareStartup; they load in warm-up / post-first-frame.
      expect(blockStore.current.rules, isEmpty);

      await controller.ensureBackendWarmedUp();
      expect(blockStore.current.rules, hasLength(1));
    });

    testWidgets('CustomTitleBar defers _checkForUpdate until post-frame callback', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: _StubPlayerBackend(),
        qualityEngine: _StubQualityEngine(),
        danmakuPipeline: _StubDanmakuPipeline(),
        mediaProvider: _StubMediaProvider(),
        identityResolver: _StubMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      var checkCallsAtBuild = -1;
      final checker = _CountingUpdateChecker();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final bar = CustomTitleBar(
                  controller: controller,
                  updateChecker: checker,
                );
                // Recording before post-frame callbacks run.
                checkCallsAtBuild = checker.calls;
                return bar;
              },
            ),
          ),
        ),
      );

      expect(checkCallsAtBuild, 0);
      expect(checker.calls, 1);
    });

    testWidgets('disposing during stalled preparation cancels the budget timer', (tester) async {
      final pending = Completer<void>();
      await tester.pumpWidget(MaterialApp(home: VelaStartupSplash(
        prepareHome: (_) => pending.future,
        onFinished: () => fail('callback after dispose'),
      )));
      await tester.pumpWidget(const SizedBox());
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('VelaStartupSplash caps stalled prepareHome at 250 ms and handles pre-first-frame skip', (
      WidgetTester tester,
    ) async {
      final stalledPrepare = Completer<void>();
      var finished = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: VelaStartupSplash(
            prepareHome: (_) => stalledPrepare.future,
            onFinished: () => finished++,
          ),
        ),
      );
      await tester.pump();

      await tester.pump(const Duration(milliseconds: 250));
      expect(finished, 0);

      await tester.pump(const Duration(milliseconds: 650));
      expect(finished, 1);
      expect(tester.takeException(), isNull);

      // Unmount and mount a fresh splash, then interrupt via skip: true before
      // the 900 ms animation finishes.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      var interruptedFinished = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: VelaStartupSplash(
            skip: false,
            onFinished: () => interruptedFinished++,
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaStartupSplash(
            skip: true,
            onFinished: () => interruptedFinished++,
          ),
        ),
      );
      await tester.pump();
      expect(interruptedFinished, 1);
      await tester.pump(const Duration(milliseconds: 500));
      expect(interruptedFinished, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('Runner lifecycle regression contract', () {
    test('FlutterWindow::OnCreate re-initializes alive_ after Win32Window::Create -> Destroy -> OnDestroy and keeps EnableTransparentBackdrop intact', () {
      final candidatePaths = <String>[
        p.join('windows', 'runner', 'flutter_window.cpp'),
        p.join('apps', 'vela_desktop', 'windows', 'runner', 'flutter_window.cpp'),
      ];
      final cppFile = candidatePaths
          .map(File.new)
          .firstWhere((file) => file.existsSync());
      final source = cppFile.readAsStringSync();

      final onCreateStart = source.indexOf('bool FlutterWindow::OnCreate()');
      final enableBackdropStart =
          source.indexOf('void FlutterWindow::EnableTransparentBackdrop()');
      expect(onCreateStart, isNonNegative);
      expect(enableBackdropStart, greaterThan(onCreateStart));

      final onCreateBody = source.substring(onCreateStart, enableBackdropStart);
      final baseOnCreateIndex = onCreateBody.indexOf('Win32Window::OnCreate()');
      final aliveReinitIndex = onCreateBody.indexOf(
        'alive_ = std::make_shared<std::atomic<bool>>(true);',
      );
      expect(baseOnCreateIndex, isNonNegative);
      expect(
        aliveReinitIndex,
        greaterThan(baseOnCreateIndex),
        reason:
            'Win32Window::Create() calls Destroy() -> OnDestroy() before HWND creation; OnCreate() must issue a fresh alive_ token.',
      );

      expect(
        onCreateBody.contains('EnableTransparentBackdrop();'),
        isTrue,
      );
      expect(
        source.contains('DwmEnableBlurBehindWindow(hwnd, &bb);'),
        isTrue,
      );
      expect(
        source.contains('startup-env: rejected WINDOW_UNAVAILABLE'),
        isTrue,
      );
      expect(
        source.contains('startup-env: PostMessageW failed'),
        isTrue,
      );
    });
  });
}

class _CountingHistoryStore extends LocalWatchHistoryStore {
  _CountingHistoryStore() : super(persistToDisk: false);

  int loadCalls = 0;
  final Completer<void> _gate = Completer<void>();

  @override
  Future<void> load() async {
    loadCalls++;
    if (!_gate.isCompleted) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      _gate.complete();
    } else {
      await _gate.future;
    }
  }
}

class _CountingUpdateChecker extends ReleaseUpdateChecker {
  int calls = 0;

  @override
  Future<VelaReleaseInfo?> checkForUpdate() async {
    calls++;
    return null;
  }
}

class _StubSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  final _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;
  @override
  WindowStateSnapshot get currentWindowState => _state;
  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;
  @override
  Future<int?> acquireNativeHandle() async => 0;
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
    if (!_controller.isClosed) await _controller.close();
  }
}

class _StubPlayerBackend implements PlayerBackend {
  _StubPlayerBackend() : surfaceHost = _StubSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _state = StreamController<PlaybackState>.broadcast();
  final _telemetry = StreamController<PlaybackTelemetry>.broadcast();
  final _log = StreamController<BackendLogEntry>.broadcast();

  @override
  PlaybackState get currentState =>
      const PlaybackState(status: PlaybackStatus.idle);
  @override
  Stream<PlaybackState> get stateStream => _state.stream;
  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetry.stream;
  @override
  Stream<BackendLogEntry> get logStream => _log.stream;
  @override
  Future<void> initialize(PlayerBackendConfig config) async {}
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
    if (!_state.isClosed) await _state.close();
    if (!_telemetry.isClosed) await _telemetry.close();
    if (!_log.isClosed) await _log.close();
  }
}

class _StubQualityEngine implements QualityProfileEngine {
  final _slots = StreamController<int>.broadcast();
  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[];
  @override
  int get activeSlot => 0;
  @override
  bool get isFilterAttached => false;
  @override
  bool get isFilterFailed => false;
  @override
  Stream<int> get activeSlotStream => _slots.stream;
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
    if (!_slots.isClosed) await _slots.close();
  }
}

class _StubDanmakuPipeline implements DanmakuPipeline {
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
          id: 's0',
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

class _StubMediaProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'stub';
  @override
  String get displayName => 'Stub';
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
