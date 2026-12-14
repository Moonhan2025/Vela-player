import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../ui/vela_toast.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'display_info_coordinator.dart';

class TrackPresentationCoordinator {
  TrackPresentationCoordinator({
    required this.playerBackend,
    required this.readGeneration,
    required this.hasCurrentMedia,
    required this.serialize,
    required this.preferences,
    required this.pushToast,
    required this.enableLocalFontProbe,
    required this.settings,
    required this.audioCoordinator,
    required this.isDisposed,
    required this.isInitialized,
    required this.isCurrent,
    required this.isOpen,
    required this.readItem,
    required this.readPlayback,
    required this.readOpeningGeneration,
    required this.openingFailed,
    required this.updatePreference,
    required this.readEngineProperty,
  });

  final PlayerBackend playerBackend;
  final int Function() readGeneration;
  final bool Function(int) hasCurrentMedia;
  final Future<void> Function(Future<void> Function()) serialize;
  final ValueListenable<PlaybackPreferences> preferences;
  final void Function(String, {String? subtitle, VelaToastKind kind}) pushToast;
  final bool enableLocalFontProbe;
  final AppSettingsStore settings;
  final AudioCoordinator audioCoordinator;
  final bool Function() isDisposed;
  final bool Function() isInitialized;
  final bool Function(int) isCurrent;
  final bool Function() isOpen;
  final MediaItem? Function() readItem;
  final PlaybackState Function() readPlayback;
  final int? Function() readOpeningGeneration;
  final bool Function() openingFailed;
  final Future<void> Function(PlaybackPreferences Function(PlaybackPreferences)) updatePreference;
  final Future<String> Function(String) readEngineProperty;

  final _secondarySubtitleTrackId = ValueNotifier<String?>(null);
  final _subDelaySeconds = ValueNotifier(0.0);
  final _manuallySelectedTracks = <TrackType>{};
  final _appliedTrackMemory = <TrackType>{};
  String? _seriesAudioLanguage;
  String? _seriesSubtitleLanguage;
  int? _seriesSubtitleDelayMs;
  double? _seriesSubtitleScale;

  void setSeriesPreferences(SeriesPreference? pref) {
    _seriesAudioLanguage = _cleanLang(pref?.audioLanguage);
    _seriesSubtitleLanguage = _cleanLang(pref?.subtitleLanguage);
    _seriesSubtitleDelayMs = pref?.subtitleDelayMs;
    _seriesSubtitleScale = pref?.subtitleScale;
  }

  static String? _cleanLang(String? raw) {
    final trimmed = raw?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// Ephemerally injects per-series track languages ahead of global defaults
  /// without modifying [AppSettingsStore].
  PlaybackPreferences effectiveTrackLanguagePreferences(
    PlaybackPreferences global,
  ) {
    if (_seriesAudioLanguage == null && _seriesSubtitleLanguage == null) {
      return global;
    }
    return global.copyWith(
      preferredAudioLanguages: _seriesAudioLanguage == null
          ? null
          : <String>[
              ..._expandLanguageTags(_seriesAudioLanguage!),
              ...global.preferredAudioLanguages,
            ],
      preferredSubtitleLanguages: _seriesSubtitleLanguage == null
          ? null
          : <String>[
              ..._expandLanguageTags(_seriesSubtitleLanguage!),
              ...global.preferredSubtitleLanguages,
            ],
    );
  }

  Future<void> applyLiveSeriesPreferences(
    SeriesPreference? pref,
    int generation,
  ) async {
    final prevAudio = _seriesAudioLanguage;
    final prevSub = _seriesSubtitleLanguage;
    setSeriesPreferences(pref);
    if (prevAudio != _seriesAudioLanguage) {
      _appliedTrackMemory.remove(TrackType.audio);
    }
    if (prevSub != _seriesSubtitleLanguage) {
      _appliedTrackMemory.remove(TrackType.subtitle);
    }
    if (!isCurrent(generation)) return;
    final config = preferences.value.subtitlePresentation;
    final effectiveScale = _seriesSubtitleScale ?? config.scale;
    await _setSubtitleProperty('sub-scale', '$effectiveScale');
    if (!isCurrent(generation)) return;
    await resetEngineDelays(generation);
    if (!isCurrent(generation)) return;
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) {
      await backend.setPreferredTrackLanguages(
        effectiveTrackLanguagePreferences(preferences.value),
      );
    }
    if (isCurrent(generation) && isOpen()) {
      await restoreSeriesTracks(generation);
    }
  }
  ValueListenable<String?> get secondarySubtitleTrackIdNotifier =>
      _secondarySubtitleTrackId;
  ValueListenable<double> get subDelaySecondsListenable => _subDelaySeconds;
  /// Compatibility read for alternate backends that do not publish live sid
  /// changes in their track snapshots.
  Future<String?> readSubtitleSelection() async {
    if (playerBackend is LibmpvPlanBPlayerBackend) return null;
    return readEngineProperty('sid');
  }
  Future<void> setSubtitleScale(double scale) => _updateSubtitlePresentation(
    (current) => current.copyWith(scale: scale),
    (config) => _setSubtitleProperty('sub-scale', '${config.scale}'),
  );

