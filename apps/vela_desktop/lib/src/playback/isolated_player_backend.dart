import 'dart:async';

import 'package:media_kit/media_kit.dart' as mk;
import 'package:vela_core/vela_core.dart';

import 'libmpv_plan_b_player_backend.dart';
import 'playback_state_codec.dart';
import 'playback_transport.dart';

typedef PlaybackSubtitleIdentity = ({int generation, SourceItemKey sourceKey, String? version});
typedef PlaybackSubtitleLoader = ({
  Future<bool> Function({
    required int generation,
    required SubtitleFetchDescriptor descriptor,
    required PlaybackSubtitleIdentity? Function() current,
    required Uri uri,
    required Map<String, String> headers,
    required Future<void> Function(String path) mount,
  }) load,
  Future<void> Function() cancel,
  Future<void> Function() dispose,
});

/// Implements the complete desktop capability surface without constructing
/// a local media_kit player. Only the UI process owns the window and the
/// subtitle identity callback. The transport owns admission and generations.
final class IsolatedPlayerBackend implements LibmpvPlanBPlayerBackend {
  IsolatedPlayerBackend({
    required this.surfaceHost,
    required PlaybackRpc rpc,
    this.mpvLogFile = '',
  }) : transport = rpc {
    _events = rpc.events.listen(_event);
  }

  @override
  final NativeVideoSurfaceHost surfaceHost;
  @override
  final String mpvLogFile;
  final PlaybackRpc transport;

  /// Read the active, inspected runtime at switch time (including BYOR).
  QualityRuntimeConfig? Function()? readQualityConfig;
  PlaybackSubtitleLoader Function()? createSubtitleLoader;

  final _states = StreamController<PlaybackState>.broadcast(sync: true);
  final _telemetry = StreamController<PlaybackTelemetry>.broadcast(sync: true);
  final _logs = StreamController<BackendLogEntry>.broadcast(sync: true);
  final _displays = StreamController<DisplayHdrState>.broadcast(sync: true);
  late final StreamSubscription<List<Object?>> _events;
  StreamSubscription<void>? _displayChanges;
  PlaybackState _state = const PlaybackState();
  DisplayHdrState _hdr = DisplayHdrState.unknown;
  String _diagnostics = 'unavailable';
  Map<String, String> _guards = const {};
  PlaybackSubtitleLoader? _subtitles;
  Object _mountScope = Object();
  Future<void>? _disposal;
  Future<void>? _initializing;
  bool _initialized = false;
  bool _initializationSent = false;
  bool _cancelled = false;
  bool _disposed = false;
  bool _observing = false;
  bool _displayDirty = false;
  int _displayQuery = 0;

  @override
  PlaybackState get currentState => _state;
  @override
  Stream<PlaybackState> get stateStream => _states.stream;
  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetry.stream;
  @override
  Stream<BackendLogEntry> get logStream => _logs.stream;
  @override
  DisplayHdrState get displayHdrState => _hdr;
  @override
  Stream<DisplayHdrState> get displayHdrStateStream => _displays.stream;
  @override
  String get displayDiagnostics => _diagnostics;
  @override
  Map<String, String> get appliedSubtitleGuardOptions => _guards;

  // These two protected hooks are native-only. Inheriting their implementation
  // would allow creation of an engine in the window process.
  @override
  void initializeMediaKit(String? path) => throw UnsupportedError('Worker only');
  @override
  mk.Player createPlayer(mk.PlayerConfiguration configuration) =>
      throw UnsupportedError('Worker only');

  bool get _stopped => _disposed || _cancelled;
  bool get _ready => _initialized && !_stopped;

  void _display(DisplayHdrState hdr, String diagnostics) {
    _diagnostics = diagnostics;
    if (_hdr == hdr) return;
    _hdr = hdr;
    _displays.add(hdr);
  }

  void _snapshot(Object? data) {
    final fields = PlaybackStateCodec.row(data, 4);
    final state = PlaybackStateCodec.decodeState(fields[0]);
    final guards = PlaybackStateCodec.fields(fields[1]);
    final hdr = PlaybackStateCodec.member(DisplayHdrState.values, fields[2]);
    final diagnostics = PlaybackStateCodec.text(fields[3]);
    // Replacing an engine keeps the parent-owned mounts of this item.
    _state = state;
    _guards = guards;
    _initialized = true;
    _display(hdr, diagnostics);
  }

