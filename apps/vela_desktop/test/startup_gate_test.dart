import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_cache_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_gate.dart';
import 'package:vela_desktop/src/ui/startup_error_page.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

void main() {
  const channel = MethodChannel(velaStartupChannelName);
  late Directory runtimeDir;

  setUp(() {
    runtimeDir = Directory.systemTemp.createTempSync('vela_m3_gate_');
    // A stand-in libmpv so the gate's "file present" check can pass in tests.
    File(p.join(runtimeDir.path, 'libmpv-2.dll'))
        .writeAsBytesSync(<int>[0x4D, 0x5A, 0x00, 0x00]);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    try {
      runtimeDir.deleteSync(recursive: true);
    } catch (_) {
      // Best effort cleanup of the test scratch directory.
    }
  });

  testWidgets(
    'failed pre-flight shows an opaque error page and never initializes the controller',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      _installStartupHandler(() => _blockedPayload());

      final controller = _newRecordingController(runtimeDir);
      var shellBuilds = 0;

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          readyBuilder: (_) {
            shellBuilds++;
            return MaterialApp(
              home: VelaShellPage(controller: controller),
            );
          },
        ),
      );

      // Frame 0 must already be the opaque waiting cover (no desktop bleed).
      expect(find.byType(StartupProbeWaitingPage), findsOneWidget);
      expect(
        tester
            .widget<Material>(
              find.byKey(const Key('startup-probe-waiting-page')),
            )
            .color,
        const Color(0xFF0D0D0D),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(
        tester.widget<Material>(find.byKey(const Key('startup-error-page'))).color,
        const Color(0xFF0D0D0D),
      );
      expect(
        tester.getSize(find.byKey(const Key('startup-error-page'))),
        const Size(1280, 720),
      );
      expect(find.text('缺少 Vulkan 运行库（vulkan-1.dll）'), findsOneWidget);

      // The shell (and therefore controller.initialize) must never be built.
      expect(shellBuilds, 0);
      expect(controller.initializeCalls, 0);
      expect(find.byType(VelaShellPage), findsNothing);
      // No "continue anyway" escape hatch.
      expect(find.textContaining('强行继续'), findsNothing);
      expect(find.textContaining('仍然继续'), findsNothing);

      // The top strip keeps the frameless window draggable.
      await tester.drag(
        find.byKey(const Key('startup-drag-strip')),
        const Offset(0, 80),
      );
      // Let the double-tap recognizer's timeout expire before teardown.
      await tester.pump(const Duration(milliseconds: 350));
      expect(controller.beginWindowDragCalls, 1);

      // Exit closes the native window instead of starting the player.
      await tester.tap(find.text('退出'));
      await tester.pump();
      expect(controller.closeWindowCalls, 1);
      expect(controller.initializeCalls, 0);
    },
  );

  testWidgets(
    'passed pre-flight builds the shell and initializes the controller once',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      _installStartupHandler(() => _healthyPayload());

      final controller = _newRecordingController(runtimeDir);
      var shellBuilds = 0;

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          readyBuilder: (_) {
            shellBuilds++;
            return MaterialApp(
              home: VelaShellPage(controller: controller),
            );
          },
        ),
      );

      expect(find.byType(StartupProbeWaitingPage), findsOneWidget);

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(StartupErrorPage), findsNothing);
      expect(find.byType(VelaShellPage), findsOneWidget);
      expect(shellBuilds, 1);
      expect(controller.initializeCalls, 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'retry re-runs the probe and only initializes after a passing result',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      var healthy = false;
      _installStartupHandler(
        () => healthy ? _healthyPayload() : _blockedPayload(),
      );

      final controller = _newRecordingController(runtimeDir);
      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          readyBuilder: (_) => MaterialApp(
            home: VelaShellPage(controller: controller),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(controller.initializeCalls, 0);

      healthy = true;
      await tester.tap(find.text('重新检测'));
      // The probe resolves in a microtask, so the waiting cover is transient;
      // what matters is that the retry re-evaluates and only then boots.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(StartupErrorPage), findsNothing);
      expect(find.byType(VelaShellPage), findsOneWidget);
      expect(controller.initializeCalls, 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'optimistic fast-pass enters ready immediately and clears cache + blocks if background probe fails with vulkanNoDevice, keeping controller alive for retry',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final cacheFile =
          File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName));
      final cacheStore = StartupEnvCacheStore(file: cacheFile);
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

      var fullProbeCompleter = Completer<Map<String, Object?>>();
      var sigCalls = 0;
      var fullProbeCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        if (call.method == velaStartupSignatureMethod) {
          sigCalls++;
          return <String, Object?>{
            'osBuild': 26100,
            'osUbr': 2314,
            'gpuDriverFingerprint': 'pci\\ven_10de&dev_2786@32.0.15.6109',
            'elapsedMs': 1,
          };
        }
        if (call.method == velaStartupProbeMethod) {
          fullProbeCalls++;
          return fullProbeCompleter.future;
        }
        return null;
      });

      final initialSig = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: controller.runtimeConfig),
      );
      expect(initialSig, isNotNull);
      await tester.runAsync(
        () => cacheStore.write(
          StartupEnvCacheRecord(
            signature: initialSig!.signature,
            verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
            lastStatusName: 'ready',
          ),
        ),
      );
      expect(cacheFile.existsSync(), isTrue);

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          cacheStore: cacheStore,
          probe: probe,
          disposeController: false,
          readyBuilder: (_) => VelaDesktopApp(
            controller: controller,
            disposeController: false,
          ),
        ),
      );

      // Fast-pass resolves before fullProbeCompleter completes.
      for (var i = 0;
          i < 20 && find.byType(VelaDesktopApp).evaluate().isEmpty;
          i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(find.byType(StartupProbeWaitingPage), findsNothing);
      expect(find.byType(VelaDesktopApp), findsOneWidget);
      expect(fullProbeCalls, 0);
      await tester.pump();
      expect(fullProbeCalls, 1);
      expect(sigCalls, 2);

      // Background probe now fails with vulkanNoDevice!
      fullProbeCompleter.complete(_noDevicePayload());
      for (var i = 0;
          i < 20 && find.byType(StartupErrorPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }

      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(find.text('Vulkan 未发现可用显卡'), findsOneWidget);
      for (var i = 0; i < 20 && cacheFile.existsSync(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      }
      expect(cacheFile.existsSync(), isFalse);
      expect(controller.disposeCalls, 0);

      // User fixes driver and taps retry; full probe passes and mounts shell cleanly.
      fullProbeCompleter = Completer<Map<String, Object?>>()
        ..complete(_healthyPayload());
      await tester.tap(find.text('重新检测'));
      for (var i = 0;
          i < 20 && find.byType(VelaDesktopApp).evaluate().isEmpty;
          i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(StartupErrorPage), findsNothing);
      expect(find.byType(VelaDesktopApp), findsOneWidget);
      expect(fullProbeCalls, 2);
      expect(controller.disposeCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'background verification resolving after StartupGate dispose causes zero exceptions',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final cacheStore = StartupEnvCacheStore(
        file: File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName)),
      );
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

      final bgCompleter = Completer<Map<String, Object?>>();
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
        if (call.method == velaStartupProbeMethod) {
          return bgCompleter.future;
        }
        return null;
      });

      final initialSig = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: controller.runtimeConfig),
      );
      await tester.runAsync(
        () => cacheStore.write(
          StartupEnvCacheRecord(
            signature: initialSig!.signature,
            verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
            lastStatusName: 'ready',
          ),
        ),
      );

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          cacheStore: cacheStore,
          probe: probe,
          readyBuilder: (_) => const ColoredBox(color: Color(0xFF0D0D0D)),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }

      // Unmount StartupGate while background probe is still in flight.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      bgCompleter.complete(_noDevicePayload());
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'fast-pass cache read error fails closed to blocking probe and enters ready',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final rawCacheFile =
          File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName))
            ..writeAsStringSync('{}');
      final throwingCacheStore = StartupEnvCacheStore(
        file: _ThrowingCacheFile(rawCacheFile, throwOnRead: true),
      );
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

      var fullProbeCalls = 0;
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
        if (call.method == velaStartupProbeMethod) {
          fullProbeCalls++;
          return _healthyPayload();
        }
        return null;
      });

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          cacheStore: throwingCacheStore,
          probe: probe,
          disposeController: false,
          readyBuilder: (_) => MaterialApp(
            home: VelaShellPage(controller: controller),
          ),
        ),
      );

      for (var i = 0;
          i < 20 && find.byType(VelaShellPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }

      expect(tester.takeException(), isNull);
      expect(find.byType(StartupProbeWaitingPage), findsNothing);
      expect(find.byType(StartupErrorPage), findsNothing);
      expect(find.byType(VelaShellPage), findsOneWidget);
      expect(fullProbeCalls, 1);
      expect(controller.initializeCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'unexpected probe exception transitions to StartupErrorPage and retry recovers',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

      var shouldThrow = true;
      var probeCalls = 0;
      final probe = _ThrowingStartupProbe(
        vulkanLoaderPath: vulkanFile.path,
        onProbe: () async {
          probeCalls++;
          if (shouldThrow) {
            throw StateError('unexpected native probe crash');
          }
          return StartupEnvironmentSnapshot.fromNative(
            _healthyPayload(),
            libmpvPath: p.join(runtimeDir.path, 'libmpv-2.dll'),
            libmpvBytes: 4,
          );
        },
      );

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          probe: probe,
          disposeController: false,
          readyBuilder: (_) => MaterialApp(
            home: VelaShellPage(controller: controller),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull);
      expect(find.byType(StartupProbeWaitingPage), findsNothing);
      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(find.text('启动检测异常'), findsOneWidget);
      expect(find.textContaining('unexpected native probe crash'), findsOneWidget);
      expect(controller.initializeCalls, 0);
      expect(probeCalls, 1);

      shouldThrow = false;
      await tester.tap(find.text('重新检测'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull);
      expect(find.byType(StartupErrorPage), findsNothing);
      expect(find.byType(VelaShellPage), findsOneWidget);
      expect(probeCalls, 2);
      expect(controller.initializeCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'background verification exception after fast-pass clears cache and blocks to StartupErrorPage',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final cacheFile =
          File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName));
      final cacheStore = StartupEnvCacheStore(file: cacheFile);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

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

      final bgCompleter = Completer<StartupEnvironmentSnapshot>();
      final probe = _ThrowingStartupProbe(
        vulkanLoaderPath: vulkanFile.path,
        onProbe: () => bgCompleter.future,
      );

      final initialSig = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: controller.runtimeConfig),
      );
      expect(initialSig, isNotNull);
      await tester.runAsync(
        () => cacheStore.write(
          StartupEnvCacheRecord(
            signature: initialSig!.signature,
            verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
            lastStatusName: 'ready',
          ),
        ),
      );
      expect(cacheFile.existsSync(), isTrue);

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          cacheStore: cacheStore,
          probe: probe,
          disposeController: false,
          readyBuilder: (_) => MaterialApp(
            home: VelaShellPage(controller: controller),
          ),
        ),
      );

      for (var i = 0;
          i < 20 && find.byType(VelaShellPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(find.byType(VelaShellPage), findsOneWidget);
      await tester.pump();

      bgCompleter.completeError(StateError('background probe explosion'));
      for (var i = 0;
          i < 20 && find.byType(StartupErrorPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }

      expect(tester.takeException(), isNull);
      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(find.textContaining('background probe explosion'), findsOneWidget);
      for (var i = 0; i < 20 && cacheFile.existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      expect(cacheFile.existsSync(), isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'background verification still blocks to StartupErrorPage when cacheStore.clear throws',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final vulkanFile = File(p.join(runtimeDir.path, 'vulkan-1.dll'))
        ..writeAsBytesSync(<int>[0x4D, 0x5A, 0x01, 0x02]);
      final cacheFile =
          File(p.join(runtimeDir.path, StartupEnvCacheStore.fileName));
      final writerStore = StartupEnvCacheStore(file: cacheFile);
      final throwingClearStore = StartupEnvCacheStore(
        file: _ThrowingCacheFile(cacheFile, throwOnDelete: true),
      );
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: vulkanFile.path);
      final controller = _newRecordingController(runtimeDir);
      addTearDown(controller.dispose);

      final bgCompleter = Completer<Map<String, Object?>>();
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
        if (call.method == velaStartupProbeMethod) {
          return bgCompleter.future;
        }
        return null;
      });

      final initialSig = await tester.runAsync(
        () => probe.readSignature(runtimeConfig: controller.runtimeConfig),
      );
      await tester.runAsync(
        () => writerStore.write(
          StartupEnvCacheRecord(
            signature: initialSig!.signature,
            verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
            lastStatusName: 'ready',
          ),
        ),
      );

      await tester.pumpWidget(
        StartupGate(
          controller: controller,
          cacheStore: throwingClearStore,
          probe: probe,
          disposeController: false,
          readyBuilder: (_) => MaterialApp(
            home: VelaShellPage(controller: controller),
          ),
        ),
      );

      for (var i = 0;
          i < 20 && find.byType(VelaShellPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(find.byType(VelaShellPage), findsOneWidget);

      bgCompleter.complete(_noDevicePayload());
      for (var i = 0;
          i < 20 && find.byType(StartupErrorPage).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }

      expect(tester.takeException(), isNull);
      expect(find.byType(StartupErrorPage), findsOneWidget);
      expect(find.text('Vulkan 未发现可用显卡'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}

Map<String, Object?> _noDevicePayload() {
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
      'physicalDeviceCount': 0,
      'error': '',
      'elapsedMs': 18,
    },
  };
}

void _installStartupHandler(Map<String, Object?> Function() payload) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    const MethodChannel(velaStartupChannelName),
    (MethodCall call) async {
      if (call.method == velaStartupProbeMethod) {
        return payload();
      }
      return null;
    },
  );
}

_RecordingController _newRecordingController(Directory runtimeDir) {
  final surfaceHost = _FakeSurfaceHost();
  final backend = _FakePlayerBackend(surfaceHost);
  final media = _FakeMediaSourceProvider();
  return _RecordingController(
    config: VelaRuntimeConfig(
      ajiRuntimeRoot: runtimeDir.path,
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    ),
    backend: backend,
    quality: _FakeQualityEngine(),
    danmaku: _FakeDanmakuPipeline(),
    media: media,
    history: LocalWatchHistoryStore(persistToDisk: false),
  );
}

Map<String, Object?> _healthyPayload() {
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
      'physicalDeviceCount': 1,
      'error': '',
      'elapsedMs': 33,
    },
  };
}