  Future<void> setSubtitleVerticalPos(int pos) => _updateSubtitlePresentation(
    (current) => current.copyWith(verticalPos: pos),
    (config) => _setSubtitleProperty('sub-pos', '${config.verticalPos}'),
  );

  Future<void> setAutoLoadSiblingFonts(bool enabled) => _updateSubtitlePresentation(
    (current) => current.copyWith(autoLoadSiblingFonts: enabled),
    (config) async => _setSubtitleProperty(
      'sub-fonts-dir',
      await _siblingFontsDirectory(isOpen() ? readItem() : null, config),
    ),
  );

  Future<void> _updateSubtitlePresentation(
    SubtitlePresentationConfig Function(SubtitlePresentationConfig) update,
    Future<void> Function(SubtitlePresentationConfig) apply,
  ) => serialize(() async {
    if (isDisposed()) return;
    await updatePreference((current) => current.copyWith(
      subtitlePresentation: update(current.subtitlePresentation),
    ));
    if (isInitialized() && !isDisposed()) {
      await apply(preferences.value.subtitlePresentation);
    }
  });

  Future<bool> _setSubtitleProperty(String name, String value) async {
    try {
      await playerBackend.setEngineProperty(name, value);
      return true;
    } catch (_) {
      // Subtitle presentation options may be unavailable on alternate backends.
      return false;
    }
  }

  Future<String> _siblingFontsDirectory(
    MediaItem? item,
    SubtitlePresentationConfig config,
  ) => siblingFontsDirectory(item, config, enabled: enableLocalFontProbe);

  static Future<String> siblingFontsDirectory(
    MediaItem? item,
    SubtitlePresentationConfig config, {
    required bool enabled,
  }) async {
    if (!enabled || !config.autoLoadSiblingFonts || item?.kind != MediaSourceKind.localFile) {
      return '';
    }
    final parent = Directory(p.dirname(p.absolute(item!.locator)));
    try {
      // A single case-insensitive probe on Windows. Keep mixed-case
      // directory support on case-sensitive file systems.
      final candidates = Platform.isWindows
          ? [Directory(p.join(parent.path, 'Fonts'))]
          : await parent.list(followLinks: false)
              .where((e) => e is Directory && p.basename(e.path).toLowerCase() == 'fonts')
              .cast<Directory>().toList();
      for (final candidate in candidates) {
        if (!await candidate.exists()) continue;
        final physicalParent = await parent.resolveSymbolicLinks();
        final physical = await candidate.resolveSymbolicLinks();
        if (p.equals(p.join(physicalParent, p.basename(candidate.path)), physical)) {
          return p.normalize(physical).replaceAll('\\', '/');
        }
      }
    } on FileSystemException {
      // A missing or unreadable directory leaves the media on default fonts.
    }
    return '';
  }

