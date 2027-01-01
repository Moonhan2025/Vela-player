import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'player_backend.dart';
import 'subtitle_presentation.dart';

enum SleepTimerAction {
  off('off', '关闭'),
  quitApp('quit_app', '播完本集退出应用'),
  systemSleep('system_sleep', '播完本集系统休眠');

  const SleepTimerAction(this.storageKey, this.displayLabel);

  final String storageKey;
  final String displayLabel;
}

/// Hardware decoders offered for the Plan B gpu-next output.
enum PlanBHwdecMode {
  auto('auto', '自动推荐'),
  nvdec('nvdec', 'nvdec'),
  nvdecCopy('nvdec-copy', 'nvdec-copy'),
  d3d11va('d3d11va', 'd3d11va'),
  d3d11vaCopy('d3d11va-copy', 'd3d11va-copy'),
  vulkan('vulkan', 'vulkan');

  const PlanBHwdecMode(this.mpvValue, this.displayLabel);

  final String mpvValue;
  final String displayLabel;

  static PlanBHwdecMode fromStorage(Object? raw) {
    for (final mode in values) {
      if (mode.mpvValue == raw) return mode;
    }
    return auto;
  }
}

@immutable
final class ResolvedHwdecPolicy {
  const ResolvedHwdecPolicy({
    required this.effectiveMpvHwdec,
    required this.forcedByEnhancement,
  });

  final String effectiveMpvHwdec;
  final bool forcedByEnhancement;
}

/// Resolves the decoder to use without changing the stored user preference.
ResolvedHwdecPolicy resolvePlanBHwdecPolicy({
  required bool hwdecEnabled,
  required PlanBHwdecMode preferredMode,
  required bool enhancementActive,
  bool preferNvdecForAuto = false,
}) {
  if (enhancementActive) {
    return const ResolvedHwdecPolicy(
      effectiveMpvHwdec: 'nvdec',
      forcedByEnhancement: true,
    );
  }

  final effectiveMpvHwdec = switch ((hwdecEnabled, preferredMode)) {
    (false, _) => 'no',
    (true, PlanBHwdecMode.auto) => preferNvdecForAuto ? 'nvdec' : 'auto-safe',
    (true, final mode) => mode.mpvValue,
  };
  return ResolvedHwdecPolicy(
    effectiveMpvHwdec: effectiveMpvHwdec,
    forcedByEnhancement: false,
  );
}

/// Each preset provides all three mpv values so switching resets prior modes.
enum VideoAspectPreset {
  original('original', '原始比例', 'no'),
  ratio16x9('16:9', '16:9', '16:9'),
  ratio4x3('4:3', '4:3', '4:3'),
  ratio21x9('21:9', '21:9', '21:9'),
  fillCrop('fill_crop', '铺满裁剪', 'no', mpvPanscan: 1.0),
  stretchFill('stretch_fill', '拉伸铺满', 'no', mpvKeepAspect: false);

  const VideoAspectPreset(
    this.storageKey,
    this.displayLabel,
    this.mpvAspectOverride, {
    this.mpvPanscan = 0.0,
    this.mpvKeepAspect = true,
  });

  final String storageKey;
  final String displayLabel;
  final String mpvAspectOverride;
  final double mpvPanscan;
  final bool mpvKeepAspect;

  static VideoAspectPreset fromStorage(Object? raw) {
    for (final preset in values) {
      if (preset.storageKey == raw) return preset;
    }
    return original;
  }
}

enum AppFontPreset {
  microsoftYaHeiUi('ms_yahei_ui', '微软雅黑 UI', 'Microsoft YaHei UI'),
  microsoftYaHei('ms_yahei', '微软雅黑', 'Microsoft YaHei'),
  sourceHanSans('source_han_sans', '思源黑体', 'Source Han Sans SC'),
  harmonyOsSans('harmony_os_sans', 'HarmonyOS Sans', 'HarmonyOS Sans SC'),
  custom('custom', '自定义字体', '');

  const AppFontPreset(this.storageKey, this.displayLabel, this.primaryFamily);

  final String storageKey;
  final String displayLabel;
  final String primaryFamily;

  static AppFontPreset fromStorage(Object? raw) {
    for (final preset in values) {
      if (preset.storageKey == raw) return preset;
    }
    return microsoftYaHeiUi;
  }
}

@immutable
final class AppFontConfig {
  const AppFontConfig({
    this.preset = AppFontPreset.microsoftYaHeiUi,
    this.customFamilyName = '',
  });

