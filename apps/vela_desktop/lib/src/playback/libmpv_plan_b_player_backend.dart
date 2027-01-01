import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart' as mk;
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/playback_auth_session.dart';
import '../media/remote/subtitles/secure_external_subtitle_loader.dart';

/// [PlayerBackend] implementation powered by `libmpv` via `package:media_kit`
/// running in Windows Plan B (`vo=gpu-next`, `gpu-api=vulkan`, `wid`).
class LibmpvPlanBPlayerBackend
    implements
        PlaybackTelemetryControl,
        DisplayHdrStateProvider,
        SubtitleAvoidanceControl {
  LibmpvPlanBPlayerBackend({
    required this.surfaceHost, this.mpvLogFile = '',
    this._telemetryInterval = const Duration(milliseconds: 500),
  });
  @override
  final NativeVideoSurfaceHost surfaceHost;

  /// Optional local `mpv` log path (machine-local `vela_runtime.json` only).
  final String mpvLogFile;

  /// Safe subtitle defaults preventing GPU ASS rasterization VRAM spikes
  /// (+3.7GB on RTX GPUs) and frame-deadline subtitle drops.
  static const Map<String, String> vramSafeSubtitleOptions = <String, String>{
    'sub-gpu-raster': 'no',
    'sub-render-ahead-frames': '0',
    'sub-ass-render-threads': '1',
    'sub-present-guard-ms': '0',
  };

  /// External subtitle folders discovered next to the media file.
  ///
  /// mpv separates path-list values with `;` on Windows because `:` appears
  /// in drive letters; POSIX hosts keep the default `:`.
  static String subFilePaths({required bool isWindows}) => isWindows ? 'Subs;Subtitles;字幕' : 'Subs:Subtitles:字幕';

  /// Probes each option before setting it so builds lacking experimental
  /// libmpv options skip cleanly without emitting `mpv` error logs.
  static Future<Map<String, String>> applyOptionalOptions({
    required Map<String, String> options, required Future<bool> Function(String name) supportsOption,
    required Future<void> Function(String name, String value) applyOption,
  }) async {
    final applied = <String, String>{};
    for (final entry in options.entries) {
      try {
        if (await supportsOption(entry.key)) {
          await applyOption(entry.key, entry.value);
          applied[entry.key] = entry.value;
        }
      } catch (_) {
        // Non-fatal: skip unsupported or read-only options quietly.
      }
    }
    return Map<String, String>.unmodifiable(applied);
  }
  final Duration _telemetryInterval;
  final StreamController<PlaybackState> _stateController = StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController = StreamController<BackendLogEntry>.broadcast();
  final StreamController<DisplayHdrState> _displayHdrStateController =
      StreamController<DisplayHdrState>.broadcast();
  final Map<String, bool> _supportedSubtitleOptions = <String, bool>{};
  final List<StreamSubscription<dynamic>> _subscriptions = <StreamSubscription<dynamic>>[];

  mk.Player? _player;
  final _auth = PlaybackAuthSession();
  SecureExternalSubtitleLoader? _subtitles;
  Timer? _telemetryTimer;
  bool _observed = false;
  PlaybackState _state = const PlaybackState();
  Map<String, String> _appliedSubtitleGuardOptions = const <String, String>{};
  Future<void> Function()? _pendingRetention;
  bool _retentionAttempted = false;
  double _volumeMax = 200.0;
  bool _explicitlyMuted = false;
  bool _initialized = false;
  bool _polling = false;
  bool _disposed = false;
  bool _initializationCancelled = false;
  bool get _initializationStopped => _disposed || _initializationCancelled;
  Future<void>? _initializing;
  Future<void>? _disposal;
  DisplayHdrState _displayHdrState = DisplayHdrState.unknown;
  int _trackMediaGeneration = 0;
  int _trackReadRevision = 0;
  bool _trackMediaReady = false;
  bool _eofCompleted = false;
  _SanitizedLogMirror? _logMirror;

  Map<String, String> get appliedSubtitleGuardOptions => _appliedSubtitleGuardOptions;

  mk.NativePlayer get _native {
    final player = _player;
    if (player == null) throw StateError('LibmpvPlanBPlayerBackend has not been initialized.');
    return player.platform as mk.NativePlayer;
  }
  @override PlaybackState get currentState => _state;
  @override Stream<PlaybackState> get stateStream => _stateController.stream;
  @override Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;
  @override Stream<BackendLogEntry> get logStream => _logController.stream;
  @override DisplayHdrState get displayHdrState => _displayHdrState;
  @override Stream<DisplayHdrState> get displayHdrStateStream => _displayHdrStateController.stream;

  @protected
  void initializeMediaKit(String? path) => mk.MediaKit.ensureInitialized(libmpv: path);

  @protected
  mk.Player createPlayer(mk.PlayerConfiguration configuration) => mk.Player(configuration: configuration);

  /// Shutdown can stop a pending initialization before releasing playback.
  void cancelInitialization() {
    if (!_initialized) _initializationCancelled = true;
  }

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    if (_disposed) throw StateError('Cannot initialize a disposed PlayerBackend.');
    if (_initialized || _initializationCancelled) return;
    await (_initializing ??= _initialize(config).whenComplete(() => _initializing = null));
  }

  Future<void> _initialize(PlayerBackendConfig config) async {
    initializeMediaKit(config.libmpvPath);
    final wid = await surfaceHost.acquireNativeHandle();
    if (_initializationStopped) return;
    if (surfaceHost.mode == VideoSurfaceMode.nativeWindowHost && (wid == null || wid == 0)) {
      throw StateError('Plan B NativeVideoSurfaceHost returned wid=0.');
    }
    if (_initializationStopped) return;
    final player = createPlayer(mk.PlayerConfiguration(
        vo: config.vo, osc: false, libass: true, pitch: false, logLevel: _mapLogLevel(config.logLevel),
    ));
    if (_initializationStopped) {
      await player.dispose();
      return;
    }
    _player = player;
    _attachStreamListeners(player);
    if (_initializationStopped) return;
    await player.handle;
    if (_initializationStopped) return;
    _native.onLoadHooks.add(_auth.onLoad);
    _native.onLoadHooks.add(_applyNetworkOptions);
    _subtitles = SecureExternalSubtitleLoader();
    if (wid != null && wid > 0) {
      await _native.setProperty('wid', '$wid');
      if (_initializationStopped) return;
    }
    await _native.setProperty('vo', config.vo);
    if (_initializationStopped) return;
    await _native.setProperty('gpu-api', config.gpuApi);
    if (_initializationStopped) return;
    await _native.setProperty('vulkan-queue-count', '${config.vulkanQueueCount}');
    if (_initializationStopped) return;
    await _native.setProperty('hwdec', config.hwdec);
    if (_initializationStopped) return;
    await _native.setProperty('vid', 'auto');
    if (_initializationStopped) return;
    await _native.setProperty('ao', config.audioOutput);
    if (_initializationStopped) return;
    await _native.setProperty('audio-exclusive', config.audioExclusive ? 'yes' : 'no');
    if (_initializationStopped) return;
    await _native.setProperty('audio-buffer', config.audioBufferSeconds.toStringAsFixed(2));
    if (_initializationStopped) return;
    await _native.setProperty('blend-subtitles', config.blendSubtitles ? 'yes' : 'no');
    if (_initializationStopped) return;
    await _native.setProperty('cache-on-disk', 'no');
    if (_initializationStopped) return;
    await _native.setProperty('window-dragging', 'no');
    if (_initializationStopped) return;
    // Keep ASS subtitle rendering on single-threaded CPU libass to prevent
    // VRAM spikes on RTX GPUs; probe first so older libmpv builds stay log-clean.
    final supportedProps = await _readSupportedProperties();
    if (_initializationStopped) return;
    final guards = await applyOptionalOptions(
      options: vramSafeSubtitleOptions,
      supportsOption: (name) async {
        if (_initializationStopped) return false;
        if (supportedProps.contains(name) || supportedProps.contains('options/$name')) return true;
        final optType = await _readProp('option-info/$name/type');
        return !_initializationStopped && optType.isNotEmpty;
      },
      applyOption: (name, value) async {
        if (!_initializationStopped) await _native.setProperty(name, value);
      },
    );
    if (_initializationStopped) return;
    _appliedSubtitleGuardOptions = guards;
    // Keep external subtitle discovery and ASS styling responsive.
    await _native.setProperty('sub-auto', 'fuzzy');
    if (_initializationStopped) return;
    // Windows path lists need `;`; `:` would split `D:` drive letters.
    await _native.setProperty('sub-file-paths', subFilePaths(isWindows: Platform.isWindows));
    if (_initializationStopped) return;
    if (mpvLogFile.trim().isNotEmpty) {
      final mirror = _SanitizedLogMirror(_normalizePath(mpvLogFile));
      final started = await mirror.start();
      if (_initializationStopped) { await mirror.close(); return; }
      if (started) _logMirror = mirror;
    }
    if (_initializationStopped) return;
    await bindTargetPeak(config, (property, listener) => _native.observeProperty(property, listener));
    if (_initializationStopped) return;
    _supportedSubtitleOptions.clear();
    for (final property in [
      'aid', 'sid',
      'current-tracks/audio/id',
      'current-tracks/sub/id',
    ]) {
      await _native.observeProperty(property, (_) => _refreshTracks());
      if (_initializationStopped) return;
    }
    await _native.observeProperty('mute', (value) async {
      if (!_disposed) _publishMute(value == 'yes');
    });
    if (_initializationStopped) return;
    await _native.observeProperty('speed', (value) async {
      final rate = double.tryParse(value);
      if (!_disposed && rate != null && rate != _state.rate) _emitState(_state.copyWith(rate: rate));
    });
    if (_initializationStopped) return;
    await _native.observeProperty('eof-reached', (value) async {
      if (_disposed) return;
      final normalized = value.trim().toLowerCase();
      if (normalized == 'yes' || normalized == 'true') {
        _publishNaturalEof();
      } else if (normalized == 'no' || normalized == 'false') {
        _eofCompleted = false;
      }
    });
    if (_initializationStopped) return;
    _initialized = true;
    _emitState(_state.copyWith(status: PlaybackStatus.idle));
  }
  @override
  void setTelemetryObserved(bool observed) {
    if (_disposed || observed == _observed) return;
    _observed = observed;
    _syncTelemetryTimer();
    if (observed && _state.isPlaying) unawaited(pollTelemetry());
  }

  void _syncTelemetryTimer() {
    if (!_initialized || _disposed || !_observed || !_state.isPlaying) {
      _telemetryTimer?.cancel();
      _telemetryTimer = null;
      return;
    }
    _telemetryTimer ??= Timer.periodic(_telemetryInterval, (_) {
      unawaited(pollTelemetry());
    });
  }

  void _listenDuringInitialization<T>(Stream<T> stream, void Function(T) onData) {
    if (_initializationStopped) return;
    final subscription = stream.listen(onData);
    // A synchronous onListen may have re-entered disposal before listen returned.
    if (_initializationStopped) {
      unawaited(subscription.cancel());
      return;
    }
    _subscriptions.add(subscription);
  }

  void _attachStreamListeners(mk.Player player) {
    if (_initializationStopped) return;
    _listenDuringInitialization(player.stream.playing, (playing) {
      if (_disposed || !_trackMediaReady) return;
      if (!playing && player.state.completed) {
        _publishNaturalEof();
        return;
      }
      if (playing) _eofCompleted = false;
      final status = _state.currentUri == null ? PlaybackStatus.idle
          : (playing ? PlaybackStatus.playing : PlaybackStatus.paused);
      _emitState(_state.copyWith(status: status));
    });
    _listenDuringInitialization(player.stream.buffering, (buffering) {
      if (_disposed || !_trackMediaReady || _state.currentUri == null) return;
      if (_eofCompleted && player.state.completed) {
        if (!buffering) _publishNaturalEof();
        return;
      }
      if (!buffering && player.state.completed) {
        _publishNaturalEof();
        return;
      }
      if (buffering) {
        _emitState(_state.copyWith(status: PlaybackStatus.buffering));
      } else {
        final status = player.state.playing ? PlaybackStatus.playing : PlaybackStatus.paused;
        _emitState(_state.copyWith(status: status));
      }
    });
    _listenDuringInitialization(player.stream.completed, (completed) {
      if (_disposed || !_trackMediaReady) return;
      if (!completed) {
        _eofCompleted = false;
        return;
      }
      if (player.state.completed) _publishNaturalEof();
    });
    _listenDuringInitialization(player.stream.position, (position) {
      if (_disposed || !_trackMediaReady) return;
      _emitState(_state.copyWith(position: position));
    });
    _listenDuringInitialization(player.stream.duration, (duration) {
      if (_disposed) return;
      _emitState(_state.copyWith(duration: duration));
    });
    _listenDuringInitialization(player.stream.buffer, (buffered) {
      if (_disposed) return;
      _emitState(_state.copyWith(buffered: buffered));
    });
    _listenDuringInitialization(player.stream.volume, (volume) {
      if (_disposed) return;
      _emitState(
        _state.copyWith(
          volume: volume, isMuted: _explicitlyMuted || volume <= 0.001,
        ),
      );
    });
    _listenDuringInitialization(player.stream.tracks, (_) => unawaited(_refreshTracks()));
    _listenDuringInitialization(player.stream.track, (_) => unawaited(_refreshTracks()));
    _listenDuringInitialization(player.stream.log, (log) {
      if (_disposed) return;
      final safe = _auth.log(log.prefix, log.text);
      if (safe == null) return;
      final sanitized = _sanitizeLogEntry(safe.prefix, safe.message);
      if (sanitized == null) return;
      final entry = BackendLogEntry(
        level: _parseLogLevel(log.level), prefix: sanitized.prefix, message: sanitized.message,
        timestamp: DateTime.now(),
      );
      _logMirror?.add(_formatMirrorLine(entry));
      if (!_logController.isClosed) _logController.add(entry);
    });
    // media_kit derives stream.error from unscoped logs including optional
    // decoders. Only a structured terminal event can fail a media open.
  }

  Future<void> _refreshTracks() async {
    if (_disposed || !_trackMediaReady) return;
    final revision = ++_trackReadRevision;
    final generation = _trackMediaGeneration;
    final player = _ensureReady();
    bool isCurrent() => !_disposed && _trackMediaReady && revision == _trackReadRevision &&
        generation == _trackMediaGeneration;
    final tracks = await readSelectedTracks(
      player.state.tracks, videoId: player.state.track.video.id, readProperty: getEngineProperty,
      isCurrent: isCurrent,
    );
    if (tracks != null && isCurrent()) _emitState(_state.copyWith(tracks: tracks));
  }

  @visibleForTesting
  static Future<List<TrackInfo>?> readSelectedTracks(
    mk.Tracks tracks, {
    required String videoId,
    required Future<String?> Function(String) readProperty,
    required bool Function() isCurrent,
  }) async {
    Future<String?> readId(String property, String type) async {
      final id = (await readProperty(property))?.trim();
      if (!isCurrent() || id == 'no') return null;
      if (int.tryParse(id ?? '') != null) return id;
      // current-tracks redirects to the selected entry in mpv's track-list.
      return (await readProperty('current-tracks/$type/id'))?.trim();
    }
    final ids = await Future.wait([readId('aid', 'audio'), readId('sid', 'sub')]);
    if (!isCurrent()) return null;
    final [audioId, subtitleId] = ids;
    return <TrackInfo>[
      for (final v in tracks.video)
        if (v.id != 'auto' && v.id != 'no')
          TrackInfo(
            id: v.id, type: TrackType.video, title: v.title, language: v.language, codec: v.codec,
            isDefault: v.isDefault ?? false, isSelected: v.id == videoId,
          ),
      for (final a in tracks.audio)
        if (a.id != 'auto' && a.id != 'no')
          TrackInfo(
            id: a.id, type: TrackType.audio, title: a.title, language: a.language, codec: a.codec,
            isDefault: a.isDefault ?? false, isSelected: a.id == audioId, isExternal: a.uri,
          ),
      for (final s in tracks.subtitle)
        if (s.id != 'auto' && s.id != 'no')
          TrackInfo(
            id: s.id, type: TrackType.subtitle, title: s.title, language: s.language, codec: s.codec,
            isDefault: s.isDefault ?? false, isSelected: s.id == subtitleId, isExternal: s.uri || s.data,
          ),
    ];
  }

  static Map<String, String> networkOptions(String? uri) {
    if (uri == null || !RegExp(r'^https?://',caseSensitive: false).hasMatch(uri) ||
        (Uri.tryParse(uri)?.host.isEmpty ?? true)) {
      return const {};
    }
    return const {
      'file-local-options/cache': 'yes',
      'file-local-options/demuxer-max-bytes': '134217728',
      'file-local-options/demuxer-readahead-secs': '25',
      'file-local-options/network-timeout': '15',
    };
  }

  // mpv restores file-local options on unload, including failed opens.
  Future<void> _applyNetworkOptions() async {
    final options = networkOptions(_state.currentUri);
    if (options.isEmpty) return;
    if (await _readProp('path') != _state.currentUri) return;
    for (final option in options.entries) {
      try {
        await _native.setProperty(option.key, option.value);
      } catch (_) {
        // Optional tuning must never reject a playable stream.
      }
    }
  }

  VoidCallback? _cancelOpening;
  void cancelPendingOpen() {
    _pendingRetention = null;
    // Invalidate even a request still preparing its track properties.
    if (!_trackMediaReady) {
      ++_trackMediaGeneration;
      _auth.cancel();
    }
    _cancelOpening?.call();
  }

  // Subscribe before stop/load, without draining media_kit's own event queue.
  Future<bool> _load(mk.Player player, mk.Media media, bool play) async {
    final api = _native.mpv;
    final client = api.mpv_create_client(_native.ctx, nullptr);
    if (client == nullptr) throw StateError('mpv client unavailable');
    final result = Completer<String?>();
    int? entry;
    var loaded = false, video = false, videoReady = false;
    void finish([String? failure]) {
      if (!result.isCompleted) result.complete(failure);
    }
    void cancel() => finish();
    _cancelOpening = cancel;
    void drain(Pointer<Void> _) {
      while (!result.isCompleted) {
        final event = api.mpv_wait_event(client, 0).ref;
        switch (event.event_id) {
          case mpv.mpv_event_id.MPV_EVENT_NONE:
            return;
          case mpv.mpv_event_id.MPV_EVENT_START_FILE:
            final start = event.data.cast<mpv.mpv_event_start_file>().ref;
            entry = start.playlist_entry_id;
            loaded = false;
          case mpv.mpv_event_id.MPV_EVENT_FILE_LOADED:
            if (entry == null) continue;
            loaded = true;
            if (video) { videoReady = true; finish(); }
          case mpv.mpv_event_id.MPV_EVENT_END_FILE:
            final end = event.data.cast<mpv.mpv_event_end_file>().ref;
            if (entry != end.playlist_entry_id) continue;
            if (end.reason == mpv.mpv_end_file_reason.MPV_END_FILE_REASON_ERROR) {
              finish('mpv end-file error ${end.error}');
            } else if (loaded) {
              finish();
            }
            entry = null;
        }
      }
    }
    final wake = NativeCallable<Void Function(Pointer<Void>)>.listener(drain);
    final params = player.stream.videoParams.listen((value) {
      video = (value.w ?? 0) > 0;
      if (loaded && video && !result.isCompleted) { videoReady = true; finish(); }
    });
    final timer = Timer(const Duration(seconds: 10), () {
      // A loaded audio-only file has no video parameters.
      finish(loaded ? null : 'mpv open timeout');
    });
    try {
      api.mpv_set_wakeup_callback(client, wake.nativeFunction, nullptr);
      await player.open(media, play: play);
      final failure = await result.future;
      if (failure != null) throw StateError(failure);
      return videoReady && entry != null;
    } finally {
      finish();
      timer.cancel();
      if (_cancelOpening == cancel) _cancelOpening = null;
      api.mpv_set_wakeup_callback(client, nullptr, nullptr);
      api.mpv_destroy(client);
      wake.close();
      await params.cancel();
    }
  }

  @override Future<void> open(MediaOpenRequest request) async {
    cancelPendingOpen();
    PlaybackAuthSession.evictIncoming(request.uri);
    final player = _ensureReady();
    final generation = ++_trackMediaGeneration;
    _trackMediaReady = false;
    _eofCompleted = false;
    if (request.headers.isNotEmpty) { // Snapshot headers before asynchronous redirects.
      request = MediaOpenRequest(uri: request.uri,
          headers: Map.unmodifiable(request.headers), autoPlay: request.autoPlay,
          startPosition: request.startPosition, externalSubtitles: request.externalSubtitles);
    }
    bool current() => !_disposed && generation == _trackMediaGeneration;
    await _auth.ordered(() async {
      if (!current()) return;
      var opened = false;
      try {
        if (_auth.hasProtectedMedia) await player.stop();
        await _subtitles?.cancel();
        await _auth.reset(_native);
        if (!current()) return;
        final uri = PlaybackAuthSession.safeUri(request);
        await _open(player, request, uri, generation, current);
        opened = current();
      } on PlaybackConnectionFailure {
        if (current()) rethrow;
      } catch (_) {
        if (current()) throw StateError('Media open failed');
      } finally {
        if (!opened) {
          _pendingRetention = null;
          _trackMediaReady = false;
          try {
            await player.stop();
          } finally {
            await _auth.reset(_native);
          }
        }
      }
    });
  }

  Future<void> _open(mk.Player player, MediaOpenRequest request, String uri,
      int generation, bool Function() current) async {
    _emitState(PlaybackState(
        status: PlaybackStatus.opening, currentUri: uri, position: request.startPosition,
        duration: Duration.zero, buffered: Duration.zero, rate: _state.rate, volume: _state.volume,
        isMuted: _state.isMuted, tracks: const <TrackInfo>[],
    ));
    // A manual numeric selection can otherwise outlive a file with a similar
    // track list. Each new file starts with mpv selection before series memory.
    await _native.setProperty('aid', 'auto');
    await _native.setProperty('sid', 'auto');
    if (_disposed || generation != _trackMediaGeneration) return;
    var video = false;
    await _auth.load(
      native: _native, request: request, uri: uri, current: current,
      open: (media) async { video = await _load(player, media, request.autoPlay); },
    );
    if (_disposed || generation != _trackMediaGeneration) return;
    await refreshTargetPeak();
    await retainVideoOutput(this, video, current, _readProp,
        (k, v) => _native.setProperty(k, v, waitForInitialization: false));
    if (!current()) return;
    _trackMediaReady = true;
    _emitState(_state.copyWith(position: player.state.position));
    await _refreshTracks();
    if (_disposed || generation != _trackMediaGeneration) return;
    for (final subPath in request.externalSubtitles) {
      if (subPath.trim().isNotEmpty && !subPath.contains('://')) {
        try {
          await sendEngineCommand(<String>['sub-add', subPath, 'auto']);
        } catch (_) {
          // An optional local track must not fail video playback.
        }
        if (_disposed || generation != _trackMediaGeneration) return;
      }
    }
    _emitState(_state.copyWith(
        status: request.autoPlay ? PlaybackStatus.playing : PlaybackStatus.paused,
    ));
    await pollTelemetry();
  }

  Future<bool> loadExternalSubtitle({
    required int generation, required SubtitleFetchDescriptor descriptor,
    required SubtitleIdentity? Function() current, required Uri uri, required Map<String, String> headers,
  }) async {
    final loader = _subtitles;
    if (!_trackMediaReady || _disposed || loader == null) return false;
    final media = _trackMediaGeneration;
    return loader.load(
      generation: generation, descriptor: descriptor, uri: uri, headers: headers,
      current: () => !_disposed && _trackMediaReady && media == _trackMediaGeneration ? current() : null,
      mount: (path) async {
        // NativePlayer.command silently logs negative mpv return codes.
        final before = await _readProp('track-list/count');
        if (media != _trackMediaGeneration || _disposed ||
            current() != (generation: generation, sourceKey: descriptor.sourceKey,
                version: descriptor.version)) {
          throw StateError('Stale subtitle');
        }
        await sendEngineCommand(['sub-add', path, 'auto']);
        if (before == await _readProp('track-list/count')) throw StateError('Subtitle unavailable');
      },
    );
  }

  PlayerBackendConfig? _peakConfig;
  int _peakRevision = 0;
  String _displayDiagnostics = 'unavailable';
  String get displayDiagnostics => _displayDiagnostics;

  @visibleForTesting
  Future<void> bindTargetPeak(
    PlayerBackendConfig config,
    Future<void> Function(String, Future<void> Function(String)) observe,
  ) async {
    if (_initializationStopped) return;
    _peakConfig = config;
    final host = surfaceHost;
    if (host is DisplayColorHost) {
      _listenDuringInitialization(host.displayChanges, (_) => unawaited(refreshTargetPeak()));
    }
    for (final name in ['vo-configured', 'current-vo']) {
      if (_initializationStopped) return;
      try {
        await observe(name, (value) {
          final check = _pendingRetention;
          if (check != null && (value == 'yes' || value == 'gpu-next')) {
            unawaited(_auth.ordered(check));
          }
          return refreshTargetPeak();
        });
      } catch (_) {
        // Older players may not expose both notifications.
      }
    }
    if (!_initializationStopped) await refreshTargetPeak();
  }

  @visibleForTesting
  Future<void> refreshTargetPeak() async {
    final config = _peakConfig;
    if (_disposed || config == null) return;
    final revision = ++_peakRevision;
    final host = surfaceHost;
    bool? hdr;
    try {
      if (host is DisplayColorHost) hdr = await host.queryHdrEnabled();
    } catch (_) {
      // Leave unknown outputs on mpv's automatic policy.
    }
    if (_initializationStopped || revision != _peakRevision) return;
    _publishDisplayHdrState(hdr);
    try {
      final peak = config.resolveTargetPeak(hdr);
      await setEngineProperty('target-peak', peak);
      if (_disposed || revision != _peakRevision) return;
      final mode = switch (hdr) {
        true => 'G2084/P2020 HDR',
        false => 'G22/P709 SDR',
        null => 'Unknown',
      };
      final manual = config.mpvTargetPeak?.toString() == peak;
      _displayDiagnostics = 'DXGI $mode target-peak=$peak override=$manual';
    } catch (_) {
      if (!_disposed && revision == _peakRevision) {
        _displayDiagnostics = 'DXGI target-peak write failed';
      }
      // A VO teardown may race the write. The next configured VO reapplies it.
    }
  }

  static DisplayHdrState _mapDisplayHdrState(bool? hdr) => switch (hdr) {
    true => DisplayHdrState.hdr,
    false => DisplayHdrState.sdr,
    null => DisplayHdrState.unknown,
  };

  void _publishDisplayHdrState(bool? hdr) {
    final next = _mapDisplayHdrState(hdr);
    if (_disposed || next == _displayHdrState) return;
    _displayHdrState = next;
    if (!_displayHdrStateController.isClosed) _displayHdrStateController.add(next);
  }

  // Retain an existing video output across files. Never prime an empty wid.
  @visibleForTesting
  static Future<void> retainVideoOutput(LibmpvPlanBPlayerBackend backend, bool video,
      bool Function() active, Future<String> Function(String) read,
      Future<void> Function(String, String) set) async {
    if (!video || backend._retentionAttempted || !active()) return;
    Future<void> check() async {
      bool current() => backend._pendingRetention == check && active() && !backend._eofCompleted;
      if (!current() || await read('current-vo') != 'gpu-next' || !current() ||
          (int.tryParse(await read('video-out-params/w')) ?? 0) <= 0 || !current() ||
          (int.tryParse(await read('video-out-params/h')) ?? 0) <= 0 || !current() ||
          await read('vo-configured') != 'yes' || !current() ||
          await read('eof-reached') != 'no' || !current()) {
        return;
      }
      backend._pendingRetention = null;
      backend._retentionAttempted = true;
      try {
        await set('force-window', 'yes');
        if (active() && await read('force-window') != 'yes' && active()) {
          debugPrint('Video output retention was not confirmed.');
        }
      } catch (_) {
        debugPrint('Could not retain the video output between files.');
      }
    }
    backend._pendingRetention = check;
    await check();
  }

  static String _normalizePath(String input) => input.trim().replaceAll('\\', '/');

  @override Future<void> play() async => _ensureReady().play();

  @override Future<void> pause() async => _ensureReady().pause();

  @override Future<void> togglePlayPause() async {
    if (!_state.hasMedia) return;
    await _ensureReady().playOrPause();
  }

  @override Future<void> seek(Duration position, {bool exact = false}) async {
    final player = _ensureReady();
    _eofCompleted = false;
    final clamped = position < Duration.zero ? Duration.zero : position;
    if (exact) {
      await _native.command(<String>[
        'seek',
        (clamped.inMilliseconds / 1000.0).toStringAsFixed(4),
        'absolute+exact',
      ]);
      _emitState(_state.copyWith(position: clamped));
    } else {
      await player.seek(clamped);
    }
  }

  @override Future<void> setRate(double rate) async {
    await _ensureReady().setRate(rate);
  }

  @override Future<void> setVolume(double volume) async {
    if (volume.isFinite) await setEngineProperty('volume', volume.clamp(0.0, _volumeMax).toString());
  }

  @override Future<void> setMuted(bool muted) async {
    await _native.setProperty('mute', muted ? 'yes' : 'no');
    if (!_disposed) _publishMute(muted);
  }

  void _publishMute(bool muted) {
    _explicitlyMuted = muted;
    final effectiveMute = muted || _state.volume <= 0.001;
    if (_state.isMuted != effectiveMute) _emitState(_state.copyWith(isMuted: effectiveMute));
  }

  @override Future<void> selectTrack(TrackType type, String trackId) async {
    final player = _ensureReady();
    switch (type) {
      case TrackType.video:
        if (trackId == 'no') {
          await player.setVideoTrack(mk.VideoTrack.no());
        } else if (trackId == 'auto') {
          await player.setVideoTrack(mk.VideoTrack.auto());
        } else {
          final match = player.state.tracks.video.where((t) => t.id == trackId).firstOrNull;
          await player.setVideoTrack(match ?? mk.VideoTrack(trackId, null, null));
        }
      case TrackType.audio:
        if (trackId == 'no') {
          await player.setAudioTrack(mk.AudioTrack.no());
        } else if (trackId == 'auto') {
          await player.setAudioTrack(mk.AudioTrack.auto());
        } else {
          final match = player.state.tracks.audio.where((t) => t.id == trackId).firstOrNull;
          await player.setAudioTrack(match ?? mk.AudioTrack(trackId, null, null));
        }
      case TrackType.subtitle:
        if (trackId == 'no') {
          await player.setSubtitleTrack(mk.SubtitleTrack.no());
        } else if (trackId == 'auto') {
          await player.setSubtitleTrack(mk.SubtitleTrack.auto());
        } else if (trackId.startsWith('uri:')) {
          await player.setSubtitleTrack(mk.SubtitleTrack.uri(trackId.substring(4)));
        } else {
          final match = player.state.tracks.subtitle.where((t) => t.id == trackId).firstOrNull;
          await player.setSubtitleTrack(match ?? mk.SubtitleTrack(trackId, null, null));
        }
    }
  }

  @override Future<void> stop() async {
    if (!_initialized || _disposed) return;
    cancelPendingOpen();
    _trackMediaGeneration++;
    _trackMediaReady = false;
    _eofCompleted = false;
    await _auth.ordered(() async {
      try {
        await _player?.stop();
      } finally {
        await _subtitles?.cancel();
        await _auth.reset(_native);
      }
    });
    _emitState(PlaybackState(
        status: PlaybackStatus.idle, rate: _state.rate, volume: _state.volume, isMuted: _state.isMuted,
    ));
  }

  Future<void> setHwdec(String value, {bool waitForDecoder = false}) async {
    final mediaGeneration = _trackMediaGeneration;
    await setEngineProperty('hwdec', value);
    if (!_disposed && await getEngineProperty('hwdec') != value) {
      throw StateError('libmpv did not apply hwdec=$value');
    }
    if (!waitForDecoder || _disposed || !currentState.hasMedia) return;
    // mpv refreshes playback after changing hwdec. Let that seek drain old
    // frames before the caller activates the AnimeJaNai filter.
    var waiting = true;
    Future<void> waitForDecoderRestart() async {
      while (waiting && !_disposed && mediaGeneration == _trackMediaGeneration) {
        final decoder = await getEngineProperty('hwdec-current');
        if (decoder == value && await getEngineProperty('seeking') == 'no') return;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
    }
    await waitForDecoderRestart().timeout(
      const Duration(milliseconds: 250),
      onTimeout: () {
        waiting = false;
      },
    );
  }

  Future<void> setVideoAspectPreset(VideoAspectPreset preset) async {
    await setEngineProperty('video-aspect-override', preset.mpvAspectOverride);
    await setEngineProperty('panscan', preset.mpvPanscan.toString());
    await setEngineProperty('keepaspect', preset.mpvKeepAspect ? 'yes' : 'no');
  }

  Future<void> setPreferredTrackLanguages(PlaybackPreferences preferences) async {
    await setEngineProperty('alang', preferences.preferredAudioLanguages.join(','));
    await setEngineProperty('slang', preferences.preferredSubtitleLanguages.join(','));
  }

  @override Future<void> setEngineProperty(String name, String value) async {
    if (_disposed) return;
    await writeMpvProperty(name, value);
    if (_disposed || !_requiresPropertyReadback(name)) return;
    // media_kit's string setter does not surface mpv's return code.
    final actual = await getEngineProperty(name);
    if (_disposed) return;
    final number = double.tryParse(value);
    final appliedNumber = double.tryParse(actual ?? '');
    final sameNumber = number != null && appliedNumber != null && (number - appliedNumber).abs() < 0.00001;
    if (actual != value && !sameNumber) throw StateError('mpv did not apply $name.');
    if (name == 'volume-max' && appliedNumber != null && appliedNumber.isFinite && appliedNumber > 0) {
      _volumeMax = appliedNumber;
    }
  }

  @protected
  Future<void> writeMpvProperty(String name, String value) => _native.setProperty(name, value);

  static bool _requiresPropertyReadback(String name) =>
      MpvPostProcessConfig.baselinePropertyNames.contains(name) || const {
        'secondary-sid', 'sub-scale', 'sub-pos', 'sub-fonts-dir',
        'sub-margin-y', 'sub-margin-y-offset',
        'secondary-sub-margin-y', 'secondary-sub-margin-y-offset',
        'audio-exclusive', 'audio-device', 'volume-max',
      }.contains(name);

  Future<bool> _probeOptionSupported(String optionName) async {
    if (_disposed) return false;
    final cached = _supportedSubtitleOptions[optionName];
    if (cached != null) return cached;
    var supported = false;
    try {
      final optType = await getEngineProperty('option-info/$optionName/type');
      supported = optType != null && optType.trim().isNotEmpty;
    } catch (_) {
      supported = false;
    }
    if (!_disposed) _supportedSubtitleOptions[optionName] = supported;
    return supported;
  }

  static int? _parseIntProperty(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final asInt = int.tryParse(trimmed);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(trimmed);
    if (asDouble != null && asDouble.isFinite) return asDouble.round();
    return null;
  }
  @override Future<bool> supportsSubtitleMarginOffset() => _probeOptionSupported('sub-margin-y-offset');
  @override Future<int?> readSubtitleMarginY({required bool secondary}) => _readOptionalIntMarginProperty(
        secondary ? 'secondary-sub-margin-y' : 'sub-margin-y',
        probeOption: secondary,
      );
  @override
  Future<void> writeSubtitleMarginY({
    required bool secondary, required int value,
  }) => _writeOptionalIntMarginProperty(
    secondary ? 'secondary-sub-margin-y' : 'sub-margin-y',
    value,
    probeOption: secondary,
  );
  @override
  Future<int?> readSubtitleMarginYOffset({required bool secondary}) => _readOptionalIntMarginProperty(
        secondary ? 'secondary-sub-margin-y-offset' : 'sub-margin-y-offset',
        probeOption: true,
      );
  @override
  Future<void> writeSubtitleMarginYOffset({
    required bool secondary, required int value,
  }) => _writeOptionalIntMarginProperty(
    secondary ? 'secondary-sub-margin-y-offset' : 'sub-margin-y-offset',
    value,
    probeOption: true,
  );

  Future<int?> _readOptionalIntMarginProperty(
    String prop, {
    required bool probeOption,
  }) async {
    if (_disposed) return null;
    if (probeOption && !await _probeOptionSupported(prop)) return null;
    try {
      return _parseIntProperty(await getEngineProperty(prop));
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeOptionalIntMarginProperty(
    String prop,
    int value, {
    required bool probeOption,
  }) async {
    if (_disposed) return;
    if (probeOption && !await _probeOptionSupported(prop)) return;
    await setEngineProperty(prop, '$value');
  }
  @override Future<String?> readActiveSubtitleText({required bool secondary}) async {
    if (_disposed) return null;
    final prop = secondary ? 'secondary-sub-text' : 'sub-text';
    try {
      return await getEngineProperty(prop);
    } catch (_) {
      return null;
    }
  }
  @override Future<String?> getEngineProperty(String name) async {
    if (_disposed || !_initialized) return null;
    if (name == 'audio-device-list') {
      // media_kit already observes this node property as structured data.
      return jsonEncode([
        for (final device in _ensureReady().state.audioDevices)
          {'name': device.name, 'description': device.description},
      ]);
    }
    try {
      final native = _native;
      final value = await native.getProperty(name);
      if (name.endsWith('http-header-fields') && value.isNotEmpty) return null;
      if (value.isEmpty && MpvPostProcessConfig.baselinePropertyNames.contains(name) &&
          (await native.getProperty('option-info/$name/type')).isEmpty) {
        return null;
      }
      return value;
    } catch (_) {
      return null;
    }
  }

  @override Future<void> sendEngineCommand(List<String> command) async {
    if (_disposed) return;
    final native = _native;
    if (command.length == 4 && command[0] == 'change-list' && command[1] == 'glsl-shaders' &&
        const {'append', 'remove'}.contains(command[2])) {
      final previous = await native.getProperty('glsl-shaders');
      await native.command(command);
      if (!_disposed && await native.getProperty('glsl-shaders') == previous) {
        throw StateError('mpv did not update glsl-shaders.');
      }
      return;
    }
    await native.command(command);
    if (command.firstOrNull == 'audio-add') await _refreshTracks();
  }

  /// Polls live `libmpv` properties into [telemetryStream].
  @override Future<PlaybackTelemetry?> pollTelemetry() async {
    if (_disposed || !_initialized || _polling) return null;
    _polling = true;
    try {
      final [vo, currentVo, gpuApi, hwdec, hwdecCurrent, vf, videoSync,
        interp, fpsRaw, dropsRaw, decDropsRaw, wRaw, hRaw] = await Future.wait(const [
            'vo', 'current-vo', 'gpu-api', 'hwdec', 'hwdec-current', 'vf',
            'video-sync', 'interpolation', 'estimated-vf-fps', 'frame-drop-count',
            'decoder-frame-drop-count', 'video-out-params/w', 'video-out-params/h',
          ].map(_readProp));
      final telemetry = PlaybackTelemetry(
        vo: vo, currentVo: currentVo, gpuApi: gpuApi, hwdec: hwdec, hwdecCurrent: hwdecCurrent, vf: vf,
        videoSync: videoSync, interpolation: interp == 'yes' || interp == 'true',
        estimatedVfFps: double.tryParse(fpsRaw), frameDropCount: int.tryParse(dropsRaw) ?? 0,
        decoderFrameDropCount: int.tryParse(decDropsRaw) ?? 0, outputWidth: int.tryParse(wRaw) ?? 0,
        outputHeight: int.tryParse(hRaw) ?? 0,
      );
      if (!_telemetryController.isClosed) _telemetryController.add(telemetry);
      return telemetry;
    } finally {
      _polling = false;
    }
  }

  Future<Set<String>> _readSupportedProperties() async {
    final raw = await _readProp('property-list');
    if (raw.trim().isEmpty) return const <String>{};
    return raw.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
  }

  Future<String> _readProp(String key) async {
    try {
      return await _native.getProperty(key);
    } catch (_) {
      return '';
    }
  }

  mk.Player _ensureReady() {
    if (_disposed) throw StateError('LibmpvPlanBPlayerBackend is disposed.');
    final player = _player;
    if (player == null || !_initialized) throw StateError('LibmpvPlanBPlayerBackend is not initialized.');
    return player;
  }

  void _publishNaturalEof() {
    if (_disposed || !_trackMediaReady) return;
    final current = _state;
    if (current.currentUri == null || current.status == PlaybackStatus.idle ||
        current.status == PlaybackStatus.error || current.status == PlaybackStatus.opening ||
        (current.errorMessage?.trim().isNotEmpty ?? false)) {
      return;
    }
    final playerState = _player?.state;
    final duration = current.duration > Duration.zero ? current.duration
        : (playerState?.duration ?? Duration.zero);
    final playerPosition = playerState?.position ?? Duration.zero;
    final position = playerPosition > current.position ? playerPosition : current.position;
    if (_eofCompleted && current.status == PlaybackStatus.completed) {
      if (position != current.position || duration != current.duration) {
        _emitState(current.copyWith(position: position, duration: duration));
      }
      return;
    }
    _pendingRetention = null;
    _eofCompleted = true;
    _emitState(current.copyWith(
        status: PlaybackStatus.completed, position: position, duration: duration,
    ));
  }

  void _emitState(PlaybackState next) {
    final changed = _state.isPlaying != next.isPlaying;
    _state = next;
    if (changed) _syncTelemetryTimer();
    if (!_stateController.isClosed) _stateController.add(next);
  }

  static bool reportsLostCudaContext(BackendLogEntry entry) => entry.level.index >= BackendLogLevel.error.index &&
      PlaybackAuthSession.isCudaContextLoss(entry.prefix, entry.message);

  static final RegExp _logUrlPattern = RegExp(
    r'''(?:https?|wss?|ftp)://[^\s"'<>]+''',
    caseSensitive: false,
  );
  static final RegExp _logQueryPattern = RegExp(r'''[^\s"'<>]+\?[^\s"'<>]+''');
  static final RegExp _logLongPathTokenPattern = RegExp(r'''/[A-Za-z0-9_-]{24,}(?=[/\s"'<>]|$)''');
  static final RegExp _logOpaqueTokenPattern = RegExp(r'\b[A-Za-z0-9_-]{32,}\b');
  static final RegExp _credentialLogPattern = RegExp(
    r'http-header-fields|proxy-authorization|authorization|x-emby-token|'
    r'x-mediabrowser-token|cookie|set-cookie|\b(?:basic|bearer)\s+|'
    r'\b(?:token|password|passwd|secret|api[-_]?key)\b|'
    r'https?://[^/\s]*@',
    caseSensitive: false,
  );
  static const int _maxMirrorMessageLength = 2048;

  static ({String prefix, String message})? _sanitizeLogEntry(
    String prefix,
    String message,
  ) {
    if (_credentialLogPattern.hasMatch(prefix) || _credentialLogPattern.hasMatch(message)) return null;
    final safePrefix = _redactLogText(prefix);
    var safeMessage = _redactLogText(message);
    if (_credentialLogPattern.hasMatch(safePrefix) || _credentialLogPattern.hasMatch(safeMessage)) {
      return null;
    }
    if (safeMessage.length > _maxMirrorMessageLength) {
      safeMessage = '${safeMessage.substring(0, _maxMirrorMessageLength)}...[truncated]';
    }
    return (prefix: safePrefix, message: safeMessage);
  }

  static String _redactLogText(String input) {
    var text = input;
    text = text.replaceAll(_logUrlPattern, '<redacted-url>');
    text = text.replaceAll(_logQueryPattern, '<redacted-url>');
    text = text.replaceAll(_logLongPathTokenPattern, '/<redacted>');
    text = text.replaceAll(_logOpaqueTokenPattern, '<redacted>');
    return text;
  }

  static String _formatMirrorLine(BackendLogEntry entry) {
    final prefix = entry.prefix.isEmpty ? '' : '[${entry.prefix}] ';
    return '${entry.timestamp.toUtc().toIso8601String()} '
        '[${entry.level.name.toUpperCase()}] $prefix${entry.message}\n';
  }

  static mk.MPVLogLevel _mapLogLevel(BackendLogLevel level) {
    return switch (level) {
      BackendLogLevel.trace => mk.MPVLogLevel.trace,
      BackendLogLevel.debug => mk.MPVLogLevel.debug,
      BackendLogLevel.info => mk.MPVLogLevel.info,
      BackendLogLevel.warn => mk.MPVLogLevel.warn,
      BackendLogLevel.error => mk.MPVLogLevel.error,
      BackendLogLevel.fatal => mk.MPVLogLevel.error,
    };
  }

  static BackendLogLevel _parseLogLevel(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'trace' => BackendLogLevel.trace,
      'debug' || 'v' => BackendLogLevel.debug,
      'info' => BackendLogLevel.info,
      'warn' => BackendLogLevel.warn,
      'error' => BackendLogLevel.error,
      'fatal' => BackendLogLevel.fatal,
      _ => BackendLogLevel.info,
    };
  }
  @override Future<void> dispose() => _dispose(releaseSurfaceHost: true);

  /// Keeps the window channel alive for a close request after mpv shuts down.
  Future<void> disposeKeepingSurfaceHost() => _dispose(releaseSurfaceHost: false);

  Future<void> _dispose({required bool releaseSurfaceHost}) =>
      _disposal ??= _release(releaseSurfaceHost: releaseSurfaceHost);

  Future<void> _release({required bool releaseSurfaceHost}) async {
    _disposed = true;
    cancelPendingOpen();
    _telemetryTimer?.cancel();
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    final player = _player;
    if (player != null) {
      try {
        await _auth.ordered(() async {
          await _subtitles?.dispose();
          if (_initialized) await _auth.clear(_native);
        });
        await (player.platform as mk.NativePlayer).command(<String>['quit']);
      } catch (_) {
        // Even if the property or quit command failed, release the player.
      }
      await player.dispose();
      _player = null;
    }
    _supportedSubtitleOptions.clear();
    final mirror = _logMirror;
    _logMirror = null;
    await mirror?.close();
    if (releaseSurfaceHost) await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
    await _displayHdrStateController.close();
  }
}

final class _SanitizedLogMirror {
  _SanitizedLogMirror(this._path);

  static const int _maxPendingLines = 128;
  static const int _maxBytes = 2 * 1024 * 1024;
  final String _path;
  IOSink? _sink;
  Future<void> _tail = Future<void>.value();
  int _pending = 0;
  int _reservedBytes = 0;
  bool _closed = false;
  bool _failed = false;

  Future<bool> start() async {
    try {
      final file = File(_path);
      final parent = file.parent;
      if (!await parent.exists()) await parent.create(recursive: true);
      await file.writeAsString('', flush: true);
      final sink = file.openWrite(mode: FileMode.append, encoding: utf8);
      sink.done.then<void>(
        (_) {},
        onError: (Object _) {
          _failed = true;
        },
      );
      _sink = sink;
      return true;
    } catch (_) {
      _sink = null;
      _failed = true;
      return false;
    }
  }

  void add(String line) {
    if (_closed || _failed || _sink == null) return;
    if (_pending >= _maxPendingLines) return;
    final bytes = utf8.encode(line);
    if (_reservedBytes + bytes.length > _maxBytes) {
      _failed = true;
      return;
    }
    _pending++;
    _reservedBytes += bytes.length;
    _tail = _tail.then((_) async {
          _pending--;
          final sink = _sink;
          if (_failed || sink == null) return;
          try {
            sink.write(line);
          } catch (_) {
            _failed = true;
          }
        }).catchError((Object _) {
          _failed = true;
        });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _tail;
    } catch (_) {}
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      await sink.flush();
    } catch (_) {}
    try {
      await sink.close();
    } catch (_) {}
  }
}