  Future<void> prepareSubtitlePresentation(MediaItem item, int generation) async {
    final config = preferences.value.subtitlePresentation;
    final effectiveScale = _seriesSubtitleScale ?? config.scale;
    await _writeSecondarySubtitleTrack(null);
    for (final (name, value) in [
      ('sub-scale', '$effectiveScale'),
      ('sub-pos', '${config.verticalPos}'),
      ('sub-fonts-dir', await _siblingFontsDirectory(item, config)),
    ]) {
      if (!isCurrent(generation)) return;
      await _setSubtitleProperty(name, value);
    }
  }

  void resetSelection() {
    _manuallySelectedTracks.clear();
    _appliedTrackMemory.clear();
  }

  void resetDelay() {
    _subDelaySeconds.value = 0;
  }

  Future<void> clearPresentation() async {
    await _writeSecondarySubtitleTrack(null);
    await _setSubtitleProperty('sub-fonts-dir', '');
  }

  Future<void> attachDroppedTracks(
    List<String> subtitlePaths,
    List<String> audioPaths,
    int generation,
  ) async {
    if (subtitlePaths.isEmpty && audioPaths.isEmpty) return;
    await serialize(() async {
      if (!hasCurrentMedia(generation)) return;
      for (final path in subtitlePaths) {
        if (!hasCurrentMedia(generation)) return;
        try {
          await _attachSubtitles([path], generation);
          if (!hasCurrentMedia(generation)) return;
          pushToast(
            '已加载外挂字幕',
            subtitle: p.basename(path),
            kind: VelaToastKind.success,
          );
        } catch (_) {
          if (!hasCurrentMedia(generation)) return;
          pushToast('无法加载外挂字幕', kind: VelaToastKind.error);
        }
      }
      for (final path in audioPaths) {
        if (!hasCurrentMedia(generation)) return;
        _manuallySelectedTracks.add(TrackType.audio);
        try {
          await playerBackend.sendEngineCommand(['audio-add', path, 'select']);
          if (!isCurrent(generation)) return;
          pushToast(
            '已加载外挂音轨',
            subtitle: p.basename(path),
            kind: VelaToastKind.success,
          );
        } catch (_) {
          if (!isCurrent(generation)) return;
          pushToast('无法加载外挂音轨', kind: VelaToastKind.error);
        }
      }
    });
  }

  Future<void> discoverOpeningSubtitles(
    LocalFileMediaSourceProvider provider,
    String path,
    int generation,
  ) async {
    try {
      final subtitles = await provider.findSiblingSubtitles(path);
      if (subtitles.isEmpty || !isCurrent(generation)) return;
      await serialize(() async {
        if (readOpeningGeneration() != generation ||
            openingFailed() || !isOpen()) {
          return;
        }
        await _attachSubtitles(subtitles, generation, select: false);
      });
    } catch (_) {
      // Unreadable sibling files must never prevent playback.
    }
  }

  Future<void> _attachSubtitles(
    List<String> paths,
    int generation, {
    bool select = true,
  }) async {
    for (final path in paths) {
      if (!isCurrent(generation)) return;
      await playerBackend.sendEngineCommand([
        'sub-add', path, select ? 'select' : 'auto',
      ]);
    }
  }

  Future<void> resetEngineDelays(int generation) async {
    final seriesDelayMs = _seriesSubtitleDelayMs;
    final clampedSeconds = seriesDelayMs == null
        ? 0.0
        : (seriesDelayMs / 1000.0).clamp(-30.0, 30.0).toDouble();
    final effectiveSeconds = clampedSeconds == 0 ? 0.0 : clampedSeconds;
    _subDelaySeconds.value = effectiveSeconds;
    if (!isCurrent(generation)) return;
    try {
      await playerBackend.setEngineProperty(
        'sub-delay',
        effectiveSeconds == 0 ? '0' : effectiveSeconds.toString(),
      );
    } catch (_) {
      // Subtitle delay overrides are optional on alternate backends.
    }
    if (isCurrent(generation)) {
      await audioCoordinator.onMediaOpened(generation);
    }
  }

