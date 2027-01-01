import 'package:meta/meta.dart';

import 'surface_host.dart';

/// Optional demand control for backends that poll native metrics.
abstract interface class PlaybackTelemetryControl implements PlayerBackend {
  void setTelemetryObserved(bool observed);
  Future<PlaybackTelemetry?> pollTelemetry();
}

/// Output display colorimetry state exposed by the active surface/display.
enum DisplayHdrState { sdr, hdr, unknown }

/// Optional read-only display HDR state extension for [PlayerBackend].
abstract interface class DisplayHdrStateProvider implements PlayerBackend {
  DisplayHdrState get displayHdrState;
  Stream<DisplayHdrState> get displayHdrStateStream;
}

/// Optional subtitle margin avoidance control for [PlayerBackend].
abstract interface class SubtitleAvoidanceControl implements PlayerBackend {
  Future<bool> supportsSubtitleMarginOffset();
  Future<int?> readSubtitleMarginY({required bool secondary});
  Future<void> writeSubtitleMarginY({
    required bool secondary,
    required int value,
  });
  Future<int?> readSubtitleMarginYOffset({required bool secondary});
  Future<void> writeSubtitleMarginYOffset({
    required bool secondary,
    required int value,
  });
  Future<String?> readActiveSubtitleText({required bool secondary});
}

/// Lifecycle and transport status of [PlayerBackend].
enum PlaybackStatus {
  uninitialized,
  idle,
  opening,
  playing,
  paused,
  buffering,
  completed,
  error,
}

/// Kind of elementary media track exposed by the playback engine.
enum TrackType {
  video,
  audio,
  subtitle,
}

/// Immutable descriptor for a selectable audio, video, or subtitle track.
@immutable
class TrackInfo {
  const TrackInfo({
    required this.id,
    required this.type,
    this.title,
    this.language,
    this.codec,
    this.isDefault = false,
    this.isSelected = false,
    this.isExternal = false,
  });

  final String id;
  final TrackType type;
  final String? title;
  final String? language;
  final String? codec;
  final bool isDefault;
  final bool isSelected;
  final bool isExternal;
}

/// Request payload passed to [PlayerBackend.open].
@immutable
class MediaOpenRequest {
  const MediaOpenRequest({
    required this.uri,
    this.headers = const <String, String>{},
    this.startPosition = Duration.zero,
    this.autoPlay = true,
    this.externalSubtitles = const <String>[],
  });

  final String uri;
  final Map<String, String> headers;
  final Duration startPosition;
  final bool autoPlay;
  final List<String> externalSubtitles;
}

/// Snapshot of current playback transport and tracks.
@immutable
class PlaybackState {
  const PlaybackState({
    this.status = PlaybackStatus.uninitialized,
    this.currentUri,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffered = Duration.zero,
    this.rate = 1.0,
    this.volume = 100.0,
    this.isMuted = false,
    this.tracks = const <TrackInfo>[],
    this.errorMessage,
  });

  final PlaybackStatus status;
  final String? currentUri;
  final Duration position;
  final Duration duration;
  final Duration buffered;
  final double rate;
  final double volume;
  final bool isMuted;
  final List<TrackInfo> tracks;
  final String? errorMessage;

  bool get isPlaying => status == PlaybackStatus.playing;
  bool get hasMedia => currentUri != null && currentUri!.isNotEmpty;

