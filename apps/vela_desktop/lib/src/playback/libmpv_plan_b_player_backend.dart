import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart' as mk;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

/// [PlayerBackend] implementation powered by `libmpv` via `package:media_kit`
/// running in Windows Plan B (`vo=gpu-next`, `gpu-api=vulkan`, `wid`).
class LibmpvPlanBPlayerBackend implements PlaybackTelemetryControl {
  LibmpvPlanBPlayerBackend({
    required this.surfaceHost,
    this.mpvDanmakuEnabled = false,
    this.danmuApiEndpoint = '',
    this.danmuApiServersSpec = '',
    this.mpvLogFile = '',
    this._telemetryInterval = const Duration(milliseconds: 500),
  });

  @override
  final NativeVideoSurfaceHost surfaceHost;

  /// When true, the vendored `uosc_danmaku` mpv script renders danmaku into
  /// the Plan B Vulkan video host instead of the Flutter canvas overlay.
  final bool mpvDanmakuEnabled;
  final String danmuApiEndpoint;

  /// `url|label,url|label` spec written to the classic script `api_server`
  /// option (弹弹play proxy first, local sidecar second) so the script can
  /// fetch the same rich pools as the Flutter overlay.
  final String danmuApiServersSpec;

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
  static String subFilePaths({required bool isWindows}) =>
      isWindows ? 'Subs;Subtitles;字幕' : 'Subs:Subtitles:字幕';

