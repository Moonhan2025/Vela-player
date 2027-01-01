import 'package:vela_core/vela_core.dart';

/// Values carried inside the versioned StandardMessageCodec envelope. Reject
/// invalid rows before constructing a model, without echoing data in errors.
abstract final class PlaybackStateCodec {
  static Never invalid() => throw const FormatException('Invalid playback payload');

  static List<Object?> row(Object? value, int length) {
    if (value is! List<Object?> || value.length != length) invalid();
    return value;
  }

  static String text(Object? value, {int max = 65536, bool empty = true}) {
    if (value is! String || value.length > max || (!empty && value.isEmpty) ||
        value.contains('\x00')) {
      invalid();
    }
    return value;
  }

  static String? optionalText(Object? value) => value == null ? null : text(value);

  static bool flag(Object? value) => value is bool ? value : invalid();
  static int integer(Object? value) => value is int ? value : invalid();
  static double number(Object? value) =>
      value is double && value.isFinite ? value : invalid();

  static T member<T extends Enum>(List<T> values, Object? raw) {
    final index = integer(raw);
    if (index < 0 || index >= values.length) invalid();
    return values[index];
  }

  static List<String> texts(Object? value, {int max = 256}) {
    if (value is! List<Object?> || value.length > max) invalid();
    return List<String>.unmodifiable(value.map((item) => text(item)));
  }

  static Map<String, String> fields(Object? value, {bool headers = false}) {
    if (value is! Map<Object?, Object?> || value.length > 128) invalid();
    final entries = <String, String>{};
    for (final entry in value.entries) {
      final key = text(entry.key, max: 256, empty: false);
      final content = text(entry.value);
      if (headers && (key.contains(RegExp(r'[:\r\n]')) ||
          content.contains(RegExp(r'[\r\n]')))) {
        invalid();
      }
      entries[key] = content;
    }
    return Map.unmodifiable(entries);
  }

  static String hwdec(Object? raw) {
    final value = text(raw, max: 32, empty: false);
    if (value != 'no' && value != 'auto-safe' &&
        !PlanBHwdecMode.values.any((mode) => mode.mpvValue == value)) {
      invalid();
    }
    return value;
  }

  static List<Object?> encodeConfig(PlayerBackendConfig config, bool? hdr) {
    // Do not offer a second set of rendering or device defaults over IPC.
    final plan = PlayerBackendConfig.windowsPlanB();
    if (config.vo != plan.vo ||
        config.gpuApi != plan.gpuApi ||
        config.vulkanQueueCount != plan.vulkanQueueCount ||
        config.audioOutput != plan.audioOutput ||
        config.audioExclusive != plan.audioExclusive ||
        config.audioBufferSeconds != plan.audioBufferSeconds ||
        config.blendSubtitles != plan.blendSubtitles) {
      invalid();
    }
    return [
      config.libmpvPath,
      hwdec(config.hwdec),
      config.mpvTargetPeak,
      config.logLevel.index,
      hdr,
    ];
  }

  static PlayerBackendConfig decodeConfig(List<Object?> args) {
    row(args, 5);
    if (args[4] != null) flag(args[4]);
    return PlayerBackendConfig.windowsPlanB(
      libmpvPath: optionalText(args[0]),
      hwdec: hwdec(args[1]),
      mpvTargetPeak: args[2] == null ? null : integer(args[2]),
      logLevel: member(BackendLogLevel.values, args[3]),
    );
  }

  static List<Object?> encodeOpen(MediaOpenRequest request) => [
    text(request.uri, empty: false),
    fields(request.headers, headers: true),
    request.startPosition.inMicroseconds,
    request.autoPlay,
    texts(request.externalSubtitles),
  ];

  static MediaOpenRequest decodeOpen(List<Object?> args) {
    row(args, 5);
    return MediaOpenRequest(
      uri: text(args[0], empty: false),
      headers: fields(args[1], headers: true),
      startPosition: Duration(microseconds: integer(args[2])),
      autoPlay: flag(args[3]),
      externalSubtitles: texts(args[4]),
    );
  }

  static List<Object?> encodeState(PlaybackState value) => [
    value.status.index,
    value.currentUri,
    value.position.inMicroseconds,
    value.duration.inMicroseconds,
    value.buffered.inMicroseconds,
    value.rate,
    value.volume,
    value.isMuted,
    [
      for (final track in value.tracks)
        [
          track.id, track.type.index, track.title, track.language, track.codec,
          track.isDefault, track.isSelected, track.isExternal,
        ],
    ],
    value.errorMessage,
  ];

  static PlaybackState decodeState(Object? payload) {
    final value = row(payload, 10);
    final tracks = value[8];
    if (tracks is! List<Object?> || tracks.length > 4096) invalid();
    return PlaybackState(
      status: member(PlaybackStatus.values, value[0]),
      currentUri: optionalText(value[1]),
      position: Duration(microseconds: integer(value[2])),
      duration: Duration(microseconds: integer(value[3])),
      buffered: Duration(microseconds: integer(value[4])),
      rate: number(value[5]),
      volume: number(value[6]),
      isMuted: flag(value[7]),
      tracks: List<TrackInfo>.unmodifiable(tracks.map(_track)),
      errorMessage: optionalText(value[9]),
    );
  }

  static TrackInfo _track(Object? payload) {
    final value = row(payload, 8);
    return TrackInfo(
      id: text(value[0]),
      type: member(TrackType.values, value[1]),
      title: optionalText(value[2]),
      language: optionalText(value[3]),
      codec: optionalText(value[4]),
      isDefault: flag(value[5]),
      isSelected: flag(value[6]),
      isExternal: flag(value[7]),
    );
  }

  static List<Object?> encodeTelemetry(PlaybackTelemetry value) => [
    value.vo, value.currentVo, value.gpuApi, value.hwdec, value.hwdecCurrent,
    value.vf, value.videoSync, value.interpolation, value.estimatedVfFps,
    value.frameDropCount, value.decoderFrameDropCount, value.outputWidth,
    value.outputHeight,
  ];

  static PlaybackTelemetry decodeTelemetry(Object? payload) {
    final value = row(payload, 13);
    return PlaybackTelemetry(
      vo: text(value[0]),
      currentVo: text(value[1]),
      gpuApi: text(value[2]),
      hwdec: text(value[3]),
      hwdecCurrent: text(value[4]),
      vf: text(value[5], max: 262144),
      videoSync: text(value[6]),
      interpolation: flag(value[7]),
      estimatedVfFps: value[8] == null ? null : number(value[8]),
      frameDropCount: integer(value[9]),
      decoderFrameDropCount: integer(value[10]),
      outputWidth: integer(value[11]),
      outputHeight: integer(value[12]),
    );
  }

  static List<Object?> encodeLog(BackendLogEntry value) => [
    value.level.index,
    value.prefix,
    value.message,
    value.timestamp.microsecondsSinceEpoch,
    value.timestamp.isUtc,
  ];

  static BackendLogEntry decodeLog(Object? payload) {
    final value = row(payload, 5);
    final micros = integer(value[3]);
    if (micros < -8640000000000000000 || micros > 8640000000000000000) invalid();
    return BackendLogEntry(
      level: member(BackendLogLevel.values, value[0]),
      prefix: text(value[1]),
      message: text(value[2]),
      timestamp: DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: flag(value[4])),
    );
  }
}
