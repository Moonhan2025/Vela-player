import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/player_startup_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_cache_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_gate.dart';
import '../../control_center_ui_test.dart' as fake;

class _Interrupted extends fake.ControlCenterFakePlayerBackend {
  final first = Completer<void>(), pending = Completer<void>();
  @override
  Future<void> open(MediaOpenRequest request) {
    if (!first.isCompleted) {
      first.complete();
      return pending.future;
    }
    return super.open(request);
  }
}

void main() {
  const channel = MethodChannel(velaStartupChannelName);
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late Directory runtime;
  late VelaPlayerController controller;
  late ValueNotifier<bool> lost;
  late _Interrupted backend;
  final resume = Completer<bool>();
  late List<bool> probes, admissions, retries;
  Completer<void>? full;
  var fail = false;
  var returns = 0;

  setUp(() {
    full = null;
    fail = false;
    returns = 0;
    probes = [];
    admissions = [];
    retries = [];
    lost = ValueNotifier(false);
    runtime = Directory.systemTemp.createTempSync('vela_worker_gate_');
    File('${runtime.path}/libmpv-2.dll').writeAsBytesSync([77, 90]);
    backend = _Interrupted();
    PlayerStartupCoordinator.workers[backend] = (
      unavailable: () => lost.value,
      wait: () {
        backend.pending.completeError(StateError('replaced'));
        return resume.future;
      },
      cancel: () {},
      confirm: (_, _) {},
      ended: (_) {},
      bind: (_) {},
    );
    controller = VelaPlayerController(
      runtimeConfig: VelaRuntimeConfig(
        ajiRuntimeRoot: runtime.path, animejanaiConfPath: '', defaultHwdec: 'nvdec',
        defaultMediaDir: '', danmuApiEndpoint: '', danmuApiLauncherPath: '',
      ),
      playerBackend: backend,
      qualityEngine: fake.ControlCenterFakeQualityEngine(),
      danmakuPipeline: fake.ControlCenterFakeDanmakuPipeline(),
      mediaProvider: fake.ControlCenterFakeMediaProvider(),
      identityResolver: fake.ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    messenger.setMockMethodCallHandler(channel, (request) async {
      if (request.method == velaStartupSignatureMethod) {
        return {
          'osBuild': 26100, 'osUbr': 2314, 'elapsedMs': 1,
          'gpuDriverFingerprint': r'pci\ven_10de&dev_2786@32.0.15.6109',
        };
      }
      if (request.method != velaStartupProbeMethod) return null;
      probes.add(request.arguments is Map && request.arguments['playbackCompatibility'] == true);
      if (full != null) await full!.future;
      if (fail) throw PlatformException(code: 'PROBE_FAILED');
      return {
        'os': {'productName': 'Windows', 'build': 26100},
        'gpuAdapters': [{'description': 'GPU', 'active': true}],
        'vulkan': {
          'loaderFound': true, 'instanceCreated': true, 'vkResultValid': true,
          'vkResult': 0, 'deviceEnumerationOk': true, 'physicalDeviceCount': 1,
          'icds': [{'name': 'display.json'}],
        },
      };
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    controller.dispose();
    lost.dispose();
    runtime.deleteSync(recursive: true);
  });

  Future<void> show(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(StartupGate(
      controller: controller,
      workerLost: lost,
      admitPlayback: admissions.add,
      abandonPlayback: () async {
        returns++;
        lost.value = false;
      },
      retryPlayback: ({required bool compatibility}) async {
        retries.add(compatibility);
        if (compatibility) lost.value = false;
        return compatibility;
      },
      readyBuilder: (_) => const Directionality(textDirection: TextDirection.ltr, child: Text('library')),
    ));
    await tester.pumpAndSettle();
  }

  test('B advances before releasing interrupted non-queue A', () async {
    MediaItem episode(int n) => MediaItem(
      id: '$n', providerId: 'fake', kind: MediaSourceKind.localFile,
      displayTitle: 'Episode $n', locator: 'episode$n.mp4',
    );
    await controller.initialize();
    final a = controller.openMediaItem(episode(1));
    await backend.first.future.timeout(const Duration(seconds: 3));
    lost.value = true;
    final b = controller.openMediaItem(episode(2));
    await pumpEventQueue();
    expect(backend.pending.isCompleted, isTrue);
    expect(controller.activeToast?.title, isNot('打开媒体失败'));
    lost.value = false;
    resume.complete(true);
    await Future.wait([a, b]).timeout(const Duration(seconds: 3));
    expect(controller.currentItem?.locator, 'episode2.mp4');
    expect(controller.mediaVisible, isTrue);
  });

  testWidgets('default preflight, admission and explicit retry all isolate Overwolf', (tester) async {
    await show(tester);
    expect(probes, [true]);
    expect(admissions, [true]);
    await controller.settingsStore.setAllowOverwolfOverlay(true);
    lost.value = true;
    await tester.pumpAndSettle();
    expect(find.text('恢复默认并重试'), findsNothing);
    expect(retries, isEmpty);
    await tester.tap(find.text('正常重试'));
    await tester.pumpAndSettle();
    expect(probes, [true, true]);
    expect(retries, [true]);
    expect(controller.settingsStore.allowOverwolfOverlay.value, isTrue);
    expect(controller.settingsStore.isolateOverwolf, isTrue);
    lost.value = true;
    await tester.pumpAndSettle();
    expect(find.text('正常重试'), findsOneWidget);
    expect(retries, [true]);
  });

  for (final allow in [false, true]) {
    testWidgets('cached shell awaits actual worker probe with opt-in $allow', (tester) async {
      await controller.settingsStore.setAllowOverwolfOverlay(allow);
      final file = File('${runtime.path}/vulkan-1.dll')..writeAsBytesSync([77, 90]);
      final probe = StartupEnvironmentProbe(vulkanLoaderPath: file.path);
      late StartupEnvCacheStore cache;
      await tester.runAsync(() async {
        final sig = await probe.readSignature(runtimeConfig: controller.runtimeConfig);
        cache = StartupEnvCacheStore(directory: runtime);
        await cache.write(StartupEnvCacheRecord(
          signature: sig!.signature,
          verifiedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
          lastStatusName: 'ready',
        ));
      });
      full = Completer<void>();
      const shell = ValueKey('shell');
      await tester.pumpWidget(StartupGate(
        controller: controller, probe: probe, cacheStore: cache,
        admitPlayback: admissions.add,
        readyBuilder: (_) => const SizedBox(key: shell),
      ));
      for (var i = 0; i < 20 && probes.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(find.byKey(shell), findsOneWidget);
      expect(admissions, isEmpty);
      expect(probes, [!allow]);
      await controller.settingsStore.setAllowOverwolfOverlay(!allow);
      full!.complete();
      await tester.pumpAndSettle();
      expect(admissions, [!allow]);
      // Drain the write in the same widget zone as the background probe.
      StartupEnvCacheRecord? saved;
      unawaited(cache.read().then((record) { saved = record; }));
      for (var i = 0; i < 20 && saved == null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(saved?.lastStatusName, 'ready');
    });
  }

  testWidgets('blocked safe start can only re-probe with the same protection', (tester) async {
    fail = true;
    await show(tester);
    expect(probes, [true]);
    expect(admissions, isEmpty);
    expect(find.text('恢复默认并重试'), findsNothing);
    fail = false;
    await tester.tap(find.text('重新检测'));
    await tester.pumpAndSettle();
    expect(probes, [true, true]);
    expect(admissions, [true]);
  });

  testWidgets('opt-in may restore safety without waiting for shell recovery', (tester) async {
    final settings = controller.settingsStore;
    await settings.setAllowOverwolfOverlay(true);
    final recovery = Completer<void>();
    settings.startupRecovery = recovery.future;
    fail = true;
    await show(tester);
    expect(probes, [false]);
    expect(admissions, isEmpty);
    fail = false;
    await tester.tap(find.text('恢复默认并重试'));
    await tester.pumpAndSettle();
    expect(probes, [false, true]);
    expect(admissions, [true]);
    expect(settings.isolateOverwolf, isTrue);
    recovery.complete();
    await tester.pumpAndSettle();
    expect(settings.allowOverwolfOverlay.value, isFalse);
  });

  testWidgets('explicit opt-in still needs real preflight and manual recovery', (tester) async {
    await controller.settingsStore.setAllowOverwolfOverlay(true);
    fail = true;
    await show(tester);
    expect(probes, [false]);
    expect(admissions, isEmpty);
    expect(find.text('library'), findsNothing);
    expect(find.textContaining('Overwolf'), findsOneWidget);
    fail = false;
    await tester.tap(find.text('恢复默认并重试'));
    await tester.pumpAndSettle();
    expect(probes, [false, true]);
    expect(admissions, [true]);
    expect(find.text('library'), findsOneWidget);
    lost.value = true;
    await tester.pumpAndSettle();
    expect(find.text('恢复默认并重试'), findsNothing);
    expect(find.text('返回首页'), findsOneWidget);
  });

  testWidgets('retry requires a new probe and one explicit choice per mode', (tester) async {
    await controller.settingsStore.setAllowOverwolfOverlay(true);
    await show(tester);
    expect(admissions, [false]);
    lost.value = true;
    await tester.pumpAndSettle();
    expect(find.text('播放进程已停止'), findsOneWidget);
    expect(probes, [false]);
    expect(retries, isEmpty);
    await tester.tap(find.text('正常重试'));
    await tester.pumpAndSettle();
    expect(find.text('正常重试'), findsNothing);
    await tester.tap(find.text('恢复默认并重试'));
    await tester.pumpAndSettle();
    expect(probes, [false, false, true]);
    expect(retries, [false, true]);
    expect(admissions, [false]);
    expect(find.text('播放进程已停止'), findsNothing);
    expect(find.text('library'), findsOneWidget);
  });

  testWidgets('failed compatibility preflight never starts playback and allows return', (tester) async {
    await controller.settingsStore.setAllowOverwolfOverlay(true);
    await show(tester);
    lost.value = true;
    fail = true;
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复默认并重试'));
    await tester.pumpAndSettle();
    expect(probes, [false, true]);
    expect(retries, isEmpty);
    expect(find.text('恢复默认并重试'), findsNothing);
    await tester.tap(find.text('返回首页'));
    await tester.pumpAndSettle();
    expect(returns, 1);
    expect(find.text('播放进程已停止'), findsNothing);
  });
}
