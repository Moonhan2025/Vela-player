import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/playback_auth_session.dart';
import 'package:vela_desktop/src/playback/isolated_player_backend.dart';
import 'package:vela_desktop/src/playback/libmpv_plan_b_player_backend.dart';
import 'package:vela_desktop/src/playback/playback_command_router.dart';
import 'package:vela_desktop/src/playback/playback_state_codec.dart';
import 'package:vela_desktop/src/playback/playback_transport.dart';

Object? _wire(Object? value) {
  const codec = StandardMessageCodec();
  return codec.decodeMessage(codec.encodeMessage(value));
}

class _Host extends Fake implements WorkerDisplayColorHost {
  final changes = StreamController<void>.broadcast(sync: true);
  bool? hdr;
  int releases = 0;
  int wid = 42;

  @override Future<int> acquireNativeHandle() async => wid;
  @override VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;
  @override Future<bool?> queryHdrEnabled() async => hdr;
  @override Stream<void> get displayChanges => changes.stream;
  @override void updateHdr(bool? value) {
    hdr = value;
    changes.add(null);
  }
  @override Future<void> dispose() async {
    releases++;
    await changes.close();
  }
}

class _Engine extends Fake implements LibmpvPlanBPlayerBackend {
  @override final _Host surfaceHost = _Host();
  final states = StreamController<PlaybackState>.broadcast(sync: true);
  final metrics = StreamController<PlaybackTelemetry>.broadcast(sync: true);
  final logs = StreamController<BackendLogEntry>.broadcast(sync: true);
  final hdr = StreamController<DisplayHdrState>.broadcast(sync: true);
  final properties = <String, String>{};
  final commands = <List<String>>[];
  final initGate = Completer<void>();
  final openGate = Completer<void>();
  bool holdInit = false, holdOpen = false;
  Completer<PlaybackTelemetry?>? probe;
  int starts = 0, cancels = 0;
  MediaOpenRequest? media;
  PlaybackPreferences? preferences;
  Object? failure;
  @override PlaybackState currentState = const PlaybackState();
  @override Stream<PlaybackState> get stateStream => states.stream;
  @override Stream<PlaybackTelemetry> get telemetryStream => metrics.stream;
  @override Stream<BackendLogEntry> get logStream => logs.stream;
  @override Stream<DisplayHdrState> get displayHdrStateStream => hdr.stream;
  @override DisplayHdrState get displayHdrState => switch (surfaceHost.hdr) {
    true => DisplayHdrState.hdr, false => DisplayHdrState.sdr, null => DisplayHdrState.unknown,
  };
  @override String get displayDiagnostics => displayHdrState.name;
  @override Map<String, String> get appliedSubtitleGuardOptions => const {'sub-present-guard-ms': '0'};

  @override Future<void> initialize(PlayerBackendConfig config) async {
    starts++;
    if (holdInit) await initGate.future;
    states.add(currentState = const PlaybackState(status: PlaybackStatus.idle));
  }
  @override void cancelInitialization() => initGate.complete();
  void advance([int second = 1]) => states.add(currentState = currentState.copyWith(
    position: Duration(seconds: second),
  ));
  @override Future<void> open(MediaOpenRequest request) async {
    media = request;
    states.add(currentState = PlaybackState(
      status: PlaybackStatus.opening, currentUri: request.uri,
    ));
    if (holdOpen) await openGate.future;
    if (failure != null) throw failure!;
    states.add(currentState = currentState.copyWith(
      status: request.autoPlay ? PlaybackStatus.playing : PlaybackStatus.paused,
      position: request.startPosition,
    ));
  }
  @override void cancelPendingOpen() {
    cancels++;
    openGate.complete();
  }
  @override Future<void> stop() async {
    states.add(currentState = const PlaybackState(status: PlaybackStatus.idle));
  }
  @override Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }
  @override Future<String?> getEngineProperty(String name) async => properties[name];
  @override Future<void> sendEngineCommand(List<String> command) async => commands.add(command);
  @override Future<void> setPreferredTrackLanguages(PlaybackPreferences value) async {
    preferences = value;
  }
  @override Future<int?> readSubtitleMarginYOffset({required bool secondary}) async =>
      secondary ? -17 : null;
  @override Future<PlaybackTelemetry?> pollTelemetry() async {
    if (probe != null) return probe!.future;
    const value = PlaybackTelemetry(estimatedVfFps: 23.976, outputWidth: 1280);
    metrics.add(value);
    return value;
  }
}

