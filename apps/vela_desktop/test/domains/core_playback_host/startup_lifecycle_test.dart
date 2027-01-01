import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';

import '../../control_center_ui_test.dart' as fake;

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

class _DelayedHost extends fake.ControlCenterFakeSurfaceHost {
  final reply = Completer<int?>();
  int requests = 0;
  bool disposed = false;

  @override
  Future<int?> acquireNativeHandle() {
    requests++;
    return reply.future;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

class _Platform extends mk.PlatformPlayer {
  _Platform() : super(configuration: const mk.PlayerConfiguration()) {
    for (final controller in [
      playingController, bufferingController, completedController,
      positionController, durationController, bufferController,
      volumeController, tracksController, trackController, logController,
    ]) {
      controller.onListen = () {
        listeners++;
        if (listeners == 1) onFirstListen?.call();
      };
      controller.onCancel = () => cancelled++;
    }
  }

  int listeners = 0;
  void Function()? onFirstListen;
  int cancelled = 0;
  int releases = 0;
  final ready = Completer<int>();

  @override
  Future<int> get handle => ready.future;

  @override
  Future<void> dispose() async {
    releases++;
    await super.dispose();
  }
}

class _PlanB extends LibmpvPlanBPlayerBackend {
  _PlanB(_DelayedHost host) : super(surfaceHost: host);
  final platform = _Platform();
  int players = 0;
  void Function()? onCreate;

  @override
  void initializeMediaKit(String? path) {}

  @override
  mk.Player createPlayer(mk.PlayerConfiguration configuration) {
    players++;
    final player = mk.Player(platformPlayer: platform);
    onCreate?.call();
    return player;
  }
}

VelaPlayerController _player(PlayerBackend backend, [_Web? web]) {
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
    testWidgets('RT2-12 late wid after shutdown update=$update', (tester) async {
      final host = _DelayedHost();
      final backend = _PlanB(host);
      final player = _player(backend);
      var warmed = false;
      var stopped = false;
      unawaited(player.initialize().then((_) => warmed = true));
      await tester.pump();
      expect(host.requests, 1);
      if (update) {
        addTearDown(player.dispose);
        unawaited(player.shutdownForUpdate().then((_) => stopped = true));
      } else {
        player.dispose();
      }
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(warmed, isTrue);
      if (update) expect(stopped, isTrue);
      expect(host.disposed, isTrue);
      host.reply.complete(4222);
      await tester.pump();
      expect((backend.players, backend.platform.listeners), (0, 0));
      expect(player.initialized, isFalse);
    });
  }

  testWidgets('RT2-12 close cancels creation before the drain expires', (tester) async {
    final host = _DelayedHost();
    final backend = _PlanB(host);
    final player = _player(backend);
    addTearDown(player.dispose);
    var warmed = false;
    var closed = false;
    unawaited(player.initialize().then((_) => warmed = true));
    await tester.pump();
    expect(host.requests, 1);
    unawaited(player.closeWindow().then((_) => closed = true));
    await tester.pump();
    expect(warmed, isTrue);
    expect(closed, isFalse);
    expect(host.disposed, isFalse);
    host.reply.complete(4222);
    await tester.pump();
    expect(closed, isTrue);
    expect((backend.players, backend.platform.listeners), (0, 0));
  });

  group('Plan B active video output', () {
    late _PlanB backend;
    late Map<String, String> props;
    final writes = <String>[];
    var current = true;
    setUp(() {
      current = true;
      writes.clear();
      backend = _PlanB(_DelayedHost());
      props = {
        'vo-configured': 'yes', 'current-vo': 'gpu-next',
        'video-out-params/w': '640', 'video-out-params/h': '360',
        'eof-reached': 'no',
      };
    });

    Future<void> retain({bool video = true, String? cancelAt, bool fail = false,
        bool endOnConfig = false}) =>
        LibmpvPlanBPlayerBackend.retainVideoOutput(backend, video, () => current, (key) async {
          if (key == cancelAt) current = false;
          if (key == 'vo-configured' && endOnConfig) props['eof-reached'] = 'yes';
          return key == 'force-window' ? 'yes' : props[key] ?? '';
        }, (key, value) async {
          writes.add('$key=$value');
          if (cancelAt == 'write') current = false;
          if (fail) throw StateError('property unavailable');
        });

    Future<Future<void> Function(String)> watch() async {
      late Future<void> Function(String) configured;
      await backend.bindTargetPeak(PlayerBackendConfig.windowsPlanB(), (name, callback) async {
        if (name == 'vo-configured') configured = callback;
      });
      return configured;
    }

    test('late VO configuration retains the first video once without reopening', () async {
      final configured = await watch();
      props['vo-configured'] = 'no';
      await retain();
      expect(writes, isEmpty);
      props['vo-configured'] = 'yes';
      await Future.wait([configured('yes'), configured('yes')]);
      await pumpEventQueue();
      expect(writes, ['force-window=yes']);
    });

    test('a queued VO notification cannot outlive cancellation or EOF', () async {
      final configured = await watch();
      props['vo-configured'] = 'no';
      await retain();
      props['vo-configured'] = 'yes';
      final notification = configured('yes');
      backend.cancelPendingOpen();
      await notification;
      await configured('yes');
      await pumpEventQueue();
      expect(writes, isEmpty);
      props['vo-configured'] = 'no';
      await retain();
      props['vo-configured'] = 'yes';
      props['eof-reached'] = 'yes';
      await configured('yes');
      await pumpEventQueue();
      expect(writes, isEmpty);
    });

    test('no idle, audio-only, ended or invalid output can create a window', () async {
      await retain(video: false);
      for (final change in {
        'vo-configured': 'no', 'current-vo': 'null',
        'video-out-params/w': '0', 'video-out-params/h': '',
        'eof-reached': 'yes',
      }.entries) {
        final saved = props[change.key]!;
        props[change.key] = change.value;
        await retain();
        props[change.key] = saved;
      }
      expect(writes, isEmpty);
      await retain();
      await retain();
      expect(writes, ['force-window=yes']);
    });

    test('end during the VO check leaves retention for the next live video', () async {
      await retain(endOnConfig: true);
      expect(writes, isEmpty);
      props['eof-reached'] = 'no';
      await retain();
      expect(writes, ['force-window=yes']);
    });

    test('stale generation before or during each read sends no pin', () async {
      current = false;
      await retain();
      for (final key in props.keys) {
        current = true;
        await retain(cancelAt: key);
        expect(current, isFalse, reason: key);
      }
      expect(writes, isEmpty);
      current = true;
      await retain();
      expect(writes, ['force-window=yes']);
    });

    test('replacement during property write does not repeat on next file', () async {
      await retain(cancelAt: 'write');
      expect(current, isFalse);
      current = true;
      await retain();
      expect(writes, ['force-window=yes']);
    });

    test('failed retention remains optional and belongs to one backend', () async {
      await retain(fail: true);
      await retain();
      expect(writes, ['force-window=yes']);
      backend = _PlanB(_DelayedHost());
      await retain();
      expect(writes, ['force-window=yes', 'force-window=yes']);
    });
  });

  test('RT2-12 dispose during creation releases the unregistered player', () async {
    final host = _DelayedHost()..reply.complete(4222);
    final backend = _PlanB(host);
    late Future<void> closing;
    backend.onCreate = () => closing = backend.dispose();
    backend.platform.ready.complete(1);
    await backend.initialize(PlayerBackendConfig.windowsPlanB());
    await closing;
    expect(backend.players, 1);
    expect(backend.platform.listeners, 0);
    expect(backend.platform.releases, 1);
  });

  test('RT2-12 dispose while waiting on player.handle detaches exactly once', () async {
    final host = _DelayedHost()..reply.complete(4222);
    final backend = _PlanB(host);
    final starting = backend.initialize(PlayerBackendConfig.windowsPlanB());
    await Future<void>.delayed(Duration.zero);
    expect(backend.platform.listeners, greaterThan(0));
    final closing = backend.dispose();
    backend.platform.ready.complete(1);
    await Future.wait([starting, closing, backend.dispose()]);
    expect(backend.platform.cancelled, backend.platform.listeners);
    expect(backend.platform.releases, 1);
  });

  test('RT2-12 synchronous disposal in onListen prevents later subscriptions', () async {
    final host = _DelayedHost()..reply.complete(4222);
    final backend = _PlanB(host);
    late Future<void> closing;
    backend.platform.onFirstListen = () => closing = backend.dispose();
    backend.platform.ready.complete(1);
    await backend.initialize(PlayerBackendConfig.windowsPlanB());
    await closing;
    expect(backend.platform.listeners, 1);
    expect(backend.platform.cancelled, 1);
    expect(backend.platform.releases, 1);
  });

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
