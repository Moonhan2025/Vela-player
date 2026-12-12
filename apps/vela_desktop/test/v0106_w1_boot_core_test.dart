import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/vela_loading_indicator.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_cache_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_gate.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/startup_error_page.dart';
import 'package:vela_desktop/src/ui/vela_brand_mark.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

void main() {
  const startupChannel = MethodChannel(velaStartupChannelName);

  group('StartupProbeWaitingPage & StartupErrorPage Material/copy polish', () {
    testWidgets(
      'StartupProbeWaitingPage stays pure #0D0D0D for 350ms, then fades in jargon-free prompt with zero yellow underline',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          const MaterialApp(home: StartupProbeWaitingPage()),
        );

        final waitingMaterial = tester.widget<Material>(
          find.byKey(const Key('startup-probe-waiting-page')),
        );
        expect(waitingMaterial.color, const Color(0xFF0D0D0D));
        expect(find.byType(Text), findsNothing);
        expect(find.byType(VelaLoadingIndicator), findsNothing);

        await tester.pump(const Duration(milliseconds: 349));
        expect(find.byType(Text), findsNothing);
        expect(find.byType(VelaLoadingIndicator), findsNothing);

        await tester.pump(const Duration(milliseconds: 1));
        expect(find.byType(VelaLoadingIndicator), findsOneWidget);
        expect(find.text('正在准备播放环境…'), findsOneWidget);
        expect(find.textContaining('Plan B'), findsNothing);
        expect(find.textContaining('Vulkan 运行库'), findsNothing);

        await tester.pump(const Duration(milliseconds: 200));
        final textElement = tester.element(find.text('正在准备播放环境…'));
        final inheritedStyle = DefaultTextStyle.of(textElement).style;
        expect(
          inheritedStyle.decoration == null ||
              inheritedStyle.decoration == TextDecoration.none,
          isTrue,
        );
      },
    );

    testWidgets(
      'StartupProbeWaitingPage unmounting before 350ms cancels timer cleanly',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          const MaterialApp(home: StartupProbeWaitingPage()),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'StartupErrorPage uses Material root without yellow underlines and strips Plan B jargon',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = createControlCenterTestControllerForBoot();
        addTearDown(controller.dispose);

        const snapshot = StartupEnvironmentSnapshot(
          status: StartupStatus.vulkanInstanceFailed,
          vulkan: VulkanProbeResult(
            loaderFound: true,
            vkResult: -3,
            vkResultName: 'VK_ERROR_INITIALIZATION_FAILED',
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: StartupErrorPage(
              controller: controller,
              snapshot: snapshot,
              onRetry: () async {},
            ),
          ),
        );

        final errorMaterial = tester.widget<Material>(
          find.byKey(const Key('startup-error-page')),
        );
        expect(errorMaterial.color, const Color(0xFF0D0D0D));
        expect(find.textContaining('Plan B'), findsNothing);

        for (final element in find.byType(Text).evaluate()) {
          final style = DefaultTextStyle.of(element).style;
          expect(
            style.decoration == null || style.decoration == TextDecoration.none,
            isTrue,
          );
        }
      },
    );

    test(
      'startupCopyFor contains zero Plan B jargon while StartupDiagnosticsSummary preserves diagnostic fields',
      () {
        for (final status in StartupStatus.values) {
          final copy = startupCopyFor(status);
          expect(copy.title.toLowerCase(), isNot(contains('plan b')));
          expect(copy.detail.toLowerCase(), isNot(contains('plan b')));
          for (final hint in copy.hints) {
            expect(hint.toLowerCase(), isNot(contains('plan b')));
          }
        }

        const snapshot = StartupEnvironmentSnapshot(
          status: StartupStatus.ready,
          libmpvPath: r'C:\Vela\libmpv-2.dll',
          libmpvBytes: 1024,
        );
        final summary = StartupDiagnosticsSummary.compose(
          snapshot: snapshot,
          planBLogTail: '[12:00:00] ok',
          danmuApiLogTail: '[12:00:01] ok',
        );
        expect(summary, contains('libmpv-2.dll:'));
        expect(summary, contains('Vulkan loader:'));
        expect(summary, contains('Vulkan ICD:'));
        expect(summary, contains('vela_planb.log'));
        expect(summary, contains('vela_danmu_api.log'));
      },
    );
  });

  group('StartupGate deferred background verification', () {
    late Directory runtimeDir;

    setUp(() {
      runtimeDir = Directory.systemTemp.createTempSync('vela_v0106_gate_');
      File(p.join(runtimeDir.path, 'libmpv-2.dll'))
          .writeAsBytesSync(<int>[0x4D, 0x5A, 0x00, 0x00]);
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(startupChannel, null);
      try {
        runtimeDir.deleteSync(recursive: true);
      } catch (_) {}
    });

    Future<({
      StartupEnvCacheStore cacheStore,
      StartupEnvironmentProbe probe,
      File cacheFile,
      VelaPlayerController controller,
      _RecordingBackend backend,
    })> prepareFastPassHarness({
      required Future<Map<String, Object?>> Function() onFullProbe,
      required VoidCallback onSigCalled,
    }) async {
      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final cacheFile =
          File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName));
      final cacheStore = StartupEnvCacheStore(file: cacheFile);
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final backend = _RecordingBackend();
      final media = ControlCenterFakeMediaProvider();
      final controller = VelaPlayerController(
        runtimeConfig: VelaRuntimeConfig(
          ajiRuntimeRoot: runtimeDir.path,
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
        identityResolver: media,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        settingsStore: AppSettingsStore(persistToDisk: false),
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(startupChannel, (MethodCall call) async {
        if (call.method == velaStartupSignatureMethod) {
          onSigCalled();
          return <String, Object?>{
            'osBuild': 26100,
            'osUbr': 2314,
            'gpuDriverFingerprint': 'pci\\ven_10de&dev_2786@32.0.15.6109',
            'elapsedMs': 1,
          };
        }
        if (call.method == velaStartupProbeMethod) {
          return onFullProbe();
        }
        return null;
      });

      final sig = await probe.readSignature(
        runtimeConfig: controller.runtimeConfig,
      );
      await cacheStore.write(
        StartupEnvCacheRecord(
          signature: sig!.signature,
          verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
          lastStatusName: 'ready',
        ),
      );
      return (
        cacheStore: cacheStore,
        probe: probe,
        cacheFile: cacheFile,
        controller: controller,
        backend: backend,
      );
    }

    testWidgets(
      'fast-pass does not invoke probe before ready shell first frame, then dispatches once after endOfFrame',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var probeCalls = 0;
        final harness = await tester.runAsync(
          () => prepareFastPassHarness(
            onSigCalled: () {},
            onFullProbe: () async {
              probeCalls++;
              return _healthyNativePayload();
            },
          ),
        );
        addTearDown(harness!.controller.dispose);

        await tester.pumpWidget(
          StartupGate(
            controller: harness.controller,
            cacheStore: harness.cacheStore,
            probe: harness.probe,
            readyBuilder: (_) => const MaterialApp(
              home: ColoredBox(
                key: Key('ready-shell-marker'),
                color: Color(0xFF0D0D0D),
              ),
            ),
          ),
        );

        for (var i = 0;
            i < 20 &&
                find.byKey(const Key('ready-shell-marker')).evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }

        // First frame of ready shell has painted, background probe is still deferred.
        expect(find.byKey(const Key('ready-shell-marker')), findsOneWidget);
        expect(probeCalls, 0);

        // Next frame finishes endOfFrame and dispatches background probe once.
        await tester.pump();
        expect(probeCalls, 1);

        // Extra pumps never dispatch a duplicate background probe.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(probeCalls, 1);
      },
    );

    testWidgets(
      'opening media before endOfFrame flushes pending verification immediately without double-dispatch',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var probeCalls = 0;
        final harness = await tester.runAsync(
          () => prepareFastPassHarness(
            onSigCalled: () {},
            onFullProbe: () async {
              probeCalls++;
              return _healthyNativePayload();
            },
          ),
        );
        addTearDown(harness!.controller.dispose);

        await tester.pumpWidget(
          StartupGate(
            controller: harness.controller,
            cacheStore: harness.cacheStore,
            probe: harness.probe,
            readyBuilder: (_) => const MaterialApp(
              home: ColoredBox(
                key: Key('ready-shell-marker'),
                color: Color(0xFF0D0D0D),
              ),
            ),
          ),
        );

        for (var i = 0;
            i < 20 &&
                find.byKey(const Key('ready-shell-marker')).evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        expect(probeCalls, 0);

        // Trigger media open before endOfFrame completes.
        final openFuture = harness.controller.openMediaItem(
          const MediaItem(
            id: 'ep1',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Ep 1',
            locator: 'ep1.mkv',
          ),
          showToast: false,
        );
        expect(probeCalls, 1);
        await tester.runAsync(() => openFuture);

        // Completing subsequent frames must NOT re-trigger background probe.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(probeCalls, 1);
      },
    );

    testWidgets(
      'disposing StartupGate before endOfFrame cancels pending verification cleanly',
      (WidgetTester tester) async {
        var probeCalls = 0;
        final harness = await tester.runAsync(
          () => prepareFastPassHarness(
            onSigCalled: () {},
            onFullProbe: () async {
              probeCalls++;
              return _healthyNativePayload();
            },
          ),
        );
        addTearDown(harness!.controller.dispose);

        await tester.pumpWidget(
          StartupGate(
            controller: harness.controller,
            cacheStore: harness.cacheStore,
            probe: harness.probe,
            readyBuilder: (_) => const MaterialApp(
              home: ColoredBox(
                key: Key('ready-shell-marker'),
                color: Color(0xFF0D0D0D),
              ),
            ),
          ),
        );

        for (var i = 0;
            i < 20 &&
                find.byKey(const Key('ready-shell-marker')).evaluate().isEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        expect(probeCalls, 0);

        // Unmount before endOfFrame runs.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(probeCalls, 0);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('skipStartupSplash 0ms bypass & persistence', () {
    test('AppSettingsStore and VelaPlayerController persist skipStartupSplash', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('vela_skip_splash_store_');
      addTearDown(() => tempDir.delete(recursive: true));
      final path = p.join(tempDir.path, 'vela_settings.json');

      final store = AppSettingsStore(stateFilePath: path);
      addTearDown(store.dispose);
      final controller = createControlCenterTestControllerForBoot(
        settingsStore: store,
      );
      addTearDown(controller.dispose);

      expect(store.skipStartupSplash, isFalse);
      expect(store.effectiveSkipStartupSplash, isFalse);

      await controller.setSkipStartupSplash(true);
      expect(store.skipStartupSplash, isTrue);
      expect(store.effectiveSkipStartupSplash, isTrue);
      expect(
        controller.runtimePreferencesListenable.value.skipStartupSplash,
        isTrue,
      );

      final reloaded = AppSettingsStore(stateFilePath: path);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.skipStartupSplash, isTrue);
      expect(reloaded.effectiveSkipStartupSplash, isTrue);
    });

    testWidgets(
      'VelaShellPage skips VelaStartupSplash at 0ms when skipStartupSplash is true before mount',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _RecordingBackend();
        final settings = AppSettingsStore(persistToDisk: false);
        await settings.setSkipStartupSplash(true);
        final controller = createControlCenterTestControllerForBoot(
          backend: backend,
          settingsStore: settings,
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(home: VelaShellPage(controller: controller)),
        );

        expect(find.byType(VelaStartupSplash), findsNothing);
        final homeMark = find.descendant(
          of: find.byType(EmptyStageHome),
          matching: find.byType(VelaBrandMark),
        );
        expect(homeMark, findsOneWidget);
        final opacity = tester.widget<Opacity>(
          find.ancestor(of: homeMark, matching: find.byType(Opacity)).first,
        );
        expect(opacity.opacity, 1.0);
        // Frame 1 does not synchronously run backend init before endOfFrame.
        expect(backend.initializeCalls, 0);

        await tester.pump();
        expect(backend.initializeCalls, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'VelaShellPage immediately finishes splash when AppSettingsStore.load resolves with skipStartupSplash=true after mount',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tempDir = Directory.systemTemp.createTempSync('vela_async_skip_splash_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final settingsPath = p.join(tempDir.path, 'vela_settings.json');
        await tester.runAsync(() async {
          final writer = AppSettingsStore(stateFilePath: settingsPath);
          await writer.setSkipStartupSplash(true);
          writer.dispose();
        });

        final settings = AppSettingsStore(stateFilePath: settingsPath);
        final backend = _RecordingBackend();
        final controller = createControlCenterTestControllerForBoot(
          backend: backend,
          settingsStore: settings,
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(home: VelaShellPage(controller: controller)),
        );

        // Wait for async settings load to notify runtimePreferencesListenable.
        for (var i = 0;
            i < 20 && find.byType(VelaStartupSplash).evaluate().isNotEmpty;
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }

        expect(find.byType(VelaStartupSplash), findsNothing);
        for (var i = 0; i < 20 && backend.initializeCalls == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        expect(backend.initializeCalls, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'VelaShellPage skips splash via effectiveReduceMotion even when skipStartupSplash is false',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final settings = AppSettingsStore(persistToDisk: false);
        await settings.setLowMemoryMode(true);
        expect(settings.skipStartupSplash, isFalse);
        expect(settings.effectiveSkipStartupSplash, isTrue);

        final controller = createControlCenterTestControllerForBoot(
          settingsStore: settings,
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(home: VelaShellPage(controller: controller)),
        );
        expect(find.byType(VelaStartupSplash), findsNothing);
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });

  group('VelaPlayerController.setSubDelay & resetSubDelay', () {
    test('clamps [-30, 30], updates sub-delay property, ignores non-finite, and resets to 0', () async {
      final backend = _RecordingBackend();
      final controller = createControlCenterTestControllerForBoot(
        backend: backend,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.openMediaItem(
        const MediaItem(
          id: 'ep1',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Ep 1',
          locator: 'ep1.mkv',
        ),
        showToast: false,
      );

      await controller.setSubDelay(1.25);
      expect(controller.subDelaySecondsListenable.value, 1.25);
      expect(backend.engineProperties['sub-delay'], '1.25');

      await controller.setSubDelay(99.0);
      expect(controller.subDelaySecondsListenable.value, 30.0);
      expect(backend.engineProperties['sub-delay'], '30.0');

      await controller.setSubDelay(-99.0);
      expect(controller.subDelaySecondsListenable.value, -30.0);
      expect(backend.engineProperties['sub-delay'], '-30.0');

      await controller.setSubDelay(double.nan);
      expect(controller.subDelaySecondsListenable.value, -30.0);

      await controller.resetSubDelay();
      expect(controller.subDelaySecondsListenable.value, 0.0);
      expect(backend.engineProperties['sub-delay'], '0.0');
    });
  });
}

VelaPlayerController createControlCenterTestControllerForBoot({
  PlayerBackend? backend,
  AppSettingsStore? settingsStore,
}) {
  final media = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend ?? _RecordingBackend(),
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: settingsStore ?? AppSettingsStore(persistToDisk: false),
  );
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  int initializeCalls = 0;
  final Map<String, String> engineProperties = <String, String>{};

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    initializeCalls++;
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    engineProperties[name] = value;
  }
}

Map<String, Object?> _healthyNativePayload() {
  return <String, Object?>{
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
      'physicalDeviceCount': 2,
      'error': '',
      'elapsedMs': 12,
    },
  };
}