Map<String, Object?> _blockedPayload() {
  return <String, Object?>{
    'os': <String, Object?>{
      'productName': 'Windows 10 Pro',
      'displayVersion': '22H2',
      'major': 10,
      'minor': 0,
      'build': 19045,
      'ubr': 3803,
      'architecture': 'x64',
    },
    'gpuAdapters': <Object?>[],
    'vulkan': <String, Object?>{
      'loaderFound': false,
      'loaderPath': '',
      'loaderApiVersion': '',
      'icds': <Object?>[],
      'instanceCreated': false,
      'vkResult': 0,
      'vkResultValid': false,
      'vkResultName': '',
      'deviceEnumerationOk': false,
      'physicalDeviceCount': 0,
      'error': 'vulkan-1.dll 无法加载',
      'elapsedMs': 1,
    },
  };
}

/// Records the boot contract: `initialize()` may only run once the shell is
/// actually mounted, and the window buttons must reach the native host.
class _RecordingController extends VelaPlayerController {
  _RecordingController({
    required VelaRuntimeConfig config,
    required PlayerBackend backend,
    required QualityProfileEngine quality,
    required DanmakuPipeline danmaku,
    required _FakeMediaSourceProvider media,
    required LocalWatchHistoryStore history,
  }) : super(
          runtimeConfig: config,
          playerBackend: backend,
          qualityEngine: quality,
          danmakuPipeline: danmaku,
          mediaProvider: media,
          identityResolver: media,
          historyStore: history,
        );