  Future<void> adjustSubDelay(double deltaSeconds) => _adjustDelay(
    deltaSeconds,
    seconds: _subDelaySeconds,
    limit: 30,
    property: 'sub-delay',
    label: '字幕延迟',
    isDelta: true,
  );

  Future<void> setSubDelay(double seconds) => _adjustDelay(
    seconds,
    seconds: _subDelaySeconds,
    limit: 30,
    property: 'sub-delay',
    label: '字幕延迟',
    isDelta: false,
  );

  Future<void> resetSubDelay() => setSubDelay(0);

  Future<void> adjustAudioDelay(double deltaSeconds) async {
    final generation = readGeneration();
    if (!deltaSeconds.isFinite || !hasCurrentMedia(generation)) return;
    await audioCoordinator.adjustAudioDelay(deltaSeconds);
    if (!hasCurrentMedia(generation)) return;
    final seconds = audioCoordinator.delaySecondsNotifier.value;
    final sign = seconds > 0 ? '+' : '';
    pushToast('音轨延迟 $sign${seconds.toStringAsFixed(2)} s');
  }

  Future<void> _adjustDelay(
    double value, {
    required ValueNotifier<double> seconds,
    required double limit,
    required String property,
    required String label,
    required bool isDelta,
  }) async {
    final generation = readGeneration();
    if (!value.isFinite || !hasCurrentMedia(generation)) return;
    await serialize(() async {
      if (!hasCurrentMedia(generation)) return;
      final clamped = (isDelta ? seconds.value + value : value)
          .clamp(-limit, limit)
          .toDouble();
      final next = clamped == 0 ? 0.0 : clamped;
      try {
        await playerBackend.setEngineProperty(property, next.toString());
      } catch (_) {
        if (hasCurrentMedia(generation)) {
          pushToast('无法调整$label', kind: VelaToastKind.error);
        }
        return;
      }
      if (!hasCurrentMedia(generation)) return;
      seconds.value = next;
      final sign = next > 0 ? '+' : '';
      pushToast('$label $sign${next.toStringAsFixed(2)} s');
    });
  }

  Future<void> cycleAudioTrack() => _cycleTrack(TrackType.audio);

  Future<void> cycleSubtitleTrack() => _cycleTrack(TrackType.subtitle);

  Future<void> setSecondarySubtitleTrack(String? trackId) {
    final generation = readGeneration();
    return serialize(() async {
      if (!hasCurrentMedia(generation)) return;
      final tracks = playerBackend.currentState.tracks;
      final candidate = resolveActiveSecondarySubtitleTrackId(
        secondarySid: trackId,
        tracks: tracks,
      );
      final primary = candidate == null ? null : await _readPrimarySubtitleTrackId();
      if (!hasCurrentMedia(generation)) return;
      await _writeSecondarySubtitleTrack(candidate == primary ? null : candidate);
    });
  }

  Future<String?> _readPrimarySubtitleTrackId() async {
    final sid = (await playerBackend.getEngineProperty('sid'))?.trim();
    if (sid == 'no') return null;
    if (int.tryParse(sid ?? '') != null) return sid;
    final current = await playerBackend.getEngineProperty('current-tracks/sub/id');
    if (int.tryParse(current ?? '') != null) return current;
    return playerBackend.currentState.tracks.where((track) =>
        track.type == TrackType.subtitle && track.isSelected &&
        track.id != _secondarySubtitleTrackId.value).firstOrNull?.id;
  }