  PlaybackState copyWith({
    PlaybackStatus? status,
    String? currentUri,
    Duration? position,
    Duration? duration,
    Duration? buffered,
    double? rate,
    double? volume,
    bool? isMuted,
    List<TrackInfo>? tracks,
    String? errorMessage,
  }) {
    return PlaybackState(
      status: status ?? this.status,
      currentUri: currentUri ?? this.currentUri,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      buffered: buffered ?? this.buffered,
      rate: rate ?? this.rate,
      volume: volume ?? this.volume,
      isMuted: isMuted ?? this.isMuted,
      tracks: tracks ?? this.tracks,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

/// Live rendering and frame-pacing telemetry polled from `libmpv`.
@immutable
class PlaybackTelemetry {
  const PlaybackTelemetry({
    this.vo = '',
    this.currentVo = '',
    this.gpuApi = '',
    this.hwdec = '',
    this.hwdecCurrent = '',
    this.vf = '',
    this.videoSync = '',
    this.interpolation = false,
    this.estimatedVfFps,
    this.frameDropCount = 0,
    this.decoderFrameDropCount = 0,
    this.outputWidth = 0,
    this.outputHeight = 0,
  });

  final String vo;
  final String currentVo;
  final String gpuApi;
  final String hwdec;
  final String hwdecCurrent;
  final String vf;
  final String videoSync;
  final bool interpolation;
  final double? estimatedVfFps;
  final int frameDropCount;
  final int decoderFrameDropCount;
  final int outputWidth;
  final int outputHeight;
}

/// Severity levels for [BackendLogEntry].
enum BackendLogLevel {
  trace,
  debug,
  info,
  warn,
  error,
  fatal,
}

/// Structured log event emitted by the underlying playback engine.
@immutable
class BackendLogEntry {
  const BackendLogEntry({
    required this.level,
    required this.prefix,
    required this.message,
    required this.timestamp,
  });

  final BackendLogLevel level;
  final String prefix;
  final String message;
  final DateTime timestamp;
}

/// Boot configuration for [PlayerBackend.initialize].
@immutable
class PlayerBackendConfig {
  const PlayerBackendConfig({
    required this.libmpvPath,
    required this.vo,
    required this.gpuApi,
    required this.hwdec,
    this.vulkanQueueCount = 3,
    this.mpvTargetPeak,
    this.audioOutput = 'wasapi',
    this.audioExclusive = false,
    this.audioBufferSeconds = 0.6,
    this.blendSubtitles = false,
    this.logLevel = BackendLogLevel.warn,
  });

  /// Canonical Windows Plan B baseline verified in Stage 1 M0.5.
  factory PlayerBackendConfig.windowsPlanB({
    String? libmpvPath,
    int? mpvTargetPeak,
    String hwdec = 'nvdec',
    BackendLogLevel logLevel = BackendLogLevel.warn,
  }) {
    return PlayerBackendConfig(
      libmpvPath: libmpvPath,
      mpvTargetPeak: mpvTargetPeak,
      vo: 'gpu-next',
      gpuApi: 'vulkan',
      hwdec: hwdec,
      vulkanQueueCount: 3,
      audioOutput: 'wasapi',
      audioExclusive: false,
      audioBufferSeconds: 0.6,
      blendSubtitles: false,
      logLevel: logLevel,
    );
  }

  final int? mpvTargetPeak;

  String resolveTargetPeak(bool? hdrEnabled) {
    final peak = mpvTargetPeak;
    if (peak != null && peak >= 100 && peak <= 1000) return peak.toString();
    // SDR must stay on display auto: forcing a numeric HDR peak maps SDR white
    // below the display's SDR white and visibly darkens video.
    return 'auto';
  }

  final String? libmpvPath;
  final String vo;
  final String gpuApi;
  final String hwdec;
  final int vulkanQueueCount;
  final String audioOutput;
  final bool audioExclusive;
  final double audioBufferSeconds;
  final bool blendSubtitles;
  final BackendLogLevel logLevel;
}

/// Contract 1: Pluggable playback kernel built around [NativeVideoSurfaceHost].
///
/// Implementations bind `libmpv` (on Windows via Plan B Vulkan `wid`) and expose
/// reactive playback state, frame-pacing telemetry, and raw property hooks for
/// [QualityProfileEngine].
abstract interface class PlayerBackend {
  NativeVideoSurfaceHost get surfaceHost;

  PlaybackState get currentState;

  Stream<PlaybackState> get stateStream;

  Stream<PlaybackTelemetry> get telemetryStream;

  Stream<BackendLogEntry> get logStream;

  Future<void> initialize(PlayerBackendConfig config);

  Future<void> open(MediaOpenRequest request);

  Future<void> play();

  Future<void> pause();

  Future<void> togglePlayPause();

  Future<void> seek(Duration position, {bool exact = false});

  Future<void> setRate(double rate);

  Future<void> setVolume(double volume);

  Future<void> setMuted(bool muted);

  Future<void> selectTrack(TrackType type, String trackId);

  Future<void> stop();

  Future<void> setEngineProperty(String name, String value);

  Future<String?> getEngineProperty(String name);

  Future<void> sendEngineCommand(List<String> command);

  Future<void> dispose();
}