  int initializeCalls = 0;
  int beginWindowDragCalls = 0;
  int closeWindowCalls = 0;
  int disposeCalls = 0;

  @override
  void dispose() {
    disposeCalls++;
    super.dispose();
  }

  @override
  Future<void> initialize({
    List<String> startupArgs = const <String>[],
    bool Function()? dismissEmptyStartup,
  }) async {
    initializeCalls++;
  }

  @override
  Future<void> beginWindowDrag() async {
    beginWindowDragCalls++;
  }

  @override
  Future<void> closeWindow() async {
    closeWindowCalls++;
  }
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final StreamController<WindowStateSnapshot> _controller =
      StreamController<WindowStateSnapshot>.broadcast();
  final WindowStateSnapshot _state = const WindowStateSnapshot();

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
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend(this.surfaceHost);

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController =
      StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController =
      StreamController<BackendLogEntry>.broadcast();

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
    if (!_stateController.isClosed) {
      await _stateController.close();
    }
    if (!_telemetryController.isClosed) {
      await _telemetryController.close();
    }
    if (!_logController.isClosed) {
      await _logController.close();
    }
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final StreamController<int> _slotController = StreamController<int>.broadcast();
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
        QualitySlotSpec(
          slotIndex: 0,
          name: '直通',
          tier: QualityTier.passthrough,
          backend: QualityBackendKind.passthrough,
        ),
      ];

  @override
  int get activeSlot => _slot;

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
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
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
  }) async =>
      null;

  @override
  Future<void> dispose() async {
    if (!_slotController.isClosed) {
      await _slotController.close();
    }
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
          id: 'self-0',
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
    if (!_sourcesController.isClosed) {
      await _sourcesController.close();
    }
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

class _ThrowingStartupProbe extends StartupEnvironmentProbe {
  const _ThrowingStartupProbe({
    super.vulkanLoaderPath,
    required this.onProbe,
  });

  final Future<StartupEnvironmentSnapshot> Function() onProbe;

  @override
  Future<StartupEnvironmentSnapshot> probe({
    VelaRuntimeConfig? runtimeConfig,
  }) =>
      onProbe();
}

class _ThrowingCacheFile implements File {
  _ThrowingCacheFile(
    this._delegate, {
    this.throwOnRead = false,
    this.throwOnDelete = false,
  });

  final File _delegate;
  final bool throwOnRead;
  final bool throwOnDelete;

  @override
  String get path => _delegate.path;

  @override
  File get absolute => _delegate.absolute;

  @override
  Directory get parent => _delegate.parent;

  @override
  Future<bool> exists() => _delegate.exists();

  @override
  Future<Uint8List> readAsBytes() async {
    if (throwOnRead) {
      throw StateError('simulated cache read failure');
    }
    return _delegate.readAsBytes();
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (throwOnDelete) {
      throw StateError('simulated cache delete failure');
    }
    return _delegate.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