  Future<void> _writeSecondarySubtitleTrack(String? id) async {
    final applied = await _setSubtitleProperty('secondary-sid', id ?? 'no');
    if (!isDisposed() && (applied || id == null)) {
      _secondarySubtitleTrackId.value = id;
    }
  }

  Future<void> _cycleTrack(TrackType type) {
    final generation = readGeneration();
    return serialize(() async {
      if (!hasCurrentMedia(generation)) return;
      final tracks = playerBackend.currentState.tracks
          .where((track) => track.type == type && track.id != 'no' && track.id != 'auto')
          .toList();
      if (tracks.isEmpty) return;
      final selected = tracks.indexWhere((track) => track.isSelected);
      final next = selected + 1;
      final id = next == tracks.length && type == TrackType.subtitle
          ? 'no'
          : tracks[next % tracks.length].id;
      await _selectTrack(type, id, generation);
    });
  }

  String _trackSeriesKey(MediaItem item) {
    // Use the same filename parser as the background identity resolver so
    // track memory is available before the local file hash has finished.
    final title = item.kind == MediaSourceKind.localFile
        ? LocalFileMediaSourceProvider.parseTitleAndEpisode(
            p.basenameWithoutExtension(item.locator),
          ).title
        : item.metadata['seriesTitle'];
    return DisplayInfoCoordinator.seriesKeyFor(item, item.episodeIdentity, fallbackTitle: title);
  }

  static String _trackHint(TrackInfo track) {
    final metadata = [track.language, track.title, track.codec]
        .map((value) => value?.trim().toLowerCase() ?? '')
        .toList();
    if (metadata[0].isEmpty && metadata[1].isEmpty) return 'id:${track.id}';
    return jsonEncode([...metadata, track.isExternal]);
  }

  Future<void> restoreSeriesTracks(int generation) async {
    final item = readItem();
    if (item == null || !isCurrent(generation)) return;
    final tracks = playerBackend.currentState.tracks;

    Future<bool> applySeriesLanguage(TrackType type, String? preferredLang) async {
      if (preferredLang == null) return false;
      if (_manuallySelectedTracks.contains(type) ||
          _appliedTrackMemory.contains(type)) {
        return true;
      }
      final normalized = preferredLang.trim().toLowerCase();
      if (type == TrackType.subtitle &&
          const {'no', 'off', 'none'}.contains(normalized)) {
        _appliedTrackMemory.add(type);
        try {
          await playerBackend.selectTrack(TrackType.subtitle, 'no');
        } catch (_) {}
        return true;
      }
      if (tracks.isEmpty) return true;
      final match = _findTrackForLanguage(tracks, type, normalized);
      if (match != null) {
        _appliedTrackMemory.add(type);
        try {
          if (!match.isSelected) {
            await playerBackend.selectTrack(type, match.id);
          }
        } catch (_) {}
      }
      return true;
    }

    final audioHandled = await applySeriesLanguage(
      TrackType.audio,
      _seriesAudioLanguage,
    );
    if (!isCurrent(generation)) return;
    final subHandled = await applySeriesLanguage(
      TrackType.subtitle,
      _seriesSubtitleLanguage,
    );
    if (!isCurrent(generation) || (audioHandled && subHandled)) return;

    final key = _trackSeriesKey(item);
    final memory = settings.seriesTrackMemory
        .where((entry) => entry.seriesKey == key)
        .firstOrNull;
    if (memory == null) return;

    var usedMemory = false;
    for (final type in [TrackType.audio, TrackType.subtitle]) {
      if (!isCurrent(generation)) break;
      if ((type == TrackType.audio && audioHandled) ||
          (type == TrackType.subtitle && subHandled)) {
        continue;
      }
      if (_manuallySelectedTracks.contains(type) || _appliedTrackMemory.contains(type)) {
        continue;
      }
      final hint = type == TrackType.audio
          ? memory.audioTrackHint
          : memory.subtitleTrackHint;
      if (hint == null) continue;
      final match = tracks.where((track) =>
          track.type == type && _trackHint(track) == hint).firstOrNull;
      final id = hint == 'no' ? 'no' : match?.id;
      if (id == null || tracks.isEmpty) continue;
      _appliedTrackMemory.add(type);
      try {
        if (match?.isSelected != true) await playerBackend.selectTrack(type, id);
        usedMemory = true;
      } catch (_) {
        // mpv's automatic language/default selection remains available.
      }
    }
    if (usedMemory && isCurrent(generation)) {
      await settings.rememberSeriesTracks(key);
    }
  }