class _Rpc implements PlaybackRpc {
  _Rpc(this.engine) {
    router = PlaybackCommandRouter(engine,
        (name, data) => eventsOut.add([name, _wire(data)]), libmpvPath: 'player.dll');
  }
  final _Engine engine;
  final eventsOut = StreamController<List<Object?>>.broadcast(sync: true);
  late final PlaybackCommandRouter router;
  int? target;
  int stops = 0;
  bool observed = false;
  @override Stream<List<Object?>> get events => eventsOut.stream;
  @override Future<void> start(int wid) async => target = wid;
  @override Future<Object?> call(String name, [List<Object?> args = const []]) async {
    if (name == 'setTelemetryObserved') observed = args.first == true;
    return _wire(await router.dispatch(name, _wire(args)! as List<Object?>));
  }
  @override Future<void> close() async {
    stops++;
    router.dispose();
    await eventsOut.close();
    await engine.surfaceHost.dispose();
    await engine.states.close();
    await engine.metrics.close();
    await engine.logs.close();
    await engine.hdr.close();
  }
}

void main() {
  late _Host host;
  late _Engine engine;
  late _Rpc rpc;
  late IsolatedPlayerBackend player;
  final config = PlayerBackendConfig.windowsPlanB(libmpvPath: 'player.dll');
  setUp(() {
    host = _Host();
    engine = _Engine();
    rpc = _Rpc(engine);
    player = IsolatedPlayerBackend(surfaceHost: host, rpc: rpc);
  });
  tearDown(() async {
    await player.dispose();
    if (host.releases == 0) await host.dispose();
  });

  test('round trips all state fields with exact time and immutable tracks', () {
    const original = PlaybackState(
      status: PlaybackStatus.buffering, currentUri: 'episode',
      position: Duration(microseconds: 101), duration: Duration(seconds: 1200),
      buffered: Duration(milliseconds: 203), rate: 1.25, volume: 72,
      isMuted: true, errorMessage: 'detail',
      tracks: [TrackInfo(id: '7', type: TrackType.subtitle, title: '字幕',
        language: 'zh', codec: 'ass', isSelected: true, isDefault: true, isExternal: true)],
    );
    final encoded = PlaybackStateCodec.encodeState(original);
    final state = PlaybackStateCodec.decodeState(_wire(encoded));
    expect(PlaybackStateCodec.encodeState(state), encoded);
    expect(state.tracks.clear, throwsUnsupportedError);
    for (final bad in <Object?>[null, [], [...encoded, true], [900, ...encoded.skip(1)]]) {
      expect(() => PlaybackStateCodec.decodeState(bad), throwsFormatException);
    }
    expect(() => PlaybackStateCodec.decodeState([...encoded]..[5] = double.nan),
        throwsFormatException);
  });

  test('rejects different DLL, malformed commands, headers and generic control', () async {
    await expectLater(
      player.initialize(PlayerBackendConfig.windowsPlanB(libmpvPath: 'other.dll')),
      throwsFormatException,
    );
    expect(engine.starts, 0);
    await player.initialize(config);
    await expectLater(rpc.call('open', ['file', {}, 0, true, [], 1]), throwsFormatException);
    await expectLater(rpc.call('open', ['file', {'x': 'a\r\nb'}, 0, true, []]), throwsFormatException);
    await expectLater(rpc.call('open', ['file', {3: 'a'}, 0, true, []]), throwsFormatException);
    await expectLater(rpc.call('play', [true]), throwsFormatException);
    await expectLater(rpc.call('unknown'), throwsFormatException);
    await expectLater(player.sendEngineCommand(['quit']), throwsFormatException);
    await expectLater(player.setEngineProperty('wid', '73'), throwsFormatException);
    await expectLater(player.getEngineProperty('http-header-fields'), throwsFormatException);
    await expectLater(rpc.call('setEngineProperty', ['vf', 'raw']), throwsFormatException);
    expect(engine.media, isNull);
    expect(engine.commands, isEmpty);
    expect(engine.properties, isEmpty);
  });

  test('initialization, observation, window and display remain parent owned', () async {
    expect(player, isA<LibmpvPlanBPlayerBackend>());
    expect(player.transport, same(rpc));
    player.setTelemetryObserved(true);
    expect(await player.pollTelemetry(), isNull);
    expect(rpc.observed, isFalse);
    host.hdr = true;
    await Future.wait([player.initialize(config), player.initialize(config)]);
    expect(rpc.target, 42);
    expect(engine.starts, 1);
    expect(rpc.observed, isTrue);
    expect(player.displayHdrState, DisplayHdrState.hdr);
    expect(player.appliedSubtitleGuardOptions, engine.appliedSubtitleGuardOptions);
    final next = player.displayHdrStateStream.first;
    host.updateHdr(false);
    expect(await next, DisplayHdrState.sdr);
    expect(engine.surfaceHost.hdr, isFalse);
    await player.disposeKeepingSurfaceHost();
    await player.dispose();
    expect(rpc.stops, 1);
    expect(host.releases, 0);
  });

  test('synchronous state callback defers transport close until dispatch returns', () async {
    await player.initialize(config);
    late Future<void> closing;
    player.stateStream.listen((_) => closing = player.dispose());
    engine.advance();
    expect(rpc.stops, 0);
    await closing;
    expect((rpc.stops, host.releases), (1, 1));
  });

  test('invalid native handle does not admit a worker', () async {
    host.wid = 0;
    await expectLater(player.initialize(config), throwsStateError);
    expect(rpc.target, isNull);
    expect(engine.starts, 0);
  });

  test('cancel can interrupt initialization before the original future completes', () async {
    engine.holdInit = true;
    final running = player.initialize(config);
    await pumpEventQueue();
    expect(engine.starts, 1);
    player.cancelInitialization();
    await running;
    expect(player.currentState.status, PlaybackStatus.uninitialized);
    await player.dispose();
    expect(host.releases, 1);
  });

  test('open snapshots credentials and subtitles, cancellation bypasses pending load', () async {
    await player.initialize(config);
    engine.holdOpen = true;
    final headers = {'X-Example': 'before'};
    final opening = player.open(MediaOpenRequest(
      uri: 'https://example.invalid/media', headers: headers,
      startPosition: const Duration(microseconds: 1234567),
      autoPlay: false, externalSubtitles: const ['s.srt'],
    ));
    headers.clear();
    await pumpEventQueue();
    expect(player.currentState.status, PlaybackStatus.opening);
    player.cancelPendingOpen();
    await opening;
    expect(engine.cancels, 1);
    expect(engine.media!.headers, {'X-Example': 'before'});
    expect(engine.media!.externalSubtitles, ['s.srt']);
    expect(engine.media!.autoPlay, isFalse);
    expect(engine.media!.startPosition.inMicroseconds, 1234567);
    await player.stop();
    expect(player.currentState.status, PlaybackStatus.idle);
    expect(player.currentState.hasMedia, isFalse);
  });

  test('typed media failure propagates without relabelling worker loss', () async {
    await player.initialize(config);
    final failure = PlaybackConnectionFailure(ConnectionReport(status: ConnectionStatus.authFailed));
    engine.failure = failure;
    await expectLater(player.open(const MediaOpenRequest(uri: 'episode')), throwsA(same(failure)));
    expect(player.currentState.status, isNot(PlaybackStatus.completed));
  });

  test('same URI drops delayed samples and waits for new output', () async {
    await player.initialize(config);
    const request = MediaOpenRequest(uri: 'episode');
    final seen = <int>[];
    player.telemetryStream.listen((t) => seen.add(t.outputWidth));
    await player.open(request);
    final probe = engine.probe = Completer<PlaybackTelemetry?>();
    engine.advance();
    final latePoll = player.pollTelemetry();
    player.cancelPendingOpen();
    await player.open(request);
    engine.metrics.add(const PlaybackTelemetry(outputWidth: 3840));
    probe.complete(const PlaybackTelemetry(outputWidth: 1920));
    expect(await latePoll, isNull);
    expect(await player.pollTelemetry(), isNull);
    expect(seen, isEmpty);
    engine.probe = null;
    engine.advance();
    await pumpEventQueue();
    expect(seen, [1280]);
  });

  test('paused metadata and playback below the bookmark use the actual clock', () async {
    await player.initialize(config);
    final seen = <int>[];
    player.telemetryStream.listen((t) => seen.add(t.outputWidth));
    const mark = Duration(seconds: 40);
    await player.open(const MediaOpenRequest(uri: 'a', autoPlay: false, startPosition: mark));
    expect((await player.pollTelemetry())!.outputWidth, 1280);
    expect(seen, isEmpty);
    await player.open(const MediaOpenRequest(uri: 'a', startPosition: mark));
    engine.advance();
    expect(await player.pollTelemetry(), isNull);
    expect(seen, isEmpty);
    engine.advance(2);
    await pumpEventQueue();
    expect(seen, [1280]);
    expect((await player.pollTelemetry())!.outputWidth, 1280);
  });

  test('telemetry, sanitized logs, track preferences and nullable margins survive IPC', () async {
    await player.initialize(config);
    await player.open(const MediaOpenRequest(uri: 'episode'));
    final telemetry = player.telemetryStream.first;
    engine.advance();
    expect((await player.pollTelemetry())!.outputWidth, 1280);
    expect((await telemetry).estimatedVfFps, 23.976);
    final log = player.logStream.first;
    final date = DateTime.fromMicrosecondsSinceEpoch(200001, isUtc: true);
    engine.logs.add(BackendLogEntry(
      level: BackendLogLevel.info, prefix: 'vo', message: 'ready', timestamp: date,
    ));
    expect((await log).timestamp, date);
    await player.setPreferredTrackLanguages(const PlaybackPreferences(
      preferredSubtitleLanguages: ['zh-Hans', 'zh-Hant'], preferredAudioLanguages: ['ja'],
    ));
    expect(engine.preferences!.preferredAudioLanguages, ['ja']);
    expect(engine.preferences!.preferredSubtitleLanguages, ['zh-Hans', 'zh-Hant']);
    expect(await player.readSubtitleMarginYOffset(secondary: false), isNull);
    expect(await player.readSubtitleMarginYOffset(secondary: true), -17);
  });

  test('quality filter must match the inspected runtime and byte-length escaping', () async {
    await player.initialize(config);
    const runtime = QualityRuntimeConfig(
      ajiDllPath: 'root/animejanai/inference/aji.dll',
      animejanaiConfPath: 'root/配置/aji.conf', modelDir: 'root/模型',
      rifeModelDir: 'root/rife', statsLogPath: 'root/stats',
    );
    final vf = MpvOptionCodec.buildAnimeJaNaiVfSpec(runtime, slot: 2);
    await expectLater(player.setEngineProperty('vf', vf), throwsStateError);
    player.readQualityConfig = () => runtime;
    await player.setEngineProperty('vf', vf);
    expect(engine.properties['vf'], vf);
    await expectLater(player.setEngineProperty('vf', '$vf,other'), throwsStateError);
    for (final enabled in [false, true, false]) {
      final sync = RifeSyncPolicy.propertiesFor(isRifeEnabled: enabled);
      for (final p in sync.entries) {
        await player.setEngineProperty(p.key, p.value);
        expect(engine.properties[p.key], p.value);
        expect(await player.getEngineProperty(p.key), p.value);
      }
    }
    await expectLater(player.setEngineProperty('tscale', 'invalid'), throwsFormatException);
    await player.setEngineProperty('af', 'lavfi=[dynaudnorm=f=150:g=15:p=0.9:m=10]');
    await player.sendEngineCommand(['vf-command', 'aji', 'slot', '2']);
    expect(engine.commands.single.last, '2');
  });
}
