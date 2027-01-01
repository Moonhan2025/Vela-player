import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/control_center/diagnostics_pane.dart';
import 'package:vela_desktop/src/ui/control_center/playback_settings_pane.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

const _searchResponse = '{"animes":[{"animeId":1,"animeTitle":"Vela"}]}';
const _commentResponse = '[{"timestampMs":1000,"text":"Episode one"}]';

void main() {
  test('server entry probes the nested layout first and falls back to flat',
      () async {
    final root = await Directory.systemTemp.createTemp('vela_sidecar_entry_');
    addTearDown(() => root.delete(recursive: true));

    final nested = File(p.join(root.path, 'danmu_api', 'server.js'));
    await nested.create(recursive: true);
    final nestedEntry = await resolveSidecarServerEntry(root.path);
    expect(nestedEntry?.serverEntry, nested.path);
    expect(nestedEntry?.workingDirectory, root.path);

    await nested.delete();
    await Directory(p.join(root.path, 'danmu_api')).delete();
    final flat = File(p.join(root.path, 'server.js'));
    await flat.create(recursive: true);
    final flatEntry = await resolveSidecarServerEntry(root.path);
    expect(flatEntry?.serverEntry, flat.path);
    expect(flatEntry?.workingDirectory, root.path);

    expect(
      await resolveSidecarServerEntry(p.join(root.path, 'missing')),
      isNull,
    );
  });
  test('an injected playback policy stays cold until playback is explicitly active', () async {
    final sidecar = _SidecarFixture();
    final pipeline = sidecar.pipeline(
      settings: AppSettingsStore(persistToDisk: false),
    );
    addTearDown(pipeline.dispose);

    expect(await pipeline.ensureSidecarAvailable(), isFalse);
    expect(sidecar.requests, isEmpty);
    await pipeline.updatePlaybackActivity(
      mediaActive: true,
      danmakuEnabled: true,
    );
    expect(await pipeline.ensureSidecarAvailable(), isTrue);
  });

  test('cold empty stage is idle; playback starts one child and reaps it after five minutes', () async {
    final sidecar = _SidecarFixture();
    final pipeline = sidecar.pipeline();
    addTearDown(pipeline.dispose);
    final states = <SidecarLifecycleState>[];
    final subscription = pipeline.sidecarStateChanges.listen(states.add);
    addTearDown(subscription.cancel);

    await pipeline.updatePlaybackActivity(
      mediaActive: false,
      danmakuEnabled: true,
    );
    sidecar.clock.advance(const Duration(minutes: 6));
    expect(sidecar.client.state, SidecarLifecycleState.idle);
    expect(sidecar.requests, isEmpty);
    expect(sidecar.processes, isEmpty);

    await pipeline.updatePlaybackActivity(
      mediaActive: true,
      danmakuEnabled: true,
    );
    expect(
      await Future.wait(
        List.generate(3, (_) => pipeline.ensureSidecarAvailable()),
      ),
      everyElement(isTrue),
    );
    final process = sidecar.processes.single;
    sidecar.clock.advance(const Duration(minutes: 4, seconds: 59));
    expect(process.signals, isEmpty);
    sidecar.clock.advance(const Duration(seconds: 1));
    expect(sidecar.client.state, SidecarLifecycleState.stopped);
    await pumpEventQueue();
    expect(process.stdinClosed, isTrue);
    expect(process.signals, isEmpty);
    expect(states, [
      SidecarLifecycleState.starting,
      SidecarLifecycleState.running,
      SidecarLifecycleState.stopped,
    ]);
  });

  test('low memory skips automatic network and reaps manual work after sixty seconds', () async {
    final settings = AppSettingsStore(persistToDisk: false);
    await settings.setLowMemoryMode(true);
    final sidecar = _SidecarFixture();
    final pipeline = sidecar.pipeline(settings: settings);
    addTearDown(pipeline.dispose);

    await pipeline.updatePlaybackActivity(
      mediaActive: true,
      danmakuEnabled: true,
    );
    expect(await pipeline.ensureSidecarAvailable(), isFalse);
    expect(await pipeline.fetchSidecarComments(1), isEmpty);
    expect(sidecar.requests, isEmpty);
    expect(sidecar.processes, isEmpty);
    expect(await pipeline.searchSidecarAnime('Vela'), hasLength(1));
    expect(sidecar.client.state, SidecarLifecycleState.running);

    final process = sidecar.processes.single;
    sidecar.clock.advance(const Duration(seconds: 59));
    expect(process.signals, isEmpty);
    sidecar.clock.advance(const Duration(seconds: 1));
    await pumpEventQueue();
    expect(process.stdinClosed, isTrue);
  });

  test(
    'external service survives disabling, idle time and client disposal',
    () async {
      final externalProcess = _FakeProcess();
      addTearDown(externalProcess.exit);
      final sidecar = _SidecarFixture()..external = externalProcess;
      final pipeline = sidecar.pipeline();
      addTearDown(pipeline.dispose);

      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: true,
      );
      expect(await pipeline.ensureSidecarAvailable(), isTrue);
      expect(sidecar.client.state, SidecarLifecycleState.external);
      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: false,
      );
      sidecar.clock.advance(const Duration(minutes: 10));
      expect(sidecar.client.state, SidecarLifecycleState.external);
      await pipeline.dispose();
      expect(sidecar.client.state, SidecarLifecycleState.stopped);
      expect(sidecar.processes, isEmpty);
      expect(externalProcess.signals, isEmpty);
    },
  );

  test(
    'reaping lets the owned Node child close its service before any OS kill',
    () async {
      final sidecar = _SidecarFixture();
      addTearDown(sidecar.client.dispose);
      expect(await sidecar.client.ensureSidecarAvailable(), isTrue);
      final process = sidecar.processes.single;

      await sidecar.client.stop();
      expect(process.stdinClosed, isTrue);
      expect(process.signals, isEmpty);
      expect(process.isAlive, isFalse);
    },
  );

  test('closing during Process.start reaps the late handle before disposal completes', () async {
    final sidecar = _SidecarFixture()..pendingStart = Completer<Process?>();
    final pipeline = sidecar.pipeline();
    addTearDown(pipeline.dispose);

    final starting = pipeline.ensureSidecarAvailable();
    await sidecar.startInvoked.future;
    expect(sidecar.client.state, SidecarLifecycleState.starting);
    final closing = pipeline.dispose();
    final process = _FakeProcess();
    sidecar.pendingStart!.complete(process);
    await closing;

    expect(await starting, isFalse);
    expect(await sidecar.client.ensureSidecarAvailable(), isFalse);
    expect(process.stdinClosed, isTrue);
    expect(process.signals, isEmpty);
    expect(sidecar.client.state, SidecarLifecycleState.stopped);
  });

  test(
    'rapid episode switches keep a single startup and disabling reaps it',
    () async {
      final sidecar = _SidecarFixture()..pendingStart = Completer<Process?>();
      final pipeline = sidecar.pipeline();
      addTearDown(pipeline.dispose);

      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: true,
      );
      // M3 Ruling 1A: updatePlaybackActivity does not unconditionally spawn;
      // an explicit demand starts the sidecar and rapid switches share it.
      expect(sidecar.startedCount, 0);
      final first = pipeline.ensureSidecarAvailable();
      await sidecar.startInvoked.future;
      await pipeline.loadLocalOnly(episodeKey: 'episode-one');
      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: true,
      );
      await pipeline.loadLocalOnly(episodeKey: 'episode-two');
      final next = pipeline.ensureSidecarAvailable();
      final process = _FakeProcess();
      sidecar.processes.add(process);
      sidecar.pendingStart!.complete(process);

      expect(await first, isTrue);
      expect(await next, isTrue);
      expect(sidecar.startedCount, 1);
      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: false,
      );
      expect(process.stdinClosed, isTrue);
      expect(sidecar.client.state, SidecarLifecycleState.stopped);
    },
  );

  testWidgets('forced fallback targets only the unresponsive owned child', (
    tester,
  ) async {
    final sidecar = _SidecarFixture();
    addTearDown(sidecar.client.dispose);
    expect(await sidecar.client.ensureSidecarAvailable(), isTrue);
    final process = sidecar.processes.single..exitOnEof = false;
    final external = _FakeProcess();
    sidecar.external = external;

    final reap = sidecar.client.stop();
    await tester.pump(const Duration(seconds: 3));
    await reap;
    expect(process.signals, [ProcessSignal.sigkill]);
    expect(external.signals, isEmpty);
    expect(external.stdinClosed, isFalse);
    expect(await sidecar.client.ensureSidecarAvailable(), isTrue);
    expect(sidecar.client.state, SidecarLifecycleState.external);
  });

  testWidgets('a killed child that never exits cannot wedge stop()', (
    tester,
  ) async {
    final process = _FakeProcess()
      ..exitOnEof = false
      ..exitOnKill = false;
    var started = false;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://sidecar.test',
      httpClient: MockClient((_) async => http.Response('[]', 503)),
      probePort: () async => started,
      startProcess: () async {
        started = true;
        return process;
      },
    );
    addTearDown(client.dispose);
    addTearDown(process.exit);

    expect(await client.ensureSidecarAvailable(), isTrue);
    var completed = false;
    final stopping = client.stop().then((_) => completed = true);
    await tester.pump(const Duration(seconds: 3));
    expect(process.signals, [ProcessSignal.sigkill]);
    expect(completed, isFalse);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(completed, isTrue);
    await stopping;
  });

  test('a search during idle reap waits for exit and starts exactly one replacement', () async {
    final sidecar = _SidecarFixture();
    final pipeline = sidecar.pipeline();
    addTearDown(pipeline.dispose);
    expect(await pipeline.ensureSidecarAvailable(), isTrue);
    final previous = sidecar.processes.single..exitOnEof = false;
    addTearDown(previous.exit);

    sidecar.clock.advance(const Duration(minutes: 5));
    final searchA = pipeline.searchSidecarAnime('Vela');
    final searchB = pipeline.searchSidecarAnime('Vela');
    expect(sidecar.processes, hasLength(1));
    previous.exit();

    expect(await Future.wait([searchA, searchB]), everyElement(hasLength(1)));
    expect(sidecar.processes, hasLength(2));
    expect(previous.stdinClosed, isTrue);
    expect(previous.signals, isEmpty);
    expect(sidecar.processes.last.signals, isEmpty);
  });

  test('returning home cancels a search queued behind idle reap', () async {
    final sidecar = _SidecarFixture();
    final pipeline = sidecar.pipeline();
    addTearDown(pipeline.dispose);
    await pipeline.updatePlaybackActivity(
      mediaActive: true,
      danmakuEnabled: true,
    );
    expect(await pipeline.ensureSidecarAvailable(), isTrue);
    final process = sidecar.processes.single..exitOnEof = false;
    addTearDown(process.exit);

    sidecar.clock.advance(const Duration(minutes: 5));
    final search = pipeline.searchSidecarAnime('Vela');
    final cleared = pipeline.clear();
    process.exit();
    await cleared;

    expect(await search, isEmpty);
    expect(sidecar.processes, hasLength(1));
  });

  test('a manual fetch completing after the next episode cannot publish old comments', () async {
    final sidecar = _SidecarFixture()
      ..pendingComments = Completer<http.Response>();
    final pipeline = sidecar.pipeline();
    addTearDown(pipeline.dispose);
    await pipeline.loadLocalOnly(episodeKey: 'episode-one');
    final bind = pipeline.bindSidecarEpisode(
      episodeKey: 'episode-one',
      episodeId: 1,
      label: '第 1 集',
    );
    await sidecar.commentRequested.future;

    await pipeline.loadLocalOnly(episodeKey: 'episode-two');
    sidecar.pendingComments!.complete(http.Response(_commentResponse, 200));
    await bind;
    expect(pipeline.mergedComments, isEmpty);
    expect(pipeline.lastMatchedEpisodeId, isNull);
  });

  test(
    'enabling low memory while matching fences off the subsequent HTTP fetch',
    () async {
      final settings = AppSettingsStore(persistToDisk: false);
      final sidecar = _SidecarFixture()
        ..pendingMatch = Completer<http.Response>();
      final pipeline = sidecar.pipeline(settings: settings);
      addTearDown(pipeline.dispose);
      await pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: true,
      );
      expect(await pipeline.ensureSidecarAvailable(), isTrue);
      final matching = pipeline.matchSidecarEpisode(fileName: 'Vela.mp4');
      await sidecar.matchRequested.future;
      await settings.setLowMemoryMode(true);
      await pipeline.refreshRuntimePreferences();
      sidecar.pendingMatch!.complete(
        http.Response(
          '{"isMatched":true,"matches":[{"episodeId":1,"animeTitle":"Vela","episodeTitle":"First"}]}',
          200,
        ),
      );
      expect(await matching, isNull);
      expect(
        sidecar.requests.where((path) => path.contains('/comment/')),
        isEmpty,
      );
    },
  );

  test(
    'progressive loads reuse only the already cached pool in low memory',
    () async {
      final settings = AppSettingsStore(persistToDisk: false);
      final sidecar = _SidecarFixture();
      final pipeline = sidecar.pipeline(settings: settings);
      addTearDown(pipeline.dispose);
      await pipeline.loadLocalOnly(episodeKey: 'episode-one');
      await pipeline.bindSidecarEpisode(
        episodeKey: 'episode-one',
        episodeId: 1,
        label: '第 1 集',
      );
      expect(pipeline.mergedComments.single.text, 'Episode one');
      await settings.setLowMemoryMode(true);
      await pipeline.refreshRuntimePreferences();
      sidecar.requests.clear();

      await pipeline.loadLocalOnly(episodeKey: 'episode-two');
      expect(pipeline.mergedComments, isEmpty);
      await pipeline.loadLocalOnly(episodeKey: 'episode-one');
      expect(pipeline.mergedComments.single.text, 'Episode one');
      expect(sidecar.requests, isEmpty);
    },
  );

  test(
    'a legacy playback caller can start again after returning home',
    () async {
      final sidecar = _SidecarFixture();
      final pipeline = sidecar.pipeline();
      addTearDown(pipeline.dispose);
      expect(await pipeline.ensureSidecarAvailable(), isTrue);
      await pipeline.clear();
      expect(await pipeline.ensureSidecarAvailable(), isTrue);
      expect(sidecar.processes, hasLength(2));
    },
  );

  test(
    'manual HTTP traffic keeps the owned child until a new idle window passes',
    () async {
      final settings = AppSettingsStore(persistToDisk: false);
      await settings.setLowMemoryMode(true);
      final sidecar = _SidecarFixture()
        ..pendingComments = Completer<http.Response>();
      final pipeline = sidecar.pipeline(settings: settings);
      addTearDown(pipeline.dispose);
      final bind = pipeline.bindSidecarEpisode(
        episodeKey: 'episode-one',
        episodeId: 1,
        label: '第 1 集',
      );
      await sidecar.commentRequested.future;
      final process = sidecar.processes.single;
      sidecar.clock.advance(const Duration(minutes: 2));
      expect(process.signals, isEmpty);
      sidecar.pendingComments!.complete(http.Response(_commentResponse, 200));
      await bind;
      sidecar.clock.advance(const Duration(seconds: 59));
      expect(process.signals, isEmpty);
      sidecar.clock.advance(const Duration(seconds: 1));
      await pumpEventQueue();
      expect(process.stdinClosed, isTrue);
    },
  );

  testWidgets('settings rows share the store and Windows guidance fails open', (
    tester,
  ) async {
    final settings = AppSettingsStore(persistToDisk: false);
    final sidecar = _SidecarFixture();
    final controller = createControlCenterTestController(
      danmakuPipeline: sidecar.pipeline(settings: settings),
      settingsStore: settings,
    );
    addTearDown(controller.dispose);
    var launches = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaybackSettingsPane(
            controller: controller,
            detectInstallMode: () async => UpdateInstallMode.installer,
            openDefaultApps: () async {
              launches++;
              return false;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final key in [
      'playback-allow-multi-instance',
      'playback-low-memory-mode',
    ]) {
      final row = find.byKey(ValueKey(key));
      final toggle = find.descendant(of: row, matching: find.byType(Switch));
      expect(tester.widget<Switch>(toggle).value, isFalse);
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, isTrue);
    }
    expect(settings.allowMultiInstance, isTrue);
    expect(settings.lowMemoryMode, isTrue);
    expect(find.text('多实例会额外占用显存，端口可能冲突'), findsOneWidget);
    expect(find.text('开播不自动匹配弹幕，手动搜索时才启动弹幕服务'), findsOneWidget);
    expect(sidecar.requests, isEmpty);

    final open = find.byKey(const ValueKey('playback-system-default-apps'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pump();
    expect(launches, 1);
    expect(controller.toastListenable.value?.title, contains('无法打开系统设置'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the low-memory switch refreshes the live pipeline preferences', (
    tester,
  ) async {
    final settings = AppSettingsStore(persistToDisk: false);
    final pipeline = _PreferenceRecordingPipeline(runtimeSettings: settings);
    addTearDown(pipeline.dispose);
    final controller = createControlCenterTestController(
      danmakuPipeline: pipeline,
      settingsStore: settings,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaybackSettingsPane(
            controller: controller,
            detectInstallMode: () async => UpdateInstallMode.installer,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('playback-low-memory-mode'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(settings.lowMemoryMode, isTrue);
    expect(pipeline.refreshCalls, 1);
  });

  testWidgets('portable build hides the default apps guide', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaybackSettingsPane(
            controller: controller,
            detectInstallMode: () async => UpdateInstallMode.portable,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('系统默认应用'), findsNothing);
    expect(
      find.byKey(const ValueKey('playback-low-memory-mode')),
      findsOneWidget,
    );
  });

  testWidgets(
    'diagnostics updates from the sidecar stream and copies only its state',
    (tester) async {
      final sidecar = _SidecarFixture();
      final controller = createControlCenterTestController(
        danmakuPipeline: sidecar.pipeline(),
      );
      addTearDown(controller.dispose);
      final enhancement = ValueNotifier(
        testEnhancementStatus(
          activation: EnhancementActivation.active,
          runtimeRoot: '',
          runtimeSource: EnhancementRuntimeSource.none,
        ),
      );
      addTearDown(enhancement.dispose);
      String? summary;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            summary = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticsPane(
              controller: controller,
              enhancementStatus: enhancement,
              snapshotLoader: () async =>
                  const StartupEnvironmentSnapshot(status: StartupStatus.ready),
            ),
          ),
        ),
      );
      expect(find.text('未启动'), findsOneWidget);
      sidecar.external = _FakeProcess();
      expect(await sidecar.client.ensureSidecarAvailable(), isTrue);
      await tester.pump();
      expect(find.text('外部服务'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('diagnostics-copy-summary')));
      await tester.pump();
      expect(summary, contains('弹幕服务: 外部服务'));
      expect(summary, isNot(contains('sidecar.test')));
    },
  );
}

class _PreferenceRecordingPipeline extends VelaDanmakuPipeline {
  _PreferenceRecordingPipeline({super.runtimeSettings});

  int refreshCalls = 0;

  @override
  Future<void> refreshRuntimePreferences() async {
    refreshCalls++;
    await super.refreshRuntimePreferences();
  }
}

class _SidecarFixture {
  _SidecarFixture() {
    client = DanmuApiSidecarClient(
      baseEndpoint: 'http://sidecar.test',
      clock: () => clock.now,
      idleTimer: clock.schedule,
      probePort: () async =>
          external?.isAlive == true ||
          (processes.isNotEmpty && processes.last.isAlive),
      startProcess: () async {
        startedCount++;
        if (!startInvoked.isCompleted) startInvoked.complete();
        final pending = pendingStart;
        if (pending != null) return pending.future;
        final process = _FakeProcess();
        processes.add(process);
        return process;
      },
      httpClient: MockClient((request) async {
        final path = request.url.path;
        requests.add(path);
        if (path.endsWith('/favorite/list')) {
          return http.Response('[]', external?.isAlive == true ? 200 : 503);
        }
        if (path.contains('/comment/')) {
          if (!commentRequested.isCompleted) commentRequested.complete();
          return pendingComments?.future ??
              http.Response(_commentResponse, 200);
        }
        if (path.endsWith('/match') && pendingMatch != null) {
          if (!matchRequested.isCompleted) matchRequested.complete();
          return pendingMatch!.future;
        }
        return http.Response(_searchResponse, 200);
      }),
    );
  }

  final clock = _ManualClock();
  final requests = <String>[];
  final processes = <_FakeProcess>[];
  int startedCount = 0;
  final startInvoked = Completer<void>();
  final commentRequested = Completer<void>();
  final matchRequested = Completer<void>();
  Completer<Process?>? pendingStart;
  Completer<http.Response>? pendingComments;
  Completer<http.Response>? pendingMatch;
  _FakeProcess? external;
  late final DanmuApiSidecarClient client;

  VelaDanmakuPipeline pipeline({AppSettingsStore? settings}) =>
      VelaDanmakuPipeline(sidecarClient: client, runtimeSettings: settings);
}

class _FakeProcess implements Process {
  _FakeProcess() {
    final input = StreamController<List<int>>();
    unawaited(
      input.stream.drain<void>().then((_) {
        stdinClosed = true;
        if (exitOnEof) exit();
      }),
    );
    stdin = IOSink(_DiscardInput(input));
  }

  final signals = <ProcessSignal>[];
  final _exit = Completer<int>();
  bool exitOnEof = true;
  bool exitOnKill = true;
  bool stdinClosed = false;
  bool get isAlive => !_exit.isCompleted;

  void exit() {
    if (isAlive) _exit.complete(0);
  }

  @override
  Future<int> get exitCode => _exit.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  late final IOSink stdin;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (exitOnKill) exit();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DiscardInput implements StreamConsumer<List<int>> {
  _DiscardInput(this.input);

  final StreamController<List<int>> input;

  @override
  Future<void> addStream(Stream<List<int>> stream) => input.addStream(stream);
  @override
  Future<void> close() => input.close();
}

class _ManualClock {
  DateTime now = DateTime.utc(2026);
  _ManualTimer? _current;

  Timer schedule(Duration duration, void Function() fire) =>
      _current = _ManualTimer(now.add(duration), fire);

  void advance(Duration duration) {
    now = now.add(duration);
    final timer = _current;
    if (timer != null && timer.isActive && !timer.deadline.isAfter(now)) {
      timer.cancel();
      timer.fire();
    }
  }
}

class _ManualTimer implements Timer {
  _ManualTimer(this.deadline, this.fire);

  final DateTime deadline;
  final void Function() fire;
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