  void _event(List<Object?> event) {
    if (_stopped) return;
    try {
      PlaybackStateCodec.row(event, 2);
      final data = event.last;
      switch (event.first) {
        case 'initialized':
          _snapshot(data);
        case 'state':
          final state = PlaybackStateCodec.decodeState(data);
          _state = state;
          _states.add(state);
        case 'telemetry':
          _telemetry.add(PlaybackStateCodec.decodeTelemetry(data));
        case 'log':
          _logs.add(PlaybackStateCodec.decodeLog(data));
        case 'hdr':
          final fields = PlaybackStateCodec.row(data, 2);
          _display(
            PlaybackStateCodec.member(DisplayHdrState.values, fields[0]),
            PlaybackStateCodec.text(fields[1]),
          );
        default:
          PlaybackStateCodec.invalid();
      }
    } on FormatException {
      _warn('Invalid playback event');
    }
  }

  void _warn(String message) {
    if (_disposed) return;
    _logs.add(BackendLogEntry(
      level: BackendLogLevel.warn,
      prefix: 'worker',
      message: message,
      timestamp: DateTime.now(),
    ));
  }

  Future<void> _notify(Future<void> Function() task) async {
    try {
      await task().timeout(const Duration(seconds: 5));
    } on PlaybackWorkerLost {
      // Recovery is owned by the transport. Never emit an error or EOF here.
    } catch (_) {
      _warn('Playback notification failed');
    }
  }

  Future<void> _send(String method, [List<Object?> args = const []]) async {
    if (!_ready) throw StateError('Playback worker not ready');
    await transport.call(method, args);
  }

