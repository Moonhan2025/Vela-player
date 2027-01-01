import 'dart:async';

import 'package:vela_core/vela_core.dart';

import 'libmpv_plan_b_player_backend.dart';
import 'playback_state_codec.dart';

/// The worker can observe the owner's display but cannot operate the window.
abstract interface class WorkerDisplayColorHost implements DisplayColorHost {
  void updateHdr(bool? value);
}

/// Session-local adapter. The owner of the transport checks generation and
/// sequence numbers. Dispatch starts immediately so cancel can interrupt open.
final class PlaybackCommandRouter {
  PlaybackCommandRouter(
    this._backend,
    this._emit, {
    required this.libmpvPath,
  }) {
    _watch(_backend.stateStream, (state) {
      if (_waitFor != null && _waitFor != state.status) return;
      _waitFor = null;
      _emit('state', PlaybackStateCodec.encodeState(state));
      _syncSampling(state);
      _publishDisplay();
    });
    _watch(_backend.logStream, (value) {
      _emit('log', PlaybackStateCodec.encodeLog(value));
    });
    _watch(_backend.displayHdrStateStream, (_) => _publishDisplay());
  }

  final LibmpvPlanBPlayerBackend _backend;
  final void Function(String, Object?) _emit;
  final String? libmpvPath;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  bool _disposed = false;
  bool _ready = false;
  bool _cancelled = false;
  PlaybackStatus? _waitFor;
  (DisplayHdrState, String)? _display;
  Timer? _timer;
  Object? _media;
  Duration? _lastPosition;
  bool _observed = false;
  bool _opened = false;
  bool _advanced = false;
  bool _initialSample = false;
  Future<PlaybackTelemetry?>? _polling;

  // The backend's broadcast has no request identity. A late sample started on
  // A must never confirm video output on B, including a same-URI reopen.
  void _endMedia() {
    _timer?.cancel();
    _timer = null;
    _polling = null;
    _media = null;
    _lastPosition = null;
    _opened = false;
    _advanced = false;
    _initialSample = false;
    _waitFor = PlaybackStatus.idle;
  }

  void _syncSampling(PlaybackState state) {
    if (!_opened || _disposed) return;
    // The requested bookmark can be beyond the actual seek landing point.
    final previous = _lastPosition;
    if (state.hasMedia) _lastPosition = state.position;
    if (state.isPlaying && state.hasMedia && previous != null && state.position > previous) {
      _advanced = true;
    }
    if (!state.isPlaying || !_observed) {
      _timer?.cancel();
      _timer = null;
    }
    if (!_advanced || !state.isPlaying) return;
    final begin = _observed && _timer == null;
    if (begin) {
      _timer = Timer.periodic(const Duration(milliseconds: 500), (_) => unawaited(_tick()));
    }
    if (begin || !_initialSample) unawaited(_tick());
  }

  Future<void> _tick() async {
    try {
      await _sample();
    } catch (_) {
      if (!_disposed) {
        _emit('log', PlaybackStateCodec.encodeLog(BackendLogEntry(
          level: BackendLogLevel.warn, prefix: 'worker',
          message: 'Playback telemetry unavailable', timestamp: DateTime.now(),
        )));
      }
    }
  }

  Future<PlaybackTelemetry?> _sample() {
    final media = _media;
    if (media == null || !_opened || _disposed) return Future.value();
    if (!_advanced) {
      final state = _backend.currentState;
      if (!state.hasMedia || state.status != PlaybackStatus.paused) return Future.value();
      // Paused opens can supply metadata but cannot establish advancing output.
      return _readSample(media, publish: false);
    }
    return _polling ??= _readSample(media, publish: true).whenComplete(() {
      if (_media == media) _polling = null;
    });
  }

  Future<PlaybackTelemetry?> _readSample(Object media, {required bool publish}) async {
    final value = await _backend.pollTelemetry();
    if (_disposed || _media != media || value == null) return null;
    final state = _backend.currentState;
    if (!publish) return state.status == PlaybackStatus.paused && state.hasMedia ? value : null;
    if (!state.hasMedia || !(state.isPlaying || state.status == PlaybackStatus.paused)) {
      return null;
    }
    _initialSample = true;
    _emit('telemetry', PlaybackStateCodec.encodeTelemetry(value));
    _publishDisplay();
    return value;
  }

  void _watch<T>(Stream<T> source, void Function(T) send) {
    _subscriptions.add(source.listen((value) {
      if (!_disposed) send(value);
    }));
  }

  void _updateHdr(Object? hdr) {
    final surface = _backend.surfaceHost;
    if (surface is! WorkerDisplayColorHost) {
      throw StateError('Missing worker display');
    }
    surface.updateHdr(hdr == null ? null : PlaybackStateCodec.flag(hdr));
  }

  void _publishDisplay() {
    if (_disposed) return;
    final next = (_backend.displayHdrState, _backend.displayDiagnostics);
    if (_display == next) return;
    _display = next;
    _emit('hdr', [next.$1.index, next.$2]);
  }