  static List<String> _expandLanguageTags(String raw) {
    final normalized = raw.trim().toLowerCase();
    return switch (normalized) {
      'ja' || 'jpn' || 'jp' => const ['jpn', 'ja'],
      'zh' || 'zho' || 'chi' => const ['chs', 'zh-Hans', 'zho', 'chi', 'zh'],
      'chs' || 'zh-hans' || 'sc' => const ['chs', 'zh-Hans', 'sc', 'zho', 'zh'],
      'cht' || 'zh-hant' || 'tc' => const ['cht', 'zh-Hant', 'tc', 'zho', 'zh'],
      'en' || 'eng' => const ['eng', 'en'],
      _ => <String>[raw.trim()],
    };
  }

  static TrackInfo? _findTrackForLanguage(
    List<TrackInfo> tracks,
    TrackType type,
    String normalizedLang,
  ) {
    final tags = _expandLanguageTags(
      normalizedLang,
    ).map((t) => t.toLowerCase()).toSet();
    for (final track in tracks) {
      if (track.type != type) continue;
      final lang = track.language?.trim().toLowerCase() ?? '';
      if (lang.isNotEmpty &&
          (tags.contains(lang) ||
              tags.any((tag) => lang.startsWith('$tag-')))) {
        return track;
      }
    }
    for (final track in tracks) {
      if (track.type != type) continue;
      final title = track.title?.trim().toLowerCase() ?? '';
      if (title.isNotEmpty && tags.any(title.contains)) {
        return track;
      }
    }
    return null;
  }

  Future<void> selectTrack(TrackType type, String id) {
    final generation = readGeneration();
    return serialize(() => _selectTrack(type, id, generation));
  }

  Future<void> _selectTrack(TrackType type, String id, int generation) async {
    if (!isCurrent(generation)) return;
    final item = readItem();
    if (item != null &&
        (!isOpen() || readOpeningGeneration() != generation)) {
      return;
    }
    final remember = item != null && type != TrackType.video;
    final track = readPlayback().tracks
        .where((track) => track.type == type && track.id == id)
        .firstOrNull;
    if (remember) _manuallySelectedTracks.add(type);
    if (type == TrackType.subtitle && id == _secondarySubtitleTrackId.value) {
      await _writeSecondarySubtitleTrack(null);
      if (!isCurrent(generation)) return;
    }
    await playerBackend.selectTrack(type, id);
    if (type == TrackType.subtitle && id == 'auto' && isCurrent(generation)) {
      final secondary = _secondarySubtitleTrackId.value;
      if (secondary != null && secondary == await _readPrimarySubtitleTrackId() &&
          isCurrent(generation)) {
        await _writeSecondarySubtitleTrack(null);
      }
    }
    if (!remember || !isCurrent(generation)) return;
    final hint = switch (id) {
      'auto' => '',
      'no' => 'no',
      _ => track == null ? null : _trackHint(track),
    };
    if (hint == null) return;
    await settings.rememberSeriesTracks(
      _trackSeriesKey(item),
      audioTrackHint: type == TrackType.audio ? hint : null,
      subtitleTrackHint: type == TrackType.subtitle ? hint : null,
    );
  }

  void dispose() {
    _secondarySubtitleTrackId.dispose();
    _subDelaySeconds.dispose();
  }
}
