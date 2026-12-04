import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/startup/dropped_folder_scanner.dart';
import 'package:vela_desktop/src/startup/local_startup_service.dart';
import 'package:vela_desktop/src/startup/single_instance_ipc.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(
    () async => directory = await Directory.systemTemp.createTemp('vela_w1_'),
  );
  tearDown(() => directory.delete(recursive: true));

  test(
    'marker mirrors both settings and concurrent updates in order',
    () async {
      final marker = File(
        p.join(directory.path, LocalStartupService.multiInstanceMarker),
      );
      Future<void> sync(bool enabled) =>
          LocalStartupService.syncAllowMultiInstanceMarker(
            enabled,
            directory: directory,
          );

      await sync(false);
      expect(await marker.exists(), isFalse);
      await sync(true);
      expect(await marker.exists(), isTrue);
      await Future.wait([sync(false), sync(true), sync(false)]);
      expect(await marker.exists(), isFalse);
      expect(await directory.list().toList(), isEmpty);
    },
  );

  test('IPC authenticates complete frames and preserves UTF-8 argv', () async {
    final received = <List<String>>[];
    final server = await SingleInstanceIpc.tryStart(
      directory: directory,
      session: 3,
      onLaunch: (payload) => received.add(payload.arguments),
    );
    expect(server, isNotNull);
    addTearDown(server!.close);
    final (port, token) = await _endpoint(directory);
    final paths = [
      p.join(directory.path, '番剧 02 🐈.mkv'),
      p.join(directory.path, '番剧 10.mkv'),
    ];
    final bytes = utf8.encode('${paths.join('\x00')}\x00');

    expect(await _send(port, _frame('f' * 64, bytes)), isEmpty);
    expect(await _send(port, _frame(token, [0xff, 0])), isEmpty);
    expect(await _send(port, _frame(token, [65])), isEmpty);
    expect(await _send(port, _frame(token, [0])), isEmpty);
    expect(
      await _send(
        port,
        _frame(token, utf8.encode('https://host/video.mkv\x00')),
      ),
      isEmpty,
    );
    expect(received, isEmpty);
    expect(await _send(port, _frame(token, bytes), splitHeader: true), [1]);
    expect(await _send(port, _frame(token, [])), [1]);
    expect(received, [paths, <String>[]]);
  });

  test(
    'stale endpoint is replaced and a stalled socket leaves IPC available',
    () async {
      final endpoint = SingleInstanceIpc.endpoint(directory, 3);
      await endpoint.writeAsString('999999 1 ${'0' * 64}\n');
      var delivered = 0;
      final server = await SingleInstanceIpc.tryStart(
        directory: directory,
        session: 3,
        receiveTimeout: const Duration(milliseconds: 150),
        onLaunch: (_) => delivered++,
      );
      expect(server, isNotNull);
      addTearDown(server!.close);
      final (port, token) = await _endpoint(directory);
      expect(token, isNot('0' * 64));
      final stalled = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(stalled.destroy);
      stalled.add([0, 0]);
      final closed = stalled.toList();

      expect(await _send(port, _frame(token, [])), [1]);
      expect(await closed.timeout(const Duration(seconds: 2)), isEmpty);
      expect(delivered, 1);
    },
  );

  test(
    'failure to publish endpoint returns immediately to local startup',
    () async {
      await Directory(SingleInstanceIpc.endpoint(directory, 3).path).create();
      expect(
        await SingleInstanceIpc.tryStart(
          directory: directory,
          session: 3,
          onLaunch: (_) => fail('unpublished endpoint dispatched'),
        ).timeout(const Duration(seconds: 2)),
        isNull,
      );
    },
  );

  testWidgets(
    'the 250 ms startup window waits for the shell and coalesces launches',
    (tester) async {
      final batches = <List<String>>[];
      final service = LocalStartupService(
        (paths) async => batches.add(paths),
        scheduleBatch: Timer.new,
      );
      addTearDown(service.dispose);
      final first = service.dispatch(SingleInstanceLaunchPayload(['EP10.mkv']));
      await tester.pump(const Duration(seconds: 1));
      expect(batches, isEmpty);
      service.startAccepting();
      await tester.pump(const Duration(milliseconds: 120));
      final second = service.dispatch(SingleInstanceLaunchPayload(['EP2.mkv']));
      expect(second, same(first));
      await tester.pump(const Duration(milliseconds: 129));
      expect(batches, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      await Future.wait([first, second]);
      expect(batches, [
        ['EP10.mkv', 'EP2.mkv'],
      ]);
    },
  );

  test(
    'concurrent launches merge naturally across folders and keep queue on next',
    () async {
      final two = await _video(directory, '一番/剧集 2.mkv');
      final ten = await _video(directory, '二番/剧集 10.mkv');
      final eleven = await _video(directory, '二番/剧集 11.mkv');
      final clock = _BatchClock();
      final backend = _RecordingBackend();
      final controller = _controller(backend, schedule: clock.schedule);
      addTearDown(controller.dispose);

      controller.dispatchForwardedLaunch(
        SingleInstanceLaunchPayload([ten, two]),
      );
      final initial = controller.initialize(startupArgs: [two]);
      expect(backend.opened, isEmpty);
      expect(clock.duration, const Duration(milliseconds: 250));
      clock.fire();
      await initial;
      expect(backend.opened, [_mediaPath(two)]);
      expect(_queuePaths(controller), [_mediaPath(two), _mediaPath(ten)]);

      await controller.playLocalQueueIndex(1);
      expect(_queuePaths(controller), [_mediaPath(two), _mediaPath(ten)]);
      expect(controller.localQueueSnapshot().currentIndex, 1);

      await controller.handleDroppedPaths([eleven, ten]);
      expect(backend.opened, [_mediaPath(two), _mediaPath(ten)]);
      expect(_queuePaths(controller), [
        _mediaPath(two),
        _mediaPath(ten),
        _mediaPath(eleven),
      ]);
      await controller.playNextLocalEpisode();
      expect(backend.opened.last, _mediaPath(eleven));
    },
  );

  test(
    'opening one episode in another folder replaces the old queue with its own folder order',
    () async {
      final aTwo = await _video(directory, 'A/EP2.mkv');
      final aTen = await _video(directory, 'A/EP10.mkv');
      final bOne = await _video(directory, 'B/EP1.mkv');
      final bThree = await _video(directory, 'B/EP3.mkv');
      final backend = _RecordingBackend();
      final controller = _controller(backend);
      addTearDown(controller.dispose);

      await controller.handleDroppedPaths([aTwo]);
      expect(_queuePaths(controller), [_mediaPath(aTwo), _mediaPath(aTen)]);

      await controller.handleDroppedPaths([bThree]);
      expect(backend.opened.last, _mediaPath(bThree));
      expect(_queuePaths(controller), [_mediaPath(bOne), _mediaPath(bThree)]);
      expect(controller.localQueueSnapshot().currentIndex, 1);
    },
  );

  test('duplicate arguments do not consume the distinct queue quota', () async {
    final two = await _video(directory, 'EP2.mkv');
    final ten = await _video(directory, 'EP10.mkv');
    final backend = _RecordingBackend();
    final controller = _controller(backend);
    addTearDown(controller.dispose);

    await controller.initialize(
      startupArgs: [for (var i = 0; i < 500; i++) two, ten],
    );
    expect(_queuePaths(controller), [_mediaPath(two), _mediaPath(ten)]);
    expect(backend.opened, [_mediaPath(two)]);
  });

  test(
    'a second batch waits for the first open and retains its queue',
    () async {
      final two = await _video(directory, 'EP2.mkv');
      final ten = await _video(directory, 'EP10.mkv');
      final three = await _video(directory, 'sub/EP3.mkv');
      final twenty = await _video(directory, 'sub/EP20.mkv');
      final gate = Completer<void>();
      final clock = _BatchClock();
      final backend = _RecordingBackend()..firstOpenBarrier = gate.future;
      final controller = _controller(backend, schedule: clock.schedule);
      addTearDown(controller.dispose);

      final initial = controller.initialize(startupArgs: [ten, two]);
      clock.fire();
      await backend.firstOpen.future;
      controller.dispatchForwardedLaunch(
        SingleInstanceLaunchPayload([twenty, three]),
      );
      clock.fire();
      expect(backend.opened, [_mediaPath(two)]);

      final secondFinished = Completer<void>();
      controller.addListener(() {
        if (!secondFinished.isCompleted &&
            _queuePaths(controller).length == 4) {
          secondFinished.complete();
        }
      });
      gate.complete();
      await initial;
      await secondFinished.future.timeout(const Duration(seconds: 2));
      expect(backend.opened, [_mediaPath(two), _mediaPath(three)]);
      expect(_queuePaths(controller), [
        for (final path in [two, ten, three, twenty]) _mediaPath(path),
      ]);
      expect(controller.localQueueSnapshot().currentIndex, 2);
    },
  );

  test(
    'dragged directories include two nested levels and preserve explicit files',
    () async {
      final root = Directory(p.join(directory.path, '选中目录.mkv'));
      final rootVideo = await _video(root, 'EP10.MKV');
      final child = await _video(root, 'a/EP2.mp4');
      final grandchild = await _video(root, 'a/b/EP3.webm');
      await _video(root, 'a/b/c/EP1.mkv');
      await _video(root, 'EP4.txt');
      final explicit = await _video(directory, 'EP11.mkv');

      final backend = _RecordingBackend();
      final controller = _controller(backend);
      addTearDown(controller.dispose);
      await controller.handleDroppedPaths([explicit, root.path, child]);
      expect(_queuePaths(controller), [
        for (final path in [child, grandchild, rootVideo, explicit])
          _mediaPath(path),
      ]);
      expect(backend.opened, [_mediaPath(child)]);
    },
  );

  test(
    'folder expansion caps unique videos at 500 with a mixed selection',
    () async {
      final root = Directory(p.join(directory.path, 'bulk'));
      for (var i = 0; i < 503; i++) {
        await _video(root, 'EP$i.mkv');
      }
      final explicit = await _video(directory, 'keep.mp4');
      final selection = await expandDroppedPaths([
        root.path,
        root.path,
        explicit,
      ]);
      expect(selection.paths, hasLength(500));
      expect(selection.paths.map(localQueuePathKey).toSet(), hasLength(500));
      expect(selection.paths, contains(explicit));
    },
  );

  test('an explicitly selected child gets its own two levels', () async {
    final root = Directory(p.join(directory.path, 'A parent'));
    final child = Directory(p.join(root.path, 'B child'));
    final withinChild = await _video(child, 'sub1/sub2/EP3.mkv');
    await _video(child, 'sub1/sub2/sub3/EP4.mkv');

    final selection = await expandDroppedPaths([root.path, child.path]);
    expect(selection.paths, [withinChild]);
  });
}