  /// Probes each option before setting it so builds lacking experimental
  /// libmpv options skip cleanly without emitting `mpv` error logs.
  static Future<Map<String, String>> applyOptionalOptions({
    required Map<String, String> options,
    required Future<bool> Function(String name) supportsOption,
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
  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController =
      StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController =
      StreamController<BackendLogEntry>.broadcast();

  final List<StreamSubscription<dynamic>> _subscriptions =
      <StreamSubscription<dynamic>>[];

  mk.Player? _player;
  Timer? _telemetryTimer;
  bool _observed = false;
  PlaybackState _state = const PlaybackState();
  Map<String, String> _appliedSubtitleGuardOptions = const <String, String>{};
  String _vo = 'gpu-next';
  double _volumeMax = 200.0;
  bool _explicitlyMuted = false;
  bool _initialized = false;
  bool _polling = false;
  bool _disposed = false;
  int _trackMediaGeneration = 0;
  int _trackReadRevision = 0;
  bool _trackMediaReady = false;
  bool _classicDanmakuReady = false;
  bool _mpvDanmakuScriptReady = false;
  int _mpvDanmakuCount = 0;

  Map<String, String> get appliedSubtitleGuardOptions =>
      _appliedSubtitleGuardOptions;

  /// True once the classic mpv-OSD danmaku script was injected successfully.
  bool get classicDanmakuActive => _classicDanmakuReady;

  /// True once `user-data/uosc_danmaku/danmaku-count` is readable.
  bool get mpvDanmakuScriptReady => _mpvDanmakuScriptReady;

  /// Comments currently held by the `uosc_danmaku` script (post-merge).
  int get mpvDanmakuCount => _mpvDanmakuCount;

  /// Style/behaviour options mirrored from `uosc_danmaku.conf` (opacity, font,
  /// scroll time, xN merging) so classic mode matches the mpv.net reference.
  static const Map<String, String> classicDanmakuOptions = <String, String>{
    'auto_load': 'no',
    'auto_fallback_search': 'no',
    'autoload_local_danmaku': 'yes',
    'autoload_for_url': 'yes',
    'vf_fps': 'no',
    'merge_tolerance': '1',
    'max_screen_danmaku': '28',
    'chConvert': '1',
    'fontname': 'Microsoft YaHei',
    'fontsize': '36',
    'bold': 'yes',
    'outline': '1',
    'shadow': '0',
    'opacity': '0.38',
    'displayarea': '0.55',
    'scrolltime': '12',
    'fixtime': '5',
  };

  mk.NativePlayer get _native {
    final player = _player;
    if (player == null) {
      throw StateError('LibmpvPlanBPlayerBackend has not been initialized.');
    }
    return player.platform as mk.NativePlayer;
  }

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    if (_disposed) {
      throw StateError('Cannot initialize a disposed PlayerBackend.');
    }
    if (_initialized) return;
    _vo = config.vo;

    mk.MediaKit.ensureInitialized(libmpv: config.libmpvPath);

    final wid = await surfaceHost.acquireNativeHandle();
    if (surfaceHost.mode == VideoSurfaceMode.nativeWindowHost &&
        (wid == null || wid == 0)) {
      throw StateError('Plan B NativeVideoSurfaceHost returned wid=0.');
    }

    final player = mk.Player(
      configuration: mk.PlayerConfiguration(
        vo: config.vo,
        osc: false,
        libass: true,
        pitch: false,
        logLevel: _mapLogLevel(config.logLevel),
      ),
    );
    _player = player;

    _attachStreamListeners(player);

    await player.handle;
    if (wid != null && wid > 0) {
      await _native.setProperty('wid', '$wid');
    }
    await _native.setProperty('vo', config.vo);
    await _native.setProperty('gpu-api', config.gpuApi);
    await _native.setProperty('vulkan-queue-count', '${config.vulkanQueueCount}');
    await _native.setProperty('hwdec', config.hwdec);
    await _native.setProperty('vid', 'auto');
    await _native.setProperty('ao', config.audioOutput);
    await _native.setProperty(
      'audio-exclusive',
      config.audioExclusive ? 'yes' : 'no',
    );
    await _native.setProperty(
      'audio-buffer',
      config.audioBufferSeconds.toStringAsFixed(2),
    );
    await _native.setProperty(
      'blend-subtitles',
      config.blendSubtitles ? 'yes' : 'no',
    );
    await _native.setProperty('cache-on-disk', 'no');
    await _native.setProperty('window-dragging', 'no');
    // Keep ASS subtitle rendering on single-threaded CPU libass to prevent
    // VRAM spikes on RTX GPUs; probe first so older libmpv builds stay log-clean.
    final supportedProps = await _readSupportedProperties();
    _appliedSubtitleGuardOptions = await applyOptionalOptions(
      options: vramSafeSubtitleOptions,
      supportsOption: (name) async {
        if (supportedProps.contains(name) ||
            supportedProps.contains('options/$name')) {
          return true;
        }
        final optType = await _readProp('option-info/$name/type');
        return optType.isNotEmpty;
      },
      applyOption: (name, value) => _native.setProperty(name, value),
    );
    // Keep external subtitle discovery and ASS styling responsive.
    await _native.setProperty('sub-auto', 'fuzzy');
    // Windows path lists need `;`; `:` would split `D:` drive letters.
    await _native.setProperty(
      'sub-file-paths',
      subFilePaths(isWindows: Platform.isWindows),
    );

    if (mpvLogFile.trim().isNotEmpty) {
      try {
        await _native.setProperty('log-file', _normalizePath(mpvLogFile));
      } catch (_) {
        // Non-fatal: diagnostics log mirroring is best-effort.
      }
    }

    // The first VO created at media load drops libass subtitle compositions on
    // Plan B (vo=gpu-next into a foreign wid). Pre-create it in idle and rebuild
    // once so playback starts on a healthy video output.
    await _hardenInitialVideoOutput();
    await bindTargetPeak(config, (property, listener) =>
        _native.observeProperty(property, listener));

    if (mpvDanmakuEnabled) {
      await _setupClassicDanmaku();
    }

    _initialized = true;
    for (final property in [
      'aid',
      'sid',
      'current-tracks/audio/id',
      'current-tracks/sub/id',
    ]) {
      await _native.observeProperty(property, (_) => _refreshTracks());
    }
    await _native.observeProperty('mute', (value) async {
      if (!_disposed) _publishMute(value == 'yes');
    });
    await _native.observeProperty('speed', (value) async {
      final rate = double.tryParse(value);
      if (!_disposed && rate != null && rate != _state.rate) {
        _emitState(_state.copyWith(rate: rate));
      }
    });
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

  void _attachStreamListeners(mk.Player player) {
    _subscriptions.add(
      player.stream.playing.listen((playing) {
        if (_disposed || !_trackMediaReady) return;
        final status = _state.currentUri == null
            ? PlaybackStatus.idle
            : (playing ? PlaybackStatus.playing : PlaybackStatus.paused);
        _emitState(_state.copyWith(status: status));
      }),
    );

    _subscriptions.add(
      player.stream.buffering.listen((buffering) {
        if (_disposed || !_trackMediaReady || _state.currentUri == null) return;
        if (buffering) {
          _emitState(_state.copyWith(status: PlaybackStatus.buffering));
        } else {
          final status = player.state.playing
              ? PlaybackStatus.playing
              : PlaybackStatus.paused;
          _emitState(_state.copyWith(status: status));
        }
      }),
    );

    _subscriptions.add(
      player.stream.completed.listen((completed) {
        if (_disposed || !_trackMediaReady || !completed ||
            !player.state.completed) {
          return;
        }
        _emitState(_state.copyWith(status: PlaybackStatus.completed));
      }),
    );

    _subscriptions.add(
      player.stream.position.listen((position) {
        if (_disposed || !_trackMediaReady) return;
        _emitState(_state.copyWith(position: position));
      }),
    );

    _subscriptions.add(
      player.stream.duration.listen((duration) {
        if (_disposed) return;
        _emitState(_state.copyWith(duration: duration));
      }),
    );

    _subscriptions.add(
      player.stream.buffer.listen((buffered) {
        if (_disposed) return;
        _emitState(_state.copyWith(buffered: buffered));
      }),
    );

    _subscriptions.add(
      player.stream.volume.listen((volume) {
        if (_disposed) return;
        _emitState(
          _state.copyWith(
            volume: volume,
            isMuted: _explicitlyMuted || volume <= 0.001,
          ),
        );
      }),
    );

    _subscriptions.add(
      player.stream.tracks.listen((_) => unawaited(_refreshTracks())),
    );

    _subscriptions.add(
      player.stream.track.listen((_) => unawaited(_refreshTracks())),
    );

    _subscriptions.add(
      player.stream.log.listen((log) {
        if (_disposed) return;
        final entry = BackendLogEntry(
          level: _parseLogLevel(log.level),
          prefix: log.prefix,
          message: log.text,
          timestamp: DateTime.now(),
        );
        if (!_logController.isClosed) {
          _logController.add(entry);
        }
      }),
    );

    // media_kit derives stream.error from unscoped logs including optional
    // decoders. Only a structured terminal event can fail a media open.
  }

  Future<void> _refreshTracks() async {
    if (_disposed || !_trackMediaReady) return;
    final revision = ++_trackReadRevision;
    final generation = _trackMediaGeneration;
    final player = _ensureReady();
    bool isCurrent() => !_disposed &&
        _trackMediaReady &&
        revision == _trackReadRevision &&
        generation == _trackMediaGeneration;
    final tracks = await readSelectedTracks(
      player.state.tracks,
      videoId: player.state.track.video.id,
      readProperty: getEngineProperty,
      isCurrent: isCurrent,
    );
    if (tracks != null && isCurrent()) {
      _emitState(_state.copyWith(tracks: tracks));
    }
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
            id: v.id,
            type: TrackType.video,
            title: v.title,
            language: v.language,
            codec: v.codec,
            isDefault: v.isDefault ?? false,
            isSelected: v.id == videoId,
          ),
      for (final a in tracks.audio)
        if (a.id != 'auto' && a.id != 'no')
          TrackInfo(
            id: a.id,
            type: TrackType.audio,
            title: a.title,
            language: a.language,
            codec: a.codec,
            isDefault: a.isDefault ?? false,
            isSelected: a.id == audioId,
            isExternal: a.uri,
          ),
      for (final s in tracks.subtitle)
        if (s.id != 'auto' && s.id != 'no')
          TrackInfo(
            id: s.id,
            type: TrackType.subtitle,
            title: s.title,
            language: s.language,
            codec: s.codec,
            isDefault: s.isDefault ?? false,
            isSelected: s.id == subtitleId,
            isExternal: s.uri || s.data,
          ),
    ];
  }

