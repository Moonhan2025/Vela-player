import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/playback/isolated_player_backend.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/playback_state_codec.dart';
import 'package:vela_desktop/src/playback/playback_transport.dart';
import 'package:vela_desktop/src/playback/playback_wire.dart';

class _Host extends Fake implements NativeVideoSurfaceHost {
  @override
  Future<int> acquireNativeHandle() async => 700;
  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;
}

class _Port implements WorkerPort {
  bool snapshots = false, mountIncreasesCount = true;
  int count = 2;
  @override
  int get window => 700;
  final modes = <bool>[];
  final sent = <List<Object?>>[];
  final buffer = Queue<Uint8List>();
  final codec = const StandardMessageCodec();
  int seq = 0, reaps = 0, closeResult = 1;
  bool dead = false, full = false;
  String? fail, breakOn, hang;
  @override
  bool start(int window, bool compatibility) {
    expect(window, 700);
    modes.add(compatibility);
    seq = 0;
    dead = false;
    buffer.clear();
    emit(0, 0, 'ready');
    return true;
  }

  void emit(int media, int id, String name, [Object? payload]) {
    final data = codec.encodeMessage([1, ++seq, media, id, name, payload])!;
    buffer.add(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  }

  @override
  int send(Uint8List bytes) {
    if (dead) return -1;
    if (full) return 0;
    final m = codec.decodeMessage(ByteData.sublistView(bytes)) as List<Object?>;
    sent.add(m);
    if (m[4] == breakOn || m[4] == 'dispose') {
      breakOn = null;
      dead = true;
      return -1;
    }
    if (snapshots && m[4] == 'initialize') {
      final idle = PlaybackStateCodec.encodeState(const PlaybackState(status: PlaybackStatus.idle));
      final data = [idle, <String,String>{}, DisplayHdrState.unknown.index, 'display'];
      emit(0, 0, 'state', idle);
      emit(0, 0, 'initialized', data);
      emit(0, m[3]! as int, 'ok', data);
      return 1;
    }
    if (snapshots && m[4] == 'open') {
      emit(m[2]! as int, 0, 'state', PlaybackStateCodec.encodeState(const PlaybackState(
        status: PlaybackStatus.paused, currentUri: 'episode10', position: Duration(seconds: 130),
      )));
    }
    if (m[4] == 'getEngineProperty' && (m[5] as List).first == 'track-list/count') {
      emit(m[2]! as int, m[3]! as int, 'ok', '$count');
      return 1;
    }
    if (m[4] == 'sendEngineCommand' && mountIncreasesCount) count++;
    if (m[4] != hang) {
      emit(m[2]! as int, m[3]! as int, m[4] == fail ? 'failed' : 'ok', m[4]);
    }
    return 1;
  }

  @override
  Uint8List? read() {
    if (dead) throw const WorkerDisconnected();
    return buffer.isEmpty ? null : buffer.removeFirst();
  }

  @override
  int close() {
    reaps++;
    return closeResult;
  }
}

void main() {
  late _Port port;
  late PlaybackTransport rpc;
  const item = ['episode10', null, 130000000, true];
  setUp(() async {
    port = _Port();
    // Preserve the previous inherited-mode cases with an explicit opt-in.
    rpc = PlaybackTransport(port: port, requireProbe: true)..admit(false);
    await rpc.start(700);
  });
  tearDown(() => rpc.close());

  Future<void> loss() async {
    for (int i = 0; i < 60 && !rpc.lost.value; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(rpc.lost.value, isTrue);
  }

  test('safe by default and recovery never re-enables an overlay', () async {
    await rpc.close();
    port = _Port();
    rpc = PlaybackTransport(port: port);
    await rpc.start(700);
    await rpc.call('initialize');
    expect(port.modes, [true]);
    port.dead = true;
    await loss();
    expect(await rpc.retry(compatibility: false), isFalse);
    expect(port.modes, [true]);
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(port.modes, [true, true]);
  });

  test('explicit recovery locks future starts to the safe environment', () async {
    await rpc.call('initialize');
    port.dead = true;
    await loss();
    expect(await rpc.retry(compatibility: true), isTrue);
    port.dead = true;
    await loss();
    expect(await rpc.retry(compatibility: false), isFalse);
    expect(port.modes, [false, true]);
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(port.modes, [false, true, true]);
  });

  test('an incomplete reap cannot undo explicit isolation', () async {
    await rpc.call('initialize');
    port.closeResult = -1;
    port.dead = true;
    await loss();
    expect(await rpc.retry(compatibility: true), isFalse);
    port.closeResult = 1;
    expect(await rpc.retry(compatibility: false), isFalse);
    expect(port.modes, [false]);
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(port.modes, [false, true]);
  });

  test('init rejection stays pending until a single explicit retry', () async {
    port.fail = 'initialize';
    final task = rpc.call('initialize');
    await loss();
    expect(port.modes, [false]);
    expect(port.reaps, 1);
    port.fail = null;
    final retry = rpc.retry(compatibility: true);
    expect(await rpc.retry(compatibility: true), isFalse);
    expect(await retry, isTrue);
    expect(await task, 'initialize');
    expect(port.modes, [false, true]);
  });

  test('lost during preparation holds the caller with no automatic source failure', () async {
    await rpc.call('initialize');
    port.breakOn = 'setVideoAspectPreset';
    final task = rpc.call('setVideoAspectPreset', [1]);
    final held = expectLater(task, completion('setVideoAspectPreset'));
    await loss();
    expect(port.modes, [false]);
    expect(await rpc.retry(compatibility: false), isTrue);
    await held;
    expect(port.sent.last[4], 'setVideoAspectPreset');
  });

  test('failed first recovery cannot consume the original open', () async {
    await rpc.call('initialize');
    port.breakOn = 'open';
    final opened = rpc.call('open', item);
    await loss();
    port.fail = 'open';
    expect(await rpc.retry(compatibility: false), isFalse);
    expect(rpc.lost.value, isTrue);
    port.fail = null;
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(await opened, 'open');
    expect(port.sent.where((m) => m[4] == 'open').map((m) => m[5]), [item, item, item]);
  });

  test('restore only confirmed video, applied settings and active subtitle track', () async {
    final surface = <bool>[];
    rpc.bindSurface((show) async => surface.add(show));
    await rpc.call('initialize');
    await rpc.call('setEngineProperty', ['audio-device', 'auto']);
    await rpc.call('open', item);
    await rpc.call('setEngineProperty', ['audio-delay', '0.15']);
    await rpc.call('selectTrack', [1, '2']);
    await rpc.call('applyQuality', ['filter', 'ini', 'models', 'rife', 'stats', 1]);
    await rpc.call('sendEngineCommand', ['vf-command','aji','slot','2']);
    await rpc.call('sendEngineCommand', ['frame-step']);
    rpc.confirm(const Duration(seconds: 134), false);
    port.emit(1, 0, 'state', [170000000, true]);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    port.dead = true;
    await loss();
    port.sent.clear();
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(surface, [false, true]);
    expect(port.sent.singleWhere((m) => m[4] == 'open')[5], ['episode10', null, 134000000, false]);
    expect(port.sent.where((m) => m[4] == 'setEngineProperty').map((m) => m[5]),
        [['audio-device','auto'],['audio-delay','0.15']]);
    expect(port.sent.map((m) => m[4]), containsAllInOrder(['open','selectTrack','applyQuality','sendEngineCommand']));
    expect(port.sent.singleWhere((m) => m[4] == 'sendEngineCommand')[5], ['vf-command','aji','slot','2']);
  });

  test('late packets from the same URI do not cross a new open', () async {
    final events = <List<Object?>>[];
    final sub = rpc.events.listen(events.add);
    await rpc.call('initialize');
    await rpc.call('open', item);
    await rpc.call('open', item);
    port.emit(1, 0, 'state', 'old EOF');
    port.emit(2, 0, 'state', 'new');
    await rpc.call('getEngineProperty', ['pause']);
    expect(events, [['state', 'new']]);
    await sub.cancel();
  });

  test('no second EOF while the end card is visible', () async {
    await rpc.call('initialize');
    await rpc.call('open', item);
    rpc.ended(true);
    port.dead = true;
    await loss();
    port.sent.clear();
    expect(await rpc.retry(compatibility: false), isTrue);
    expect(port.sent.map((m) => m[4]), isNot(contains('open')));
  });

  test('close drains a held open and a saturated or broken pipe', () async {
    await rpc.call('initialize');
    port.full = true;
    final current = expectLater(rpc.call('open', item), throwsA(isA<PlaybackWorkerLost>()));
    port.dead = true;
    await loss();
    final waiting = rpc.waitForRecovery();
    await rpc.close();
    expect(await waiting, isFalse);
    await current;
    expect(port.reaps, 1);
  });

  test('new choice after loss supersedes A before releasing B', () async {
    await rpc.call('initialize');
    await rpc.call('open', item);
    port.dead = true;
    await loss();
    port.sent.clear();
    final selected = rpc.selectAfterLoss();
    expect(await rpc.retry(compatibility: false), isTrue);
    expect(await selected, isTrue);
    await rpc.call('open', ['episode11', null, 0, true]);
    expect(port.sent.singleWhere((m) => m[4] == 'open')[5], ['episode11', null, 0, true]);
  });

  test('return home releases failed startup and only asks again on new demand', () async {
    port.breakOn = 'initialize';
    final pending = expectLater(rpc.call('initialize'), throwsA(isA<PlaybackWorkerLost>()));
    await loss();
    rpc.abandon();
    await pending;
    expect(rpc.lost.value, isFalse);
    expect(rpc.unavailable, isTrue);
    expect(port.modes, [false]);
    final choice = rpc.selectAfterLoss();
    expect(rpc.lost.value, isTrue);
    expect(await rpc.retry(compatibility: false), isTrue);
    expect(await choice, isTrue);
    expect(rpc.unavailable, isFalse);
  });

  test('cancel before waiting for a hung open to drain', () async {
    await rpc.call('initialize');
    port.hang = 'open';
    final pending = expectLater(rpc.call('open', item), throwsA(isA<PlaybackWorkerLost>()));
    rpc.cancelRecovery();
    await pending;
    port.dead = true;
    await rpc.close();
    expect(port.reaps, 1);
    expect(rpc.lost.value, isFalse);
  });

  test('explicit replay after EOF restores the requested item from zero', () async {
    await rpc.call('initialize');
    await rpc.call('open', item);
    rpc.ended(true);
    port.dead = true;
    await loss();
    port.sent.clear();
    expect(await rpc.retry(compatibility: false), isTrue);
    rpc.ended(false);
    await rpc.call('seek', [0, true]);
    expect(port.sent.singleWhere((m) => m[4] == 'open')[5], ['episode10', null, 0, true]);
  });

  test('fresh worker idle cannot erase recovered pause or completed card', () async {
    port.snapshots = true;
    final player = IsolatedPlayerBackend(surfaceHost: _Host(), rpc: rpc);
    await player.initialize(PlayerBackendConfig.windowsPlanB());
    await rpc.call('open', item);
    final states = <PlaybackStatus>[];
    final sub = player.stateStream.listen((s) => states.add(s.status));
    port.dead = true;
    await loss();
    expect(await rpc.retry(compatibility: false), isTrue);
    expect(player.currentState.status, PlaybackStatus.paused);
    expect(states, [PlaybackStatus.paused]);
    port.emit(1, 0, 'state', PlaybackStateCodec.encodeState(const PlaybackState(
      status: PlaybackStatus.completed, currentUri: 'episode10',
    )));
    await rpc.call('pollTelemetry');
    rpc.ended(true);
    port.dead = true;
    await loss();
    states.clear();
    expect(await rpc.retry(compatibility: true), isTrue);
    expect(states, isEmpty);
    expect(player.currentState.status, PlaybackStatus.completed);
    await sub.cancel();
    await player.disposeKeepingSurfaceHost();
  });

  test('CUDA and filter failures survive congestion before the next reply', () {
    final wire = PlaybackWire(port);
    port.full = true;
    const fatal = 'CUDA_ERROR_ILLEGAL_ADDRESS: an illegal memory access was encountered';
    const disabled = 'Disabling filter aji because it has failed.';
    for (final (prefix, message) in [('ffmpeg/video', fatal), ('vf', disabled)]) {
      wire.queue(1, 0, 'log', PlaybackStateCodec.encodeLog(BackendLogEntry(
        level: BackendLogLevel.error,
        prefix: prefix,
        message: message,
        timestamp: DateTime.utc(2026),
      )));
      wire.queue(1, 0, 'telemetry', 42);
    }
    wire.queue(1, 42, 'ok');
    port.full = false;
    wire.flush();
    expect(port.sent.map((m) => m[4]), ['log', 'log', 'ok']);
    expect(port.sent.map((m) => m[1]), [1, 2, 3]);
    final failure = PlaybackStateCodec.decodeLog(port.sent.first[5]);
    expect(LibmpvPlanBPlayerBackend.reportsLostCudaContext(failure), isTrue);
    expect(PlaybackStateCodec.decodeLog(port.sent[1][5]).message, disabled);
    expect(wire.idle, isTrue);
  });

  test('telemetry cannot starve acknowledgments or dispose under backpressure', () {
    final wire = PlaybackWire(port);
    port.full = true;
    for (var i = 0; i < 1024; i++) {
      wire.queue(1, 0, 'telemetry', i);
    }
    wire.queue(1, 42, 'ok');
    wire.queue(1, 0, 'heartbeat');
    wire.queue(1, 0, 'dispose');
    port.full = false;
    expect(wire.flush, throwsA(isA<WorkerDisconnected>()));
    expect(port.sent.map((m) => m[1]), [1, 2]);
    expect(port.sent.map((m) => m[4]), ['ok','dispose']);
  });

  for (final (keep, mounted) in [(true, true), (false, true), (true, false)]) {
    test('a retained subtitle needs current source ($keep) and mount acknowledgment ($mounted)', () async {
      final dir = Directory.systemTemp.createTempSync('vela_retained_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = File('${dir.path}/track.srt')..writeAsStringSync('fixture');
      await rpc.call('initialize');
      await rpc.call('open', item);
      await rpc.mountSubtitle(path.path);
      rpc.retainSubtitle(path.path, () => keep);
      port.mountIncreasesCount = mounted;
      await rpc.call('selectTrack', [TrackType.subtitle.index, '2']);
      port.dead = true;
      await loss();
      port.sent.clear();
      expect(await rpc.retry(compatibility: true), isTrue);
      expect(port.sent.where((m) => m[4] == 'sendEngineCommand'), hasLength(keep ? 1 : 0));
      expect(port.sent.where((m) => m[4] == 'selectTrack'), hasLength(keep && mounted ? 1 : 0));
    });
  }

  test('close tolerates loss during dispose send', () async {
    await rpc.call('initialize');
    await rpc.close();
    expect(port.reaps, 1);
    expect(rpc.lost.value, isFalse);
  });
}