Future<(int, String)> _endpoint(Directory directory) async {
  final fields = (await SingleInstanceIpc.endpoint(
    directory,
    3,
  ).readAsString()).trim().split(' ');
  return (int.parse(fields[1]), fields[2]);
}

Uint8List _frame(String token, List<int> body) {
  final payload = [...ascii.encode(token), ...body];
  final header = ByteData(4)..setUint32(0, payload.length);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...payload]);
}

Future<List<int>> _send(
  int port,
  Uint8List frame, {
  bool splitHeader = false,
}) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    if (splitHeader) {
      socket.add(frame.sublist(0, 2));
      await socket.flush();
      socket.add(frame.sublist(2));
    } else {
      socket.add(frame);
    }
    return await socket
        .expand((bytes) => bytes)
        .toList()
        .timeout(const Duration(seconds: 2));
  } finally {
    socket.destroy();
  }
}

Future<String> _video(Directory root, String relative) async {
  final file = File(p.join(root.path, p.fromUri(relative)));
  await file.create(recursive: true);
  return file.path;
}

String _mediaPath(String path) => path.replaceAll('\\', '/');
List<String?> _queuePaths(VelaPlayerController controller) => controller
    .localQueueSnapshot()
    .entries
    .map((entry) => entry.localPath)
    .toList();