  Future<Object?> dispatch(String method, List<Object?> args) async {
    if (_disposed) throw StateError('Playback router closed');
    void size(int n) => PlaybackStateCodec.row(args, n);
    final text = PlaybackStateCodec.text;
    final flag = PlaybackStateCodec.flag;
    final integer = PlaybackStateCodec.integer;
    final number = PlaybackStateCodec.number;
    switch (method) {
      case 'initialize':
        final config = PlaybackStateCodec.decodeConfig(args);
        if (config.libmpvPath != libmpvPath) PlaybackStateCodec.invalid();
        _updateHdr(args[4]);
        await _backend.initialize(config);
        if (_disposed || _cancelled) return null;
        _ready = true;
        final snapshot = <Object?>[
          PlaybackStateCodec.encodeState(_backend.currentState),
          _backend.appliedSubtitleGuardOptions,
          _backend.displayHdrState.index,
          _backend.displayDiagnostics,
        ];
        _emit('initialized', snapshot);
        return snapshot;
      case 'cancelInitialization':
        size(0);
        if (!_ready) _cancelled = true;
        _backend.cancelInitialization();
        return null;
      case 'cancelPendingOpen':
        size(0);
        _endMedia();
        _backend.cancelPendingOpen();
        return null;
    }
    if (!_ready) throw StateError('Playback worker not ready');
    switch (method) {
      case 'open':
        final request = PlaybackStateCodec.decodeOpen(args);
        _endMedia();
        final ticket = _media = Object();
        _waitFor = PlaybackStatus.opening;
        await _backend.open(request);
        if (!_disposed && _media == ticket) {
          _opened = true;
          _syncSampling(_backend.currentState);
        }
      case 'stop':
        size(0);
        _endMedia();
        await _backend.stop();
      case 'play':
        size(0);
        await _backend.play();
      case 'pause':
        size(0);
        await _backend.pause();
      case 'togglePlayPause':
        size(0);
        await _backend.togglePlayPause();
      case 'seek':
        size(2);
        await _backend.seek(Duration(microseconds: integer(args[0])), exact: flag(args[1]));
      case 'setRate':
        size(1);
        await _backend.setRate(number(args[0]));
      case 'setVolume':
        size(1);
        await _backend.setVolume(number(args[0]));
      case 'setMuted':
        size(1);
        await _backend.setMuted(flag(args[0]));
      case 'selectTrack':
        size(2);
        await _backend.selectTrack(
          PlaybackStateCodec.member(TrackType.values, args[0]),
          text(args[1], empty: false),
        );
      case 'setTelemetryObserved':
        size(1);
        _observed = flag(args.first);
        _syncSampling(_backend.currentState);
      case 'pollTelemetry':
        size(0);
        final value = await _sample();
        return value == null ? null : PlaybackStateCodec.encodeTelemetry(value);
      case 'refreshTargetPeak':
        size(1);
        // The backend's own displayChanges listener refreshes its VO, including
        // the configured numeric override. It remains subscribed on rebuilds.
        _updateHdr(args.first);
      case 'setHwdec':
        size(2);
        await _backend.setHwdec(
          PlaybackStateCodec.hwdec(args[0]),
          waitForDecoder: flag(args[1]),
        );
      case 'setVideoAspectPreset':
        size(1);
        await _backend.setVideoAspectPreset(
          PlaybackStateCodec.member(VideoAspectPreset.values, args.first),
        );
      case 'setPreferredTrackLanguages':
        size(2);
        await _backend.setPreferredTrackLanguages(PlaybackPreferences(
          preferredAudioLanguages: PlaybackStateCodec.texts(args[0]),
          preferredSubtitleLanguages: PlaybackStateCodec.texts(args[1]),
        ));
      case 'getEngineProperty':
        size(1);
        final name = text(args.first);
        if (!_readable.contains(name) && !_writable.contains(name)) {
          PlaybackStateCodec.invalid();
        }
        return _backend.getEngineProperty(name);
      case 'setEngineProperty':
        size(2);
        final name = text(args[0]);
        final value = text(args[1], max: 262144);
        if (!_writable.contains(name) ||
            (name == 'tscale' && value != 'oversample') ||
            ((name == 'vf' || name == 'glsl-shaders') && value.isNotEmpty) ||
            (name == 'af' && !_validAudioFilter(value))) {
          PlaybackStateCodec.invalid();
        }
        if (name == 'hwdec') PlaybackStateCodec.hwdec(value);
        await _backend.setEngineProperty(name, value);
      case 'applyQuality':
        size(6);
        // Only an exact, parent-verified QualityRuntimeConfig is transported.
        // Rebuild the length-prefixed filter here. Never accept raw vf chains.
        final path = _localPath(args[0]).replaceAll('\\', '/');
        if (!path.toLowerCase().endsWith('/animejanai/inference/aji.dll')) {
          PlaybackStateCodec.invalid();
        }
        final config = QualityRuntimeConfig(
          ajiDllPath: path,
          animejanaiConfPath: _localPath(args[1]),
          modelDir: _localPath(args[2]),
          rifeModelDir: _localPath(args[3]),
          statsLogPath: _localPath(args[4]),
        );
        final slot = integer(args[5]);
        if (slot < 0) PlaybackStateCodec.invalid();
        await _backend.setEngineProperty(
          'vf', MpvOptionCodec.buildAnimeJaNaiVfSpec(config, slot: slot),
        );
      case 'sendEngineCommand':
        await _backend.sendEngineCommand(_command(args));
      case 'supportsSubtitleMarginOffset':
        size(0);
        return _backend.supportsSubtitleMarginOffset();
      case 'readSubtitleMarginY':
        size(1);
        return _backend.readSubtitleMarginY(secondary: flag(args.first));
      case 'writeSubtitleMarginY':
        size(2);
        await _backend.writeSubtitleMarginY(
          secondary: flag(args[0]), value: integer(args[1]),
        );
      case 'readSubtitleMarginYOffset':
        size(1);
        return _backend.readSubtitleMarginYOffset(secondary: flag(args.first));
      case 'writeSubtitleMarginYOffset':
        size(2);
        await _backend.writeSubtitleMarginYOffset(
          secondary: flag(args[0]), value: integer(args[1]),
        );
      case 'readActiveSubtitleText':
        size(1);
        return _backend.readActiveSubtitleText(secondary: flag(args.first));
      default:
        PlaybackStateCodec.invalid();
    }
    _publishDisplay();
    return null;
  }