  static const AppFontConfig defaults = AppFontConfig();
  static const _safeFallbacks = <String>[
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Noto Sans CJK SC',
    'PingFang SC',
    'sans-serif',
  ];

  final AppFontPreset preset;
  final String customFamilyName;

  String get effectivePrimaryFamily {
    if (preset != AppFontPreset.custom) return preset.primaryFamily;
    return _nonEmptyString(customFamilyName) ?? defaults.preset.primaryFamily;
  }

  /// The effective family and the fixed sans-serif fallback suffix.
  List<String> get fallbackChain {
    final primary = effectivePrimaryFamily;
    final normalizedPrimary = primary.toLowerCase();
    if (_safeFallbacks.any(
      (family) => family.toLowerCase() == normalizedPrimary,
    )) {
      return _safeFallbacks;
    }
    return List<String>.unmodifiable(<String>[primary, ..._safeFallbacks]);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'preset': preset.storageKey,
    'customFamilyName': customFamilyName,
  };

  factory AppFontConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return AppFontConfig(
      preset: AppFontPreset.fromStorage(raw['preset']),
      customFamilyName: _nonEmptyString(raw['customFamilyName']) ?? '',
    );
  }
}

/// One series' remembered manual track choices.
@immutable
final class SeriesTrackMemoryEntry {
  const SeriesTrackMemoryEntry({
    required this.seriesKey,
    this.audioTrackHint,
    this.subtitleTrackHint,
    required this.updatedAtEpochMs,
  });

  final String seriesKey;
  final String? audioTrackHint;
  final String? subtitleTrackHint;
  final int updatedAtEpochMs;

  /// Omit a hint to retain it, or pass a blank string to clear it.
  SeriesTrackMemoryEntry copyWith({
    String? seriesKey,
    String? audioTrackHint,
    String? subtitleTrackHint,
    int? updatedAtEpochMs,
  }) {
    return SeriesTrackMemoryEntry(
      seriesKey: seriesKey ?? this.seriesKey,
      audioTrackHint: audioTrackHint == null
          ? this.audioTrackHint
          : _nonEmptyString(audioTrackHint),
      subtitleTrackHint: subtitleTrackHint == null
          ? this.subtitleTrackHint
          : _nonEmptyString(subtitleTrackHint),
      updatedAtEpochMs: updatedAtEpochMs ?? this.updatedAtEpochMs,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'seriesKey': seriesKey,
    'audioTrackHint': audioTrackHint,
    'subtitleTrackHint': subtitleTrackHint,
    'updatedAtEpochMs': updatedAtEpochMs,
  };

  /// Malformed identity or timestamp fields fall back to empty and zero.
  factory SeriesTrackMemoryEntry.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) {
      return const SeriesTrackMemoryEntry(seriesKey: '', updatedAtEpochMs: 0);
    }
    final timestamp = raw['updatedAtEpochMs'];
    return SeriesTrackMemoryEntry(
      seriesKey: _nonEmptyString(raw['seriesKey']) ?? '',
      audioTrackHint: _nonEmptyString(raw['audioTrackHint']),
      subtitleTrackHint: _nonEmptyString(raw['subtitleTrackHint']),
      updatedAtEpochMs: timestamp is int && timestamp >= 0 ? timestamp : 0,
    );
  }
}

/// Playback settings persisted by the desktop settings store.
///
/// Pass immutable language lists to the const constructor. JSON decoding and
/// [copyWith] take unmodifiable snapshots of language preferences.
@immutable
final class PlaybackPreferences {
  const PlaybackPreferences({
    this.hwdecEnabled = true,
    this.hwdecMode = PlanBHwdecMode.auto,
    this.defaultAspectPreset = VideoAspectPreset.original,
    this.fontConfig = AppFontConfig.defaults,
    this.seekThumbnailPreviewEnabled = true,
    this.preferredAudioLanguages = const <String>['jpn', 'ja', 'zho', 'zh'],
    this.preferredSubtitleLanguages = const <String>[
      'chs',
      'zh-Hans',
      'sc',
      'zho',
      'zh',
    ],
    this.autoResumeLastPosition = true,
    this.resumeRewindSeconds = 5,
    this.preferQualitySource = false,
    this.autoPlayNextEpisode = true,
    this.pauseOnMinimize = false,
    this._holdBoostRate = 2.0,
    this.autoSkipOpEd = false,
    this.screenshotIncludeSubtitles = true,
    this.subtitlePresentation = SubtitlePresentationConfig.defaults,
    this.skipNonMainFeatureOnAutoNext = true,
    this.pauseOnAudioDeviceDisconnect = true,
    this.pauseOnSystemLock = true,
    this.screenshotCopyToClipboard = false,
  });