VelaPlayerController _controller(
  _RecordingBackend backend, {
  StartupBatchScheduler? schedule,
}) {
  final history = LocalWatchHistoryStore(persistToDisk: false);
  final provider = LocalFileMediaSourceProvider(historyStore: history);
  return VelaPlayerController(
    runtimeConfig: const VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    ),
    playerBackend: backend,
    qualityEngine: AnimeJaNaiQualityEngine(backend: backend),
    danmakuPipeline: VelaDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: history,
    scheduleStartupBatch: schedule,
  );
}

class _BatchClock implements Timer {
  late Duration duration;
  void Function()? _callback;

  Timer schedule(Duration duration, void Function() callback) {
    this.duration = duration;
    _callback = callback;
    return this;
  }

  void fire() {
    final callback = _callback!;
    _callback = null;
    callback();
  }

  @override
  void cancel() => _callback = null;
  @override
  bool get isActive => _callback != null;
  @override
  int get tick => isActive ? 0 : 1;
}

class _RecordingBackend implements PlayerBackend {
  final opened = <String>[];
  final firstOpen = Completer<void>();
  Future<void>? firstOpenBarrier;

  @override
  final NativeVideoSurfaceHost surfaceHost = _TestSurfaceHost();
  @override
  PlaybackState get currentState =>
      const PlaybackState(status: PlaybackStatus.idle);
  @override
  Stream<PlaybackState> get stateStream => const Stream.empty();
  @override
  Stream<PlaybackTelemetry> get telemetryStream => const Stream.empty();
  @override
  Stream<BackendLogEntry> get logStream => const Stream.empty();
  @override
  Future<void> initialize(PlayerBackendConfig config) async {}
  @override
  Future<void> open(MediaOpenRequest request) async {
    opened.add(request.uri);
    if (!firstOpen.isCompleted) {
      firstOpen.complete();
      await firstOpenBarrier;
    }
  }

  @override
  Future<String?> getEngineProperty(String name) async => null;
  @override
  Future<void> setEngineProperty(String name, String value) async {}
  @override
  Future<void> sendEngineCommand(List<String> command) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestSurfaceHost implements NativeVideoSurfaceHost {
  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();
  @override
  Stream<WindowStateSnapshot> get windowStateStream => const Stream.empty();
  @override
  Future<int?> acquireNativeHandle() async => 42;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
