import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';

import 'control_center_ui_test.dart' as fake;

class _ForwardSink implements SingleInstanceStartupService {
  @override
  Future<void> dispatch(SingleInstanceLaunchPayload payload) async {}
}

class _Backend extends fake.ControlCenterFakePlayerBackend {
  int starts = 0;
  void move(bool value) => (surfaceHost as fake.ControlCenterFakeSurfaceHost)
      .emitWindowState(WindowStateSnapshot(isInSizeMove: value));
  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    starts++;
  }
}

class _WindowsBackend extends _Backend {
  final _host = Win32PlanBSurfaceHost();
  @override
  Win32PlanBSurfaceHost get surfaceHost => _host;
}

class _Web extends StreamWebViewSniffer {
  int starts = 0;
  @override
  Future<void> prewarm() async {
    starts++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

VelaPlayerController _player(_Backend backend, [_Web? web]) {
  final media = fake.ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    startupService: _ForwardSink(),
    runtimeConfig: fake.kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: fake.ControlCenterFakeQualityEngine(),
    danmakuPipeline: fake.ControlCenterFakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    streamWebViewSniffer: web,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final update in [true, false]) {
    testWidgets('RT-06 cancel active GPU warmup on update=$update before late reply', (tester) async {
      const channel = MethodChannel('vela/plan_b_surface');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final gate = Completer<Object?>();
      var probes = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getGpuDiagnostics') {
          probes++;
          return gate.future;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final backend = _WindowsBackend();
      final player = _player(backend);
      addTearDown(player.dispose);
      var done = false;
      final warm = player.initialize().then((_) => done = true);
      await tester.pump();
      expect(probes, 1);
      final closing = update ? player.shutdownForUpdate() : player.closeWindow();
      await tester.pump();
      final beforeReply = done;
      gate.complete([]);
      await Future.wait<void>([warm, closing]);
      expect(beforeReply, isTrue);
      expect(backend.starts, 0);
    });
  }
  test('RT-06 physical worker survives invalidation until its handle signals', () {
    final source = File('windows/runner/flutter_window.cpp').readAsStringSync();
    expect(source.contains('WaitForSingleObject'), isTrue);
    expect(source.contains('probe_deadline_'), isTrue);
    expect(source.contains('probe_rerun_'), isTrue);
  });
  for (final close in [true, false]) {
    testWidgets('RT-06 hanging GPU channel completes on close=$close or deadline', (tester) async {
      const channel = MethodChannel('vela/plan_b_surface');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final gate = Completer<Object?>();
      messenger.setMockMethodCallHandler(channel, (_) => gate.future);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final host = Win32PlanBSurfaceHost();
      addTearDown(host.dispose);
      var finished = false;
      final pending = host.queryGpuAdapters().then((value) => finished = value.isEmpty);
      await tester.pump();
      if (close) await host.dispose();
      await tester.pump(close ? Duration.zero : const Duration(seconds: 6));
      final beforeReply = finished;
      gate.complete([]);
      await pending;
      expect(beforeReply, isTrue);
    });
  }
  test(
    'GPU requests share worker dispatch with owned results and recovery',
    () {
      final source = File('windows/runner/flutter_window.cpp')
          .readAsStringSync();
      expect(source.contains('new StartupEnvProbePayload'), isFalse);
      expect(source.contains('std::weak_ptr<ProbeDispatchState>'), isTrue);
      expect(source.contains('kProbeRecoveryTimerId'), isTrue);
      expect(source.contains('last_emitted_in_size_move_'), isTrue);
    },
  );
  test('older runner and late query cannot overwrite a newer push', () async {
    const channel = MethodChannel('vela/plan_b_surface');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final pending = Completer<Object?>();
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'getWid' ? 1 : pending.future,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final host = Win32PlanBSurfaceHost();
    addTearDown(host.dispose);
    final acquiring = host.acquireNativeHandle();
    await Future<void>.delayed(Duration.zero);
    Future<void> push(Map<String, bool> state) =>
        messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(
            MethodCall('onWindowStateChanged', state),
          ),
          null,
        );
    await push({'isInSizeMove': true});
    pending.complete(<String, bool>{});
    await acquiring;
    expect(host.currentWindowState.isInSizeMove, isTrue);
    await push({});
    expect(host.currentWindowState.isInSizeMove, isFalse);
  });
  testWidgets(
    'drag exit needs quiet time and concurrent idle requests share initialization',
    (tester) async {
      final backend = _Backend()..move(true);
      final player = _player(backend);
      addTearDown(player.dispose);
      final first = player.ensureBackendWarmedUp();
      expect(player.ensureBackendWarmedUp(), same(first));
      await tester.pump();
      backend.move(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 249));
      expect(backend.starts, 0);
      backend.move(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 4750));
      expect(backend.starts, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(backend.starts, 1);
      await first;
    },
  );
  testWidgets(
    'real request preempts a pending idle request and shares its future',
    (tester) async {
      final backend = _Backend()..move(true);
      final player = _player(backend);
      addTearDown(player.dispose);
      final first = player.ensureBackendWarmedUp();
      await tester.pump();
      expect(backend.starts, 0);
      expect(player.initialize(), same(first));
      await tester.pump();
      expect(backend.starts, 1);
      await first;
    },
  );
  testWidgets('dispose completes waiting without initializing', (tester) async {
    final backend = _Backend()..move(true);
    final player = _player(backend);
    final first = player.ensureBackendWarmedUp();
    await tester.pump();
    player.dispose();
    await first;
    await tester.pump(const Duration(seconds: 6));
    expect(backend.starts, 0);
  });
  testWidgets('IPC preemption filters empty and unsupported arguments', (
    tester,
  ) async {
    final backend = _Backend()..move(true);
    final player = _player(backend);
    addTearDown(player.dispose);
    final first = player.ensureBackendWarmedUp();
    player.dispatchForwardedLaunch(SingleInstanceLaunchPayload([]));
    player.dispatchForwardedLaunch(SingleInstanceLaunchPayload(['note.txt']));
    await tester.pump();
    expect(backend.starts, 0);
    player.dispatchForwardedLaunch(
      SingleInstanceLaunchPayload(['episode.mkv']),
    );
    await tester.pump();
    expect(backend.starts, 1);
    await first;
  });

  testWidgets('shutdown releases both idle admissions before the deadline', (
    tester,
  ) async {
    final backend = _Backend()..move(true);
    final web = _Web();
    final player = _player(backend, web);
    addTearDown(player.dispose);
    final warm = player.ensureBackendWarmedUp();
    final browser = player.prewarmWebView();
    await tester.pump();
    final shutdown = player.shutdownForUpdate();
    await tester.pump();
    await Future.wait([warm, browser, shutdown]);
    expect(backend.starts, 0);
    expect(web.starts, 0);
  });

  testWidgets('WebView deadline starts at the original two-second trigger', (
    tester,
  ) async {
    final backend = _Backend()..move(true);
    final web = _Web();
    final player = _player(backend, web);
    addTearDown(player.dispose);
    WebViewPrewarmScheduler()
      ..schedule(player.prewarmWebView)
      ..schedule(player.prewarmWebView);
    await tester.pump(const Duration(milliseconds: 6999));
    expect(web.starts, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(web.starts, 1);
  });

  for (final cancel in [true, false]) {
    testWidgets('WebView waits through drag, cancel after timer = $cancel', (
      tester,
    ) async {
      final backend = _Backend()..move(true);
      final web = _Web();
      final player = _player(backend, web);
      addTearDown(player.dispose);
      final scheduler = WebViewPrewarmScheduler()
        ..schedule(player.prewarmWebView);
      await tester.pump(const Duration(seconds: 2));
      expect(web.starts, 0);
      if (cancel) scheduler.cancel();
      backend.move(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 249));
      expect(web.starts, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(web.starts, cancel ? 0 : 1);
    });
  }
}
