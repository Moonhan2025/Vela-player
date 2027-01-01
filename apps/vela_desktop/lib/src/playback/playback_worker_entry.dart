import 'dart:async';

import 'package:vela_core/vela_core.dart';

import 'libmpv_plan_b_player_backend.dart';
import 'playback_command_router.dart';
import 'playback_wire.dart';

/// Dedicated, headless engine. Never enters the application bootstrap,
/// singleton, settings, network discovery, library or progress writer.
Future<void> runPlaybackWorker({required String? libmpvPath, required String mpvLogFile, required ConnectionReport? Function(Object) connectionReport}) async {
  final port = NativeWorkerPort();
  final wid = port.window;
  if (wid == 0 || libmpvPath == null) {
    port.close();
    return;
  }
  final surface = _Surface(wid);
  final backend = LibmpvPlanBPlayerBackend(
    surfaceHost: surface,
    mpvLogFile: mpvLogFile,
  );
  final wire = PlaybackWire(port);
  var media = 0;
  var lastId = 0;
  var closing = false;
  Timer? timer;
  late final PlaybackCommandRouter router;

  void shutdown({required bool graceful}) {
    if (closing) return;
    closing = true;
    timer?.cancel();
    unawaited(() async {
      try {
        router.dispose();
        if (graceful) {
          backend.cancelInitialization();
          backend.cancelPendingOpen();
          await backend.disposeKeepingSurfaceHost();
        }
      } finally {
        await surface.dispose();
        port.close();
      }
    }());
  }

  void send(int generation, int id, String name, Object? data) {
    if (closing) return;
    try {
      wire.queue(generation, id, name, data);
    } catch (_) {
      shutdown(graceful: false);
    }
  }

  router = PlaybackCommandRouter(backend, (name, data) {
    send(media, 0, name, data);
  }, libmpvPath: libmpvPath);

  Future<void> invoke(WorkerPacket msg, List<Object?> args) async {
    try {
      final value = await router.dispatch(msg.name, args);
      send(msg.media, msg.request, 'ok', value);
    } catch (e) {
      final r = connectionReport(e);
      if (r == null) {
        send(msg.media, msg.request, 'failed', null);
        return;
      }
      send(msg.media, msg.request, 'connection',
          [r.status.index, r.serverName, r.serverVersion, r.latencyMs]);
    }
  }

  final clock = Stopwatch()..start();
  var lastBeat = 0;
  void drain() {
    try {
      wire.flush();
      for (var n = 0; n < 48 && !closing; n++) {
        final msg = wire.read();
        if (msg == null) break;
        if (msg.name == 'dispose' && msg.request == 0) {
          shutdown(graceful: true);
          return;
        }
        if (msg.request <= lastId || msg.media < media ||
            msg.media > media + 1 || msg.value is! List<Object?>) {
          throw const FormatException('Invalid playback request');
        }
        media = msg.media;
        lastId = msg.request;
        // The original backend serializes opens and cancels pending IO
        // synchronously. Awaiting a load here would also block its cancel.
        unawaited(invoke(msg, msg.value! as List<Object?>));
      }
      if (clock.elapsedMilliseconds - lastBeat > 1000) {
        lastBeat = clock.elapsedMilliseconds;
        send(media, 0, 'heartbeat', null);
      }
    } catch (_) {
      shutdown(graceful: false);
    }
  }

  timer = Timer.periodic(const Duration(milliseconds: 4), (_) => drain());
  send(0, 0, 'ready', null);
}

final class _Surface implements WorkerDisplayColorHost {
  _Surface(this.window);
  final int window;
  final _changes = StreamController<void>.broadcast(sync: true);
  bool? _hdr;
  @override
  void updateHdr(bool? value) {
    _hdr = value;
    _changes.add(null);
  }
  @override
  Future<bool?> queryHdrEnabled() async => _hdr;
  @override
  Stream<void> get displayChanges => _changes.stream;
  @override
  Future<int?> acquireNativeHandle() async => window;
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;
  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();
  @override
  Stream<WindowStateSnapshot> get windowStateStream => const Stream.empty();
  @override
  Future<void> dispose() => _changes.close();
  Never _parentOnly() => throw UnsupportedError('Parent window operation');
  @override
  Future<void> syncStageRect(SurfaceRect logicalRect, double devicePixelRatio,
      {required bool visible}) => _parentOnly();
  @override
  Future<void> beginWindowDrag() => _parentOnly();
  @override
  Future<bool> toggleFullscreen() => _parentOnly();
  @override
  Future<bool> togglePictureInPicture() => _parentOnly();
  @override
  Future<bool> toggleMaximizeWindow() => _parentOnly();
  @override
  Future<void> minimizeWindow() => _parentOnly();
  @override
  Future<void> closeWindow() => _parentOnly();
}