  static const PlaybackPreferences defaults = PlaybackPreferences();

  final bool hwdecEnabled;
  final PlanBHwdecMode hwdecMode;
  final VideoAspectPreset defaultAspectPreset;
  final AppFontConfig fontConfig;
  final bool seekThumbnailPreviewEnabled;
  final List<String> preferredAudioLanguages;
  final List<String> preferredSubtitleLanguages;
  final bool autoResumeLastPosition;
  final int resumeRewindSeconds;
  final bool preferQualitySource;

  /// Only derive an opening target. Never use it as a saved bookmark.
  int resumeTargetMs(int positionMs, DateTime? lastWatch, DateTime now) {
    if (!autoResumeLastPosition || positionMs <= 0) return 0;
    if (lastWatch == null || now.difference(lastWatch) < const Duration(minutes: 5)) {
      return positionMs;
    }
    return (positionMs - resumeRewindSeconds.clamp(0, 120) * 1000)
        .clamp(0, positionMs);
  }
  final bool autoPlayNextEpisode;
  final bool pauseOnMinimize;
  final double _holdBoostRate;
  final bool autoSkipOpEd;
  final bool screenshotIncludeSubtitles;
  final SubtitlePresentationConfig subtitlePresentation;
  final bool skipNonMainFeatureOnAutoNext;
  final bool pauseOnAudioDeviceDisconnect;
  final bool pauseOnSystemLock;
  final bool screenshotCopyToClipboard;

  double get holdBoostRate => jsonDouble(_holdBoostRate, 1.25, 4.0) ?? 2.0;