  VoidCallback? _cancelOpening;

  void cancelPendingOpen() {
    // Invalidate even a request still preparing its track properties.
    if (!_trackMediaReady) ++_trackMediaGeneration;
    _cancelOpening?.call();
  }

  // Subscribe before stop/load, without draining media_kit's own event queue.
  Future<void> _load(mk.Player player, mk.Media media, bool play) async {
    final api = _native.mpv;
    final client = api.mpv_create_client(_native.ctx, nullptr);
    if (client == nullptr) throw StateError('mpv client unavailable');
    final result = Completer<String?>();
    int? entry;
    var loaded = false;
    var video = false;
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
            if (video) finish();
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
      if (loaded && video) finish();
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

  @override
  Future<void> open(MediaOpenRequest request) async {
    cancelPendingOpen();
    final player = _ensureReady();
    final generation = ++_trackMediaGeneration;
    _trackMediaReady = false;
    _emitState(
      PlaybackState(
        status: PlaybackStatus.opening,
        currentUri: request.uri,
        position: request.startPosition,
        duration: Duration.zero,
        buffered: Duration.zero,
        rate: _state.rate,
        volume: _state.volume,
        isMuted: _state.isMuted,
        tracks: const <TrackInfo>[],
      ),
    );

    // A manual numeric selection can otherwise outlive a file with a similar
    // track list. Each new file starts with mpv selection before series memory.
    await _native.setProperty('aid', 'auto');
    await _native.setProperty('sid', 'auto');
    if (_disposed || generation != _trackMediaGeneration) return;
    await _load(
      player,
      mk.Media(
        request.uri,
        httpHeaders: request.headers.isEmpty ? null : request.headers,
        start: request.startPosition > Duration.zero
            ? request.startPosition
            : null,
      ),
      request.autoPlay,
    );
    if (_disposed || generation != _trackMediaGeneration) return;
    await refreshTargetPeak();
    if (_disposed || generation != _trackMediaGeneration) return;
    _trackMediaReady = true;
    _emitState(_state.copyWith(position: player.state.position));
    await _refreshTracks();

    if (_disposed || generation != _trackMediaGeneration) return;

    for (final subPath in request.externalSubtitles) {
      if (subPath.trim().isNotEmpty) {
        await sendEngineCommand(<String>['sub-add', subPath, 'auto']);
        if (_disposed || generation != _trackMediaGeneration) return;
      }
    }

    _emitState(
      _state.copyWith(
        status: request.autoPlay ? PlaybackStatus.playing : PlaybackStatus.paused,
      ),
    );
    await pollTelemetry();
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
    _peakConfig = config;
    final host = surfaceHost;
    if (host is DisplayColorHost) {
      _subscriptions.add(host.displayChanges.listen((_) => unawaited(refreshTargetPeak())));
    }
    for (final name in ['vo-configured', 'current-vo']) {
      try {
        await observe(name, (_) => refreshTargetPeak());
      } catch (_) {
        // Older players may not expose both notifications.
      }
    }
    await refreshTargetPeak();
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
    if (_disposed || revision != _peakRevision) return;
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

  Future<void> _hardenInitialVideoOutput() async {
    try {
      await _native.setProperty('force-window', 'yes');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await _native.setProperty('vo', 'null');
      await Future<void>.delayed(const Duration(milliseconds: 130));
      await _native.setProperty('vo', _vo);
    } catch (_) {
      // Non-fatal: idle VO pre-creation is best-effort.
    }
  }

  /// Injects the vendored `uosc_danmaku` script into libmpv.
  ///
  /// libmpv ignores `MPV_HOME`/`portable_config` auto-loading (verified via a
  /// standalone libmpv probe), so the script is loaded explicitly by directory
  /// and configured through the runtime `script-opts` property. Both the script
  /// and its options live under the build output's `portable_config`, which is
  /// produced from repository sources by `inject_runtime.ps1`.
  Future<void> _setupClassicDanmaku() async {
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final configDir = p.join(exeDir, 'portable_config');
      final scriptDir = p.join(configDir, 'scripts', 'uosc_danmaku');
      if (!Directory(scriptDir).existsSync()) {
        _reportWarn(
          'classic danmaku script missing: ${_normalizePath(scriptDir)} '
          '(run inject_runtime.ps1)',
        );
        return;
      }

      final apiServers = danmuApiServersSpec.trim().isNotEmpty
          ? danmuApiServersSpec.trim()
          : (danmuApiEndpoint.trim().isNotEmpty
              ? '${danmuApiEndpoint.trim()}|VelaSidecar'
              : '');
      final options = <String, String>{
        ...classicDanmakuOptions,
        if (apiServers.isNotEmpty) 'api_server': apiServers,
        'history_path': _normalizePath(
          p.join(configDir, 'danmaku-history.json'),
        ),
        'search_history_path': _normalizePath(
          p.join(configDir, 'danmaku-search-history.json'),
        ),
      };
      final scriptOpts = options.entries
          .map((entry) => 'uosc_danmaku-${entry.key}=${entry.value}')
          .join(',');

      await _native.setProperty('script-opts', scriptOpts);
      await _native.command(<String>[
        'load-script',
        _normalizePath(scriptDir),
      ]);
      _classicDanmakuReady = true;

      final raw = await _readProp('user-data/uosc_danmaku/danmaku-count');
      _mpvDanmakuScriptReady = raw.trim().isNotEmpty;
    } catch (error) {
      _classicDanmakuReady = false;
      _reportWarn('classic danmaku script load failed: $error');
    }
  }

  /// Pushes an explicitly matched sidecar episode into `uosc_danmaku`.
  ///
  /// Flutter remains the authority for identity matching (full filename +
  /// 16MB hash); the mpv script only renders and times the ASS events.
  Future<void> loadMpvDanmaku({
    required int episodeId,
    required String animeTitle,
    required String episodeTitle,
    String apiServer = '',
  }) async {
    if (!_classicDanmakuReady) return;
    try {
      await _native.command(<String>[
        'script-message-to',
        'uosc_danmaku',
        'load-danmaku',
        animeTitle,
        episodeTitle,
        '$episodeId',
        if (apiServer.trim().isNotEmpty) apiServer.trim(),
      ]);
    } catch (error) {
      _reportWarn('classic danmaku load-danmaku failed: $error');
    }
  }

  /// Mirrors the Flutter danmaku visibility toggle into the mpv script.
  Future<void> setMpvDanmakuVisible(bool visible) async {
    if (!_classicDanmakuReady) return;
    try {
      await _native.command(<String>[
        'script-message-to',
        'uosc_danmaku',
        'set',
        'show_danmaku',
        visible ? 'on' : 'off',
      ]);
    } catch (_) {
      // Non-fatal: script may still be initialising.
    }
  }

  void _reportWarn(String message) {
    if (!_logController.isClosed) {
      _logController.add(
        BackendLogEntry(
          level: BackendLogLevel.warn,
          prefix: 'vela-danmaku',
          message: message,
          timestamp: DateTime.now(),
        ),
      );
    }
  }

  static String _normalizePath(String input) =>
      input.trim().replaceAll('\\', '/');

  @override
  Future<void> play() async {
    await _ensureReady().play();
  }

  @override
  Future<void> pause() async {
    await _ensureReady().pause();
  }

  @override
  Future<void> togglePlayPause() async {
    if (!_state.hasMedia) return;
    await _ensureReady().playOrPause();
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    final player = _ensureReady();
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

  @override
  Future<void> setRate(double rate) async {
    await _ensureReady().setRate(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    if (volume.isFinite) {
      await setEngineProperty('volume', volume.clamp(0.0, _volumeMax).toString());
    }
  }

  @override
  Future<void> setMuted(bool muted) async {
    await _native.setProperty('mute', muted ? 'yes' : 'no');
    if (!_disposed) _publishMute(muted);
  }

  void _publishMute(bool muted) {
    _explicitlyMuted = muted;
    final effectiveMute = muted || _state.volume <= 0.001;
    if (_state.isMuted != effectiveMute) {
      _emitState(_state.copyWith(isMuted: effectiveMute));
    }
  }

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {
    final player = _ensureReady();
    switch (type) {
      case TrackType.video:
        if (trackId == 'no') {
          await player.setVideoTrack(mk.VideoTrack.no());
        } else if (trackId == 'auto') {
          await player.setVideoTrack(mk.VideoTrack.auto());
        } else {
          final match = player.state.tracks.video
              .where((t) => t.id == trackId)
              .firstOrNull;
          await player.setVideoTrack(match ?? mk.VideoTrack(trackId, null, null));
        }
      case TrackType.audio:
        if (trackId == 'no') {
          await player.setAudioTrack(mk.AudioTrack.no());
        } else if (trackId == 'auto') {
          await player.setAudioTrack(mk.AudioTrack.auto());
        } else {
          final match = player.state.tracks.audio
              .where((t) => t.id == trackId)
              .firstOrNull;
          await player.setAudioTrack(match ?? mk.AudioTrack(trackId, null, null));
        }
      case TrackType.subtitle:
        if (trackId == 'no') {
          await player.setSubtitleTrack(mk.SubtitleTrack.no());
        } else if (trackId == 'auto') {
          await player.setSubtitleTrack(mk.SubtitleTrack.auto());
        } else if (trackId.startsWith('uri:')) {
          await player.setSubtitleTrack(
            mk.SubtitleTrack.uri(trackId.substring(4)),
          );
        } else {
          final match = player.state.tracks.subtitle
              .where((t) => t.id == trackId)
              .firstOrNull;
          await player.setSubtitleTrack(
            match ?? mk.SubtitleTrack(trackId, null, null),
          );
        }
    }
  }

  @override
  Future<void> stop() async {
    if (!_initialized || _disposed) return;
    cancelPendingOpen();
    _trackMediaGeneration++;
    _trackMediaReady = false;
    await _player?.stop();
    _emitState(
      PlaybackState(
        status: PlaybackStatus.idle,
        rate: _state.rate,
        volume: _state.volume,
        isMuted: _state.isMuted,
      ),
    );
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
        if (decoder == value && await getEngineProperty('seeking') == 'no') {
          return;
        }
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
    await setEngineProperty(
      'alang',
      preferences.preferredAudioLanguages.join(','),
    );
    await setEngineProperty(
      'slang',
      preferences.preferredSubtitleLanguages.join(','),
    );
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (_disposed) return;
    await writeMpvProperty(name, value);
    if (_disposed || !_requiresPropertyReadback(name)) return;
    // media_kit's string setter does not surface mpv's return code.
    final actual = await getEngineProperty(name);
    if (_disposed) return;
    final number = double.tryParse(value);
    final appliedNumber = double.tryParse(actual ?? '');
    final sameNumber = number != null && appliedNumber != null &&
        (number - appliedNumber).abs() < 0.00001;
    if (actual != value && !sameNumber) {
      throw StateError('mpv did not apply $name.');
    }
    if (name == 'volume-max' && appliedNumber != null &&
        appliedNumber.isFinite && appliedNumber > 0) {
      _volumeMax = appliedNumber;
    }
  }

  @protected
  Future<void> writeMpvProperty(String name, String value) =>
      _native.setProperty(name, value);

  static bool _requiresPropertyReadback(String name) =>
      MpvPostProcessConfig.baselinePropertyNames.contains(name) ||
      const {
        'secondary-sid', 'sub-scale', 'sub-pos', 'sub-fonts-dir',
        'audio-exclusive', 'audio-device', 'volume-max',
      }.contains(name);

  @override
  Future<String?> getEngineProperty(String name) async {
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
      if (value.isEmpty && MpvPostProcessConfig.baselinePropertyNames.contains(name) &&
          (await native.getProperty('option-info/$name/type')).isEmpty) {
        return null;
      }
      return value;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (_disposed) return;
    final native = _native;
    if (command.length == 4 && command[0] == 'change-list' &&
        command[1] == 'glsl-shaders' &&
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
  @override
  Future<PlaybackTelemetry?> pollTelemetry() async {
    if (_disposed || !_initialized || _polling) return null;
    _polling = true;
    try {
      final [vo, currentVo, gpuApi, hwdec, hwdecCurrent, vf, videoSync,
        interp, fpsRaw, dropsRaw, decDropsRaw, wRaw, hRaw] =
          await Future.wait(const [
            'vo', 'current-vo', 'gpu-api', 'hwdec', 'hwdec-current', 'vf',
            'video-sync', 'interpolation', 'estimated-vf-fps', 'frame-drop-count',
            'decoder-frame-drop-count', 'video-out-params/w', 'video-out-params/h',
          ].map(_readProp));
      if (_classicDanmakuReady) {
        final countRaw = await _readProp(
          'user-data/uosc_danmaku/danmaku-count',
        );
        if (countRaw.trim().isNotEmpty) {
          _mpvDanmakuScriptReady = true;
          _mpvDanmakuCount = int.tryParse(countRaw.trim()) ?? 0;
        }
      }

      final telemetry = PlaybackTelemetry(
        vo: vo,
        currentVo: currentVo,
        gpuApi: gpuApi,
        hwdec: hwdec,
        hwdecCurrent: hwdecCurrent,
        vf: vf,
        videoSync: videoSync,
        interpolation: interp == 'yes' || interp == 'true',
        estimatedVfFps: double.tryParse(fpsRaw),
        frameDropCount: int.tryParse(dropsRaw) ?? 0,
        decoderFrameDropCount: int.tryParse(decDropsRaw) ?? 0,
        outputWidth: int.tryParse(wRaw) ?? 0,
        outputHeight: int.tryParse(hRaw) ?? 0,
      );
      if (!_telemetryController.isClosed) {
        _telemetryController.add(telemetry);
      }
      return telemetry;
    } finally {
      _polling = false;
    }
  }

  Future<Set<String>> _readSupportedProperties() async {
    final raw = await _readProp('property-list');
    if (raw.trim().isEmpty) return const <String>{};
    return raw
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
  }

  Future<String> _readProp(String key) async {
    try {
      return await _native.getProperty(key);
    } catch (_) {
      return '';
    }
  }

  mk.Player _ensureReady() {
    if (_disposed) {
      throw StateError('LibmpvPlanBPlayerBackend is disposed.');
    }
    final player = _player;
    if (player == null || !_initialized) {
      throw StateError('LibmpvPlanBPlayerBackend is not initialized.');
    }
    return player;
  }

  void _emitState(PlaybackState next) {
    final changed = _state.isPlaying != next.isPlaying;
    _state = next;
    if (changed) _syncTelemetryTimer();
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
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

  @override
  Future<void> dispose() => _dispose(releaseSurfaceHost: true);

  /// Keeps the window channel alive for a close request after mpv shuts down.
  Future<void> disposeKeepingSurfaceHost() => _dispose(releaseSurfaceHost: false);

  Future<void> _dispose({required bool releaseSurfaceHost}) async {
    if (_disposed) return;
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
        await (player.platform as mk.NativePlayer).command(<String>['quit']);
      } catch (_) {}
      await player.dispose();
    }
    if (releaseSurfaceHost) await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}