  static const _readable = {
    'audio-device-list', 'chapter-list', 'video-codec', 'audio-codec',
    'width', 'height', 'fps', 'video-params', 'video-params/w', 'video-params/h',
    'video-params/pixelformat', 'video-params/hw-pixelformat',
    'video-params/primaries', 'audio-params/samplerate', 'audio-params/channel-count',
    'file-format', 'container-fps', 'estimated-vf-fps', 'display-fps',
    'demuxer-cache-duration', 'sid', 'aid', 'current-tracks/sub/id',
    'current-tracks/audio/id', 'track-list/count', 'vo', 'current-vo', 'gpu-api',
    'hwdec-current', 'vulkan-queue-count', 'blend-subtitles', 'target-peak',
    'frame-drop-count', 'decoder-frame-drop-count', 'seeking', 'pause',
    'video-out-params/w', 'video-out-params/h', 'speed', 'mute',
  };

  static const _writable = {
    ...MpvPostProcessConfig.baselinePropertyNames,
    'vf', 'hwdec', 'video-sync', 'interpolation', 'tscale', 'hr-seek-framedrop',
    'volume', 'volume-max', 'af', 'audio-device', 'audio-exclusive',
    'audio-normalize-downmix', 'audio-pitch-correction', 'audio-channels',
    'audio-spdif', 'audio-delay', 'sub-delay', 'sub-scale', 'sub-pos',
    'sub-fonts-dir', 'secondary-sid', 'alang', 'slang',
    'video-aspect-override', 'panscan', 'keepaspect',
  };

  static bool _validAudioFilter(String value) {
    if (value.isEmpty) return true;
    if (!value.startsWith('lavfi=[') || !value.endsWith(']')) return false;
    final filters = value.substring(7, value.length - 1).split(',');
    return filters.every((f) =>
        f == 'dynaudnorm=f=150:g=15:p=0.9:m=10' ||
        RegExp(r'^equalizer=f=\d+:width_type=o:width=1\.0:g=-?\d+(\.\d+)?$').hasMatch(f));
  }

  static String _localPath(Object? raw) {
    final path = PlaybackStateCodec.text(raw, empty: false);
    if (path.contains('://') || path.contains('\n') || path.contains('\r')) {
      PlaybackStateCodec.invalid();
    }
    return path;
  }

  // Keep the command vocabulary finite. In particular, no generic native
  // command, shell execution, media load, script, or window operation.
  static List<String> _command(List<Object?> args) {
    final command = PlaybackStateCodec.texts(args, max: 4);
    switch (command) {
      case ['frame-step'] || ['frame-back-step'] || ['no-osd', 'seek', '0', 'exact']:
        return command;
      case ['vf-command', 'aji', 'slot', final slot]:
        if (RegExp(r'^\d+$').hasMatch(slot)) return command;
      case ['change-list', 'glsl-shaders', 'append' || 'remove', final path]:
        if (RegExp(r'\.(glsl|hook)$', caseSensitive: false).hasMatch(_localPath(path))) {
          return command;
        }
      case ['screenshot-to-file', final path, 'video' || 'subtitles']:
        if (_localPath(path).toLowerCase().endsWith('.png')) return command;
      case ['sub-add', final path, 'auto' || 'select'] ||
           ['audio-add', final path, 'select']:
        _localPath(path);
        return command;
    }
    PlaybackStateCodec.invalid();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _endMedia();
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
  }
}