  PlaybackPreferences copyWith({
    bool? hwdecEnabled,
    PlanBHwdecMode? hwdecMode,
    VideoAspectPreset? defaultAspectPreset,
    AppFontConfig? fontConfig,
    bool? seekThumbnailPreviewEnabled,
    List<String>? preferredAudioLanguages,
    List<String>? preferredSubtitleLanguages,
    bool? autoResumeLastPosition,
    int? resumeRewindSeconds,
    bool? preferQualitySource,
    bool? autoPlayNextEpisode,
    bool? pauseOnMinimize,
    double? holdBoostRate,
    bool? autoSkipOpEd,
    bool? screenshotIncludeSubtitles,
    SubtitlePresentationConfig? subtitlePresentation,
    bool? skipNonMainFeatureOnAutoNext,
    bool? pauseOnAudioDeviceDisconnect,
    bool? pauseOnSystemLock,
    bool? screenshotCopyToClipboard,
  }) {
    return PlaybackPreferences(
      hwdecEnabled: hwdecEnabled ?? this.hwdecEnabled,
      hwdecMode: hwdecMode ?? this.hwdecMode,
      defaultAspectPreset: defaultAspectPreset ?? this.defaultAspectPreset,
      fontConfig: fontConfig ?? this.fontConfig,
      seekThumbnailPreviewEnabled:
          seekThumbnailPreviewEnabled ?? this.seekThumbnailPreviewEnabled,
      preferredAudioLanguages: List<String>.unmodifiable(
        preferredAudioLanguages ?? this.preferredAudioLanguages,
      ),
      preferredSubtitleLanguages: List<String>.unmodifiable(
        preferredSubtitleLanguages ?? this.preferredSubtitleLanguages,
      ),
      autoResumeLastPosition:
          autoResumeLastPosition ?? this.autoResumeLastPosition,
      resumeRewindSeconds: resumeRewindSeconds ?? this.resumeRewindSeconds,
      preferQualitySource: preferQualitySource ?? this.preferQualitySource,
      autoPlayNextEpisode: autoPlayNextEpisode ?? this.autoPlayNextEpisode,
      pauseOnMinimize: pauseOnMinimize ?? this.pauseOnMinimize,
      holdBoostRate: holdBoostRate ?? this.holdBoostRate,
      autoSkipOpEd: autoSkipOpEd ?? this.autoSkipOpEd,
      screenshotIncludeSubtitles:
          screenshotIncludeSubtitles ?? this.screenshotIncludeSubtitles,
      subtitlePresentation: subtitlePresentation ?? this.subtitlePresentation,
      skipNonMainFeatureOnAutoNext: skipNonMainFeatureOnAutoNext ?? this.skipNonMainFeatureOnAutoNext,
      pauseOnAudioDeviceDisconnect: pauseOnAudioDeviceDisconnect ?? this.pauseOnAudioDeviceDisconnect,
      pauseOnSystemLock: pauseOnSystemLock ?? this.pauseOnSystemLock,
      screenshotCopyToClipboard: screenshotCopyToClipboard ?? this.screenshotCopyToClipboard,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'hwdecEnabled': hwdecEnabled,
    'hwdecMode': hwdecMode.mpvValue,
    'defaultAspectPreset': defaultAspectPreset.storageKey,
    'fontConfig': fontConfig.toJson(),
    'seekThumbnailPreviewEnabled': seekThumbnailPreviewEnabled,
    'preferredAudioLanguages': <String>[...preferredAudioLanguages],
    'preferredSubtitleLanguages': <String>[...preferredSubtitleLanguages],
    'autoResumeLastPosition': autoResumeLastPosition,
    'resumeRewindSeconds': resumeRewindSeconds,
    'preferQualitySource': preferQualitySource,
    'autoPlayNextEpisode': autoPlayNextEpisode,
    'pauseOnMinimize': pauseOnMinimize,
    'holdBoostRate': holdBoostRate,
    'autoSkipOpEd': autoSkipOpEd,
    'screenshotIncludeSubtitles': screenshotIncludeSubtitles,
    'subtitlePresentation': subtitlePresentation.toJson(),
    'skipNonMainFeatureOnAutoNext': skipNonMainFeatureOnAutoNext,
    'pauseOnAudioDeviceDisconnect': pauseOnAudioDeviceDisconnect,
    'pauseOnSystemLock': pauseOnSystemLock,
    'screenshotCopyToClipboard': screenshotCopyToClipboard,
  };

  factory PlaybackPreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return PlaybackPreferences(
      hwdecEnabled: _readBool(raw['hwdecEnabled']) ?? defaults.hwdecEnabled,
      hwdecMode: PlanBHwdecMode.fromStorage(raw['hwdecMode']),
      defaultAspectPreset: VideoAspectPreset.fromStorage(
        raw['defaultAspectPreset'],
      ),
      fontConfig: AppFontConfig.fromJson(raw['fontConfig']),
      seekThumbnailPreviewEnabled:
          _readBool(raw['seekThumbnailPreviewEnabled']) ??
          defaults.seekThumbnailPreviewEnabled,
      preferredAudioLanguages: _readLanguages(
        raw['preferredAudioLanguages'],
        defaults.preferredAudioLanguages,
      ),
      preferredSubtitleLanguages: _readLanguages(
        raw['preferredSubtitleLanguages'],
        defaults.preferredSubtitleLanguages,
      ),
      autoResumeLastPosition:
          _readBool(raw['autoResumeLastPosition']) ??
          defaults.autoResumeLastPosition,
      preferQualitySource: _readBool(raw['preferQualitySource']) ?? false,
      resumeRewindSeconds: switch (raw['resumeRewindSeconds']) {
        int v when v >= 0 && v <= 120 => v,
        _ => defaults.resumeRewindSeconds,
      },
      // Older desktop settings used autoNextEpisode for the same preference.
      autoPlayNextEpisode:
          _readBool(raw['autoPlayNextEpisode']) ??
          _readBool(raw['autoNextEpisode']) ??
          defaults.autoPlayNextEpisode,
      pauseOnMinimize:
          _readBool(raw['pauseOnMinimize']) ?? defaults.pauseOnMinimize,
      holdBoostRate:
          jsonDouble(raw['holdBoostRate'], 1.25, 4.0) ?? defaults.holdBoostRate,
      autoSkipOpEd: _readBool(raw['autoSkipOpEd']) ?? defaults.autoSkipOpEd,
      screenshotIncludeSubtitles:
          _readBool(raw['screenshotIncludeSubtitles']) ??
          defaults.screenshotIncludeSubtitles,
      subtitlePresentation: SubtitlePresentationConfig.fromJson(
        raw['subtitlePresentation'],
      ),
      skipNonMainFeatureOnAutoNext:
          _readBool(raw['skipNonMainFeatureOnAutoNext']) ??
          defaults.skipNonMainFeatureOnAutoNext,
      pauseOnAudioDeviceDisconnect:
          _readBool(raw['pauseOnAudioDeviceDisconnect']) ??
          defaults.pauseOnAudioDeviceDisconnect,
      pauseOnSystemLock:
          _readBool(raw['pauseOnSystemLock']) ??
          defaults.pauseOnSystemLock,
      screenshotCopyToClipboard:
          _readBool(raw['screenshotCopyToClipboard']) ??
          defaults.screenshotCopyToClipboard,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PlaybackPreferences &&
      hwdecEnabled == other.hwdecEnabled &&
      hwdecMode == other.hwdecMode &&
      defaultAspectPreset == other.defaultAspectPreset &&
      fontConfig.preset == other.fontConfig.preset &&
      fontConfig.customFamilyName == other.fontConfig.customFamilyName &&
      seekThumbnailPreviewEnabled == other.seekThumbnailPreviewEnabled &&
      _sameLanguages(preferredAudioLanguages, other.preferredAudioLanguages) &&
      _sameLanguages(
        preferredSubtitleLanguages,
        other.preferredSubtitleLanguages,
      ) &&
      autoResumeLastPosition == other.autoResumeLastPosition &&
      resumeRewindSeconds == other.resumeRewindSeconds &&
      preferQualitySource == other.preferQualitySource &&
      autoPlayNextEpisode == other.autoPlayNextEpisode &&
      pauseOnMinimize == other.pauseOnMinimize &&
      holdBoostRate == other.holdBoostRate &&
      autoSkipOpEd == other.autoSkipOpEd &&
      screenshotIncludeSubtitles == other.screenshotIncludeSubtitles &&
      subtitlePresentation == other.subtitlePresentation &&
      skipNonMainFeatureOnAutoNext == other.skipNonMainFeatureOnAutoNext &&
      pauseOnAudioDeviceDisconnect == other.pauseOnAudioDeviceDisconnect &&
      pauseOnSystemLock == other.pauseOnSystemLock &&
      screenshotCopyToClipboard == other.screenshotCopyToClipboard;

  @override
  int get hashCode => Object.hash(
    hwdecEnabled,
    hwdecMode,
    defaultAspectPreset,
    fontConfig.preset,
    fontConfig.customFamilyName,
    seekThumbnailPreviewEnabled,
    Object.hashAll(preferredAudioLanguages),
    Object.hashAll(preferredSubtitleLanguages),
    autoResumeLastPosition,
    Object.hash(resumeRewindSeconds, preferQualitySource),
    autoPlayNextEpisode,
    pauseOnMinimize,
    holdBoostRate,
    autoSkipOpEd,
    screenshotIncludeSubtitles,
    subtitlePresentation,
    skipNonMainFeatureOnAutoNext,
    pauseOnAudioDeviceDisconnect,
    pauseOnSystemLock,
    screenshotCopyToClipboard,
  );

  static bool _sameLanguages(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool? _readBool(Object? value) => value is bool ? value : null;

  static List<String> _readLanguages(Object? raw, List<String> fallback) {
    if (raw is! List<Object?>) return fallback;
    if (raw.isEmpty) return const <String>[];

    final languages = <String>[
      for (final value in raw) ?_nonEmptyString(value),
    ];
    return languages.isEmpty ? fallback : List<String>.unmodifiable(languages);
  }
}

String? _nonEmptyString(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  return value.isEmpty ? null : value;
}

/// Matches mpv's current `aid` to an audio track in the current snapshot.
///
/// When `aid` is automatic or unavailable, an explicit `track-list` selected
/// flag can identify the track. A disabled or unmatched numeric ID clears it.
String? resolveActiveAudioTrackId({
  required Object? aid,
  required Iterable<TrackInfo> tracks,
}) {
  final value = aid is String ? aid.trim() : aid;
  if (value == 'no') return null;

  final mpvId = switch (value) {
    int() => value,
    String() => int.tryParse(value, radix: 10),
    _ => null,
  };
  if (mpvId != null && mpvId <= 0) return null;

  for (final track in tracks) {
    if (track.type != TrackType.audio) continue;
    final trackId = int.tryParse(track.id, radix: 10);
    if (trackId == null || trackId <= 0) continue;
    if (mpvId == null ? track.isSelected : trackId == mpvId) {
      return track.id;
    }
  }
  return null;
}