  // Reads may race a stop, media switch or worker loss (the stats overlay and
  // quality monitor also issue them without awaiting a recovery decision).
  // Preserve the backend's unavailable result. Writes and open never use this.
  Future<Object?> _optionalRead(String method, [List<Object?> args = const []]) async {
    if (!_ready) return null;
    try {
      return await transport.call(method, args);
    } on PlaybackWorkerLost {
      return null;
    } on StateError {
      _warn('Playback observation unavailable');
      return null;
    }
  }

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    if (_disposed) throw StateError('Playback backend disposed');
    if (_initialized || _cancelled) return;
    await (_initializing ??= _initialize(config).whenComplete(() => _initializing = null));
  }

  Future<void> _initialize(PlayerBackendConfig config) async {
    final wid = await surfaceHost.acquireNativeHandle();
    if (_stopped) return;
    if (surfaceHost.mode != VideoSurfaceMode.nativeWindowHost || wid == null || wid <= 0) {
      throw StateError('Missing native video surface');
    }
    await transport.start(wid);
    if (_stopped) return;
    final host = surfaceHost;
    if (host is DisplayColorHost) {
      _displayChanges ??= host.displayChanges.listen((_) {
        if (_ready) {
          unawaited(_notify(refreshTargetPeak));
        } else {
          _displayDirty = true;
        }
      });
    }
    final hdr = await _queryHdr();
    if (_stopped) return;
    final args = PlaybackStateCodec.encodeConfig(config, hdr);
    _initializationSent = true;
    final ack = await transport.call('initialize', args);
    if (_stopped) return;
    // The event is also emitted when the transport recreates a lost worker.
    if (!_initialized) _snapshot(ack);
    if (_observing) await _notify(() => _send('setTelemetryObserved', [true]));
    if (_displayDirty && _ready) {
      _displayDirty = false;
      await _notify(refreshTargetPeak);
    }
  }

  @override
  void cancelInitialization() {
    if (_disposed || _cancelled || _initialized) return;
    _cancelled = true;
    if (_initializationSent) {
      unawaited(_notify(() async {
        await transport.call('cancelInitialization');
      }));
    }
  }

  Future<bool?> _queryHdr() async {
    final host = surfaceHost;
    if (host is! DisplayColorHost) return null;
    try {
      return await host.queryHdrEnabled();
    } catch (_) {
      // Unknown outputs retain the original automatic target peak policy.
      return null;
    }
  }

  @override
  Future<void> refreshTargetPeak() async {
    if (!_ready) return;
    final query = ++_displayQuery;
    final hdr = await _queryHdr();
    if (!_ready || query != _displayQuery) return;
    await _send('refreshTargetPeak', [hdr]);
  }

  @override
  Future<void> bindTargetPeak(
    PlayerBackendConfig config,
    Future<void> Function(String, Future<void> Function(String)) observe,
  ) async {
    // Real VO subscriptions are installed by the worker's original initialize.
    // An injected observer still lives in the caller's isolate.
    if (_stopped) return;
    for (final property in ['vo-configured', 'current-vo']) {
      if (_stopped) return;
      try {
        await observe(property, (_) => refreshTargetPeak());
      } catch (_) {
        _warn('Optional display observer unavailable');
      }
    }
    await refreshTargetPeak();
  }

  @override
  void setTelemetryObserved(bool observed) {
    if (_stopped || observed == _observing) return;
    _observing = observed;
    if (_ready) {
      unawaited(_notify(() => _send('setTelemetryObserved', [observed])));
    }
  }

  @override
  Future<PlaybackTelemetry?> pollTelemetry() async {
    final value = await _optionalRead('pollTelemetry');
    return value == null || !_ready ? null : PlaybackStateCodec.decodeTelemetry(value);
  }

  @override
  void cancelPendingOpen() {
    if (!_ready) return;
    unawaited(_notify(() => _send('cancelPendingOpen')));
    unawaited(_notify(_cancelSubtitles));
  }

  Future<void> _cancelSubtitles() async {
    _mountScope = Object();
    await _subtitles?.cancel();
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    final args = PlaybackStateCodec.encodeOpen(request);
    await Future.wait<void>([
      _send('open', args),
      if (_subtitles != null) _cancelSubtitles(),
    ]);
  }

  @override
  Future<void> stop() async {
    if (!_ready) return;
    await Future.wait<void>([
      _send('stop'),
      if (_subtitles != null) _cancelSubtitles(),
    ]);
  }

  @override
  Future<void> play() => _send('play');
  @override
  Future<void> pause() => _send('pause');
  @override
  Future<void> togglePlayPause() => _send('togglePlayPause');
  @override
  Future<void> seek(Duration position, {bool exact = false}) =>
      _send('seek', [position.inMicroseconds, exact]);
  @override
  Future<void> setRate(double rate) => _send('setRate', [rate]);
  @override
  Future<void> setVolume(double volume) async {
    if (volume.isFinite) await _send('setVolume', [volume]);
  }
  @override
  Future<void> setMuted(bool muted) => _send('setMuted', [muted]);
  @override
  Future<void> selectTrack(TrackType type, String trackId) =>
      _send('selectTrack', [type.index, trackId]);
  @override
  Future<void> setHwdec(String value, {bool waitForDecoder = false}) =>
      _send('setHwdec', [value, waitForDecoder]);
  @override
  Future<void> setVideoAspectPreset(VideoAspectPreset preset) =>
      _send('setVideoAspectPreset', [preset.index]);
  @override
  Future<void> setPreferredTrackLanguages(PlaybackPreferences preferences) =>
      _send('setPreferredTrackLanguages', [
        List<String>.of(preferences.preferredAudioLanguages),
        List<String>.of(preferences.preferredSubtitleLanguages),
      ]);

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (!_disposed) await _send('sendEngineCommand', List<String>.of(command));
  }

  @override
  Future<void> writeMpvProperty(String name, String value) =>
      setEngineProperty(name, value);

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (_disposed) return;
    if (name == 'vf' && value.isNotEmpty) {
      final config = readQualityConfig?.call();
      final slot = int.tryParse(value.substring(value.lastIndexOf('=') + 1));
      if (config == null || slot == null || slot < 0 ||
          value != MpvOptionCodec.buildAnimeJaNaiVfSpec(config, slot: slot)) {
        throw StateError('Unverified playback filter');
      }
      await _send('applyQuality', [
        config.ajiDllPath, config.animejanaiConfPath, config.modelDir,
        config.rifeModelDir, config.statsLogPath, slot,
      ]);
      return;
    }
    await _send('setEngineProperty', [name, value]);
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    final value = await _optionalRead('getEngineProperty', [name]);
    return value == null ? null : PlaybackStateCodec.text(value, max: 524288);
  }

  @override
  Future<bool> supportsSubtitleMarginOffset() async {
    final value = await _optionalRead('supportsSubtitleMarginOffset');
    return value != null && PlaybackStateCodec.flag(value);
  }

  Future<int?> _readMargin(String method, bool secondary) async {
    final value = await _optionalRead(method, [secondary]);
    return value == null ? null : PlaybackStateCodec.integer(value);
  }

  @override
  Future<int?> readSubtitleMarginY({required bool secondary}) =>
      _readMargin('readSubtitleMarginY', secondary);
  @override
  Future<int?> readSubtitleMarginYOffset({required bool secondary}) =>
      _readMargin('readSubtitleMarginYOffset', secondary);
  @override
  Future<void> writeSubtitleMarginY({required bool secondary, required int value}) async {
    if (_ready) await _send('writeSubtitleMarginY', [secondary, value]);
  }
  @override
  Future<void> writeSubtitleMarginYOffset({required bool secondary, required int value}) async {
    if (_ready) await _send('writeSubtitleMarginYOffset', [secondary, value]);
  }
  @override
  Future<String?> readActiveSubtitleText({required bool secondary}) async {
    return PlaybackStateCodec.optionalText(
      await _optionalRead('readActiveSubtitleText', [secondary]),
    );
  }

  @override
  Future<bool> loadExternalSubtitle({
    required int generation,
    required SubtitleFetchDescriptor descriptor,
    required PlaybackSubtitleIdentity? Function() current,
    required Uri uri,
    required Map<String, String> headers,
  }) async {
    if (!_ready || !_state.hasMedia || _state.status == PlaybackStatus.opening) {
      return false;
    }
    final expected = (
      generation: generation, sourceKey: descriptor.sourceKey, version: descriptor.version,
    );
    final loader = _subtitles ??= createSubtitleLoader?.call();
    if (loader == null) return false;
    final scope = _mountScope;
    bool live() => _ready && identical(scope, _mountScope);
    String? mounted;
    final accepted = await loader.load(
      generation: generation,
      descriptor: descriptor,
      uri: uri,
      headers: headers,
      current: () => live() ? current() : null,
      mount: (path) async {
        final before = await getEngineProperty('track-list/count');
        if (!live() || current() != expected) throw StateError('Stale subtitle');
        final rpc = transport;
        if (rpc is PlaybackTransport) {
          await rpc.mountSubtitle(path);
        } else {
          await sendEngineCommand(['sub-add', path, 'auto']);
        }
        if (before == await getEngineProperty('track-list/count')) {
          throw StateError('Subtitle unavailable');
        }
        mounted = path;
      },
    );
    final path = mounted;
    final rpc = transport;
    if (accepted && path != null && rpc is PlaybackTransport && live() && current() == expected) {
      rpc.retainSubtitle(path, () => live() && current() == expected);
    }
    return accepted;
  }

  @override
  Future<void> disposeKeepingSurfaceHost() =>
      _disposal ??= _release(releaseSurfaceHost: false);
  @override
  Future<void> dispose() => _disposal ??= _release(releaseSurfaceHost: true);

  Future<void> _release({required bool releaseSurfaceHost}) async {
    _disposed = true;
    try {
      // A synchronous listener (including Stream.first) may dispose the player
      // inside transport.events.add. Stop admission now, close off that stack.
      await Future<void>.microtask(transport.close);
    } finally {
      await _displayChanges?.cancel();
      await _events.cancel();
      await _subtitles?.dispose();
      if (releaseSurfaceHost) await surfaceHost.dispose();
      await Future.wait<void>([
        _states.close(), _telemetry.close(), _logs.close(), _displays.close(),
      ]);
    }
  }
}
