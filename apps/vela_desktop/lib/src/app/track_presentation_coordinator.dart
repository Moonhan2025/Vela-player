import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import 'danmaku_session/search_index.dart' show VelaToastKind;
import '../config/index.dart';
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
  final _osdSubtitleAvoidanceEnabled = ValueNotifier<bool>(true);
  final _manuallySelectedTracks = <TrackType>{};
  final _appliedTrackMemory = <TrackType>{};
  final _primaryAvoidance = _SlotAvoidanceState();
  final _secondaryAvoidance = _SlotAvoidanceState();
  Future<void> _avoidanceWriteTail = Future<void>.value();
  int _avoidanceEpoch = 0;
  int? _avoidanceSessionGeneration;
  bool _osdVisible = false;
  int _osdOccludedHeightPx = 0;
  bool _coordinatorDisposed = false;
  String? _seriesAudioLanguage;
  String? _seriesSubtitleLanguage;
  int? _seriesSubtitleDelayMs;
  double? _seriesSubtitleScale;
  int? _delayGeneration;
  double? _manualSubDelaySeconds;

  void setSeriesPreferences(SeriesPreference? pref) {
    _seriesAudioLanguage = _cleanLang(pref?.audioLanguage);
    _seriesSubtitleLanguage = _cleanLang(pref?.subtitleLanguage);
    _seriesSubtitleDelayMs = pref?.subtitleDelayMs;
    _seriesSubtitleScale = pref?.subtitleScale;
  }

  String? _selectedSubtitleTrackId() {
    final playbackTracks = readPlayback().tracks;
    final tracks = playbackTracks.isNotEmpty
        ? playbackTracks
        : playerBackend.currentState.tracks;
    for (final track in tracks) {
      if (track.type == TrackType.subtitle && track.isSelected) {
        return track.id;
      }
    }
    return null;
  }

  double _baselineSubtitleDelaySeconds() {
    final seriesDelayMs = _seriesSubtitleDelayMs;
    final clampedSeconds = seriesDelayMs == null
        ? 0.0
        : (seriesDelayMs / 1000.0).clamp(-30.0, 30.0).toDouble();
    return clampedSeconds == 0 ? 0.0 : clampedSeconds;
  }

  Future<void> _writeSubtitleDelaySeconds(int generation, double seconds) async {
    _subDelaySeconds.value = seconds;
    if (!isCurrent(generation)) return;
    try {
      await playerBackend.setEngineProperty(
        'sub-delay',
        seconds == 0 ? '0' : seconds.toString(),
      );
    } catch (_) {
      // Subtitle delay overrides are optional on alternate backends.
    }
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
    int generation, {
    bool preserveSessionOverrides = true,
    bool sameVerifiedTrack = true,
  }) async {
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
    await resetEngineDelays(
      generation,
      preserveUserOverride: preserveSessionOverrides && sameVerifiedTrack,
    );
    if (!isCurrent(generation)) return;
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) {
      await backend.setPreferredTrackLanguages(
        effectiveTrackLanguagePreferences(preferences.value),
      );
    }
    if (isCurrent(generation) && isOpen()) {
      await restoreSeriesTracks(
        generation,
        sameVerifiedTrack: sameVerifiedTrack,
      );
    }
  }
  ValueListenable<String?> get secondarySubtitleTrackIdNotifier =>
      _secondarySubtitleTrackId;
  ValueListenable<double> get subDelaySecondsListenable => _subDelaySeconds;
  ValueListenable<bool> get osdSubtitleAvoidanceEnabledListenable =>
      _osdSubtitleAvoidanceEnabled;

  Future<void> setOsdSubtitleAvoidanceEnabled(bool enabled) async {
    if (_coordinatorDisposed) return;
    if (_osdSubtitleAvoidanceEnabled.value == enabled) return;
    _osdSubtitleAvoidanceEnabled.value = enabled;
    if (!enabled) {
      await _restoreAllAvoidanceBaselines(clearOcclusionState: false);
      return;
    }
    final generation = _avoidanceSessionGeneration;
    if (_osdVisible &&
        _osdOccludedHeightPx > 0 &&
        generation != null &&
        isCurrent(generation) &&
        isInitialized() &&
        isOpen()) {
      await _reconcileActiveAvoidanceIfNeeded(
        generation: generation,
        includePrimary: true,
        includeSecondary: true,
      );
    }
  }

  Future<void> setOsdSubtitleOcclusion({
    required bool visible,
    required int occludedHeightPx,
    required int generation,
  }) async {
    if (_coordinatorDisposed) return;
    final normalizedHeight =
        visible && occludedHeightPx > 0 ? occludedHeightPx : 0;
    final effectiveVisible = visible && normalizedHeight > 0;
    if (effectiveVisible) {
      if (!isCurrent(generation)) return;
    } else if (!isCurrent(generation) &&
        _avoidanceSessionGeneration != null &&
        _avoidanceSessionGeneration != generation) {
      return;
    }
    final epoch = ++_avoidanceEpoch;
    _osdVisible = effectiveVisible;
    _osdOccludedHeightPx = normalizedHeight;
    _avoidanceSessionGeneration = effectiveVisible ? generation : null;

    if (!effectiveVisible || !_osdSubtitleAvoidanceEnabled.value) {
      if (!_primaryAvoidance.isApplied && !_secondaryAvoidance.isApplied) {
        return;
      }
      await Future.wait(<Future<void>>[
        _restoreSlotBaseline(secondary: false, expectedEpoch: epoch),
        _restoreSlotBaseline(secondary: true, expectedEpoch: epoch),
      ]);
      return;
    }
    if (!isInitialized() || !isOpen()) return;
    await _reconcileWithEpoch(
      epoch: epoch,
      generation: generation,
      includePrimary: true,
      includeSecondary: true,
    );
  }

  Future<void> restoreSubtitleAvoidanceBaseline({int? generation}) async {
    if (_coordinatorDisposed) return;
    if (generation != null &&
        !isCurrent(generation) &&
        _avoidanceSessionGeneration != null &&
        _avoidanceSessionGeneration != generation) {
      return;
    }
    await _restoreAllAvoidanceBaselines(clearOcclusionState: true);
  }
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
    (config) async {
      await _setSubtitleProperty('sub-pos', '${config.verticalPos}');
      await _reconcileAvoidanceAfterManualChange();
    },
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
    final preservePendingOcclusion = _avoidanceSessionGeneration == generation;
    await _restoreAllAvoidanceBaselines(
      clearOcclusionState: !preservePendingOcclusion,
    );
    if (!isCurrent(generation)) return;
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
    _manualSubDelaySeconds = null;
  }

  Future<void> clearPresentation() async {
    await _restoreAllAvoidanceBaselines(clearOcclusionState: true);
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
      if (select) {
        await _restoreSlotBaseline(secondary: false, bumpEpoch: true);
        if (!isCurrent(generation)) return;
      }
      await playerBackend.sendEngineCommand([
        'sub-add', path, select ? 'select' : 'auto',
      ]);
    }
  }

  Future<void> resetEngineDelays(
    int generation, {
    bool preserveUserOverride = true,
  }) async {
    if (_delayGeneration != generation) {
      _delayGeneration = generation;
      _manualSubDelaySeconds = null;
    }
    if (!preserveUserOverride) {
      _manualSubDelaySeconds = null;
    }
    final manual = _delayGeneration == generation
        ? _manualSubDelaySeconds
        : null;
    final effectiveSeconds = manual ?? _baselineSubtitleDelaySeconds();
    await _writeSubtitleDelaySeconds(generation, effectiveSeconds);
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
      if (property == 'sub-delay') {
        _delayGeneration = generation;
        _manualSubDelaySeconds = next;
      }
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
      final nextId = candidate == primary ? null : candidate;
      if (_secondarySubtitleTrackId.value != nextId) {
        await _restoreSlotBaseline(secondary: true, bumpEpoch: true);
        if (!hasCurrentMedia(generation)) return;
      }
      await _writeSecondarySubtitleTrack(nextId);
      if (!hasCurrentMedia(generation)) return;
      await _reconcileActiveAvoidanceIfNeeded(
        generation: generation,
        includePrimary: false,
        includeSecondary: true,
      );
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
    if (id == null) {
      await _restoreSlotBaseline(secondary: true, bumpEpoch: true);
      if (_coordinatorDisposed) return;
    }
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

  Future<void> restoreSeriesTracks(
    int generation, {
    bool sameVerifiedTrack = true,
  }) async {
    await _restoreSeriesTracksCore(
      generation,
      sameVerifiedTrack: sameVerifiedTrack,
    );
    await _reconcileAvoidanceAfterTracksChanged(generation);
  }

  Future<void> _restoreSeriesTracksCore(
    int generation, {
    bool sameVerifiedTrack = true,
  }) async {
    final item = readItem();
    if (item == null || !isCurrent(generation) || !sameVerifiedTrack) return;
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
          await _restoreSlotBaseline(secondary: false, bumpEpoch: true);
          if (!isCurrent(generation)) return true;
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
            if (type == TrackType.subtitle) {
              await _restoreSlotBaseline(secondary: false, bumpEpoch: true);
              if (!isCurrent(generation)) return true;
            }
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
        if (match?.isSelected != true) {
          if (type == TrackType.subtitle) {
            await _restoreSlotBaseline(secondary: false, bumpEpoch: true);
            if (!isCurrent(generation)) break;
          }
          await playerBackend.selectTrack(type, id);
        }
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
    final previousSubtitleTrackId = type == TrackType.subtitle
        ? _selectedSubtitleTrackId()
        : null;
    final track = readPlayback().tracks
        .where((track) => track.type == type && track.id == id)
        .firstOrNull;
    if (remember) _manuallySelectedTracks.add(type);
    if (type == TrackType.subtitle && id == _secondarySubtitleTrackId.value) {
      await _writeSecondarySubtitleTrack(null);
      if (!isCurrent(generation)) return;
    }
    if (type == TrackType.subtitle) {
      await _restoreSlotBaseline(secondary: false, bumpEpoch: true);
      if (!isCurrent(generation)) return;
    }
    await playerBackend.selectTrack(type, id);
    if (type == TrackType.subtitle &&
        id != previousSubtitleTrackId &&
        _manualSubDelaySeconds != null &&
        isCurrent(generation)) {
      _manualSubDelaySeconds = null;
      _delayGeneration = generation;
      await _writeSubtitleDelaySeconds(
        generation,
        _baselineSubtitleDelaySeconds(),
      );
    }
    if (type == TrackType.subtitle && id == 'auto' && isCurrent(generation)) {
      final secondary = _secondarySubtitleTrackId.value;
      if (secondary != null && secondary == await _readPrimarySubtitleTrackId() &&
          isCurrent(generation)) {
        await _writeSecondarySubtitleTrack(null);
      }
    }
    if (type == TrackType.subtitle && isCurrent(generation)) {
      await _reconcileActiveAvoidanceIfNeeded(
        generation: generation,
        primaryTrackIdHint: id,
        includePrimary: true,
        includeSecondary: false,
      );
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

  List<TrackInfo> _currentSubtitleTracks() {
    final backendTracks = playerBackend.currentState.tracks;
    final source = backendTracks.isNotEmpty ? backendTracks : readPlayback().tracks;
    return source
        .where((track) => track.type == TrackType.subtitle)
        .toList(growable: false);
  }

  TrackInfo? _resolveSecondarySubtitleTrack({required List<TrackInfo> tracks}) {
    final secondaryId = _secondarySubtitleTrackId.value;
    if (secondaryId == null || secondaryId == 'no' || secondaryId == 'auto') {
      return null;
    }
    for (final track in tracks) {
      if (track.id == secondaryId) return track;
    }
    return null;
  }

  Future<TrackInfo?> _resolvePrimarySubtitleTrack({
    required List<TrackInfo> tracks,
    String? hint,
  }) async {
    if (hint == 'no') return null;
    if (hint != null && hint != 'auto') {
      for (final track in tracks) {
        if (track.id == hint) return track;
      }
      return null;
    }
    if (hint == null) {
      final secondaryId = _secondarySubtitleTrackId.value;
      for (final track in tracks) {
        if (track.isSelected && track.id != secondaryId) {
          return track;
        }
      }
    }
    final activeId = await _readPrimarySubtitleTrackId();
    if (activeId == null) return null;
    for (final track in tracks) {
      if (track.id == activeId) return track;
    }
    return null;
  }

  bool _isSlotAttemptValid({
    required bool secondary,
    required int epoch,
    required int generation,
    required String? expectedTrackId,
    required String? primaryTrackIdHint,
  }) {
    if (_coordinatorDisposed ||
        isDisposed() ||
        epoch != _avoidanceEpoch ||
        !isCurrent(generation) ||
        !isInitialized() ||
        !isOpen()) {
      return false;
    }
    final tracks = _currentSubtitleTracks();
    if (secondary) {
      return _resolveSecondarySubtitleTrack(tracks: tracks)?.id ==
          expectedTrackId;
    }
    if (primaryTrackIdHint == 'no') return expectedTrackId == null;
    if (primaryTrackIdHint != null && primaryTrackIdHint != 'auto') {
      final match = tracks.where((t) => t.id == primaryTrackIdHint).firstOrNull;
      return match?.id == expectedTrackId;
    }
    final secondaryId = _secondarySubtitleTrackId.value;
    final selected = tracks
        .where((t) => t.isSelected && t.id != secondaryId)
        .firstOrNull;
    if (selected != null) return selected.id == expectedTrackId;
    return expectedTrackId == null ||
        tracks.any((t) => t.id == expectedTrackId);
  }

  Future<void> _reconcileAvoidanceAfterManualChange() async {
    final generation = _avoidanceSessionGeneration;
    if (_coordinatorDisposed ||
        isDisposed() ||
        !isInitialized() ||
        !isOpen() ||
        !_osdVisible ||
        _osdOccludedHeightPx <= 0 ||
        !_osdSubtitleAvoidanceEnabled.value ||
        generation == null ||
        !isCurrent(generation)) {
      return;
    }
    await _reconcileActiveAvoidanceIfNeeded(
      generation: generation,
      includePrimary: true,
      includeSecondary: true,
    );
  }

  Future<void> _reconcileAvoidanceAfterTracksChanged(int generation) async {
    if (_coordinatorDisposed ||
        isDisposed() ||
        !isCurrent(generation) ||
        !isOpen()) {
      return;
    }
    final activeForSession =
        _osdVisible &&
        _osdOccludedHeightPx > 0 &&
        _osdSubtitleAvoidanceEnabled.value &&
        _avoidanceSessionGeneration == generation;
    if (!activeForSession &&
        !_primaryAvoidance.isApplied &&
        !_secondaryAvoidance.isApplied) {
      return;
    }
    await _reconcileActiveAvoidanceIfNeeded(
      generation: generation,
      includePrimary: true,
      includeSecondary: true,
    );
  }

  Future<void> _reconcileActiveAvoidanceIfNeeded({
    required int generation,
    String? primaryTrackIdHint,
    required bool includePrimary,
    required bool includeSecondary,
  }) async {
    if (_coordinatorDisposed || isDisposed() || !isCurrent(generation)) return;
    final epoch = ++_avoidanceEpoch;
    await _reconcileWithEpoch(
      epoch: epoch,
      generation: generation,
      primaryTrackIdHint: primaryTrackIdHint,
      includePrimary: includePrimary,
      includeSecondary: includeSecondary,
    );
  }

  Future<void> _reconcileWithEpoch({
    required int epoch,
    required int generation,
    String? primaryTrackIdHint,
    required bool includePrimary,
    required bool includeSecondary,
  }) async {
    if (_coordinatorDisposed ||
        isDisposed() ||
        epoch != _avoidanceEpoch ||
        !isCurrent(generation)) {
      return;
    }
    final backend = playerBackend;
    if (backend is! SubtitleAvoidanceControl) return;

    final shouldShift =
        _osdVisible &&
        _osdOccludedHeightPx > 0 &&
        _osdSubtitleAvoidanceEnabled.value &&
        isInitialized() &&
        isOpen();
    final needsPrimaryRestore = includePrimary && _primaryAvoidance.isApplied;
    final needsSecondaryRestore = includeSecondary && _secondaryAvoidance.isApplied;
    if (!shouldShift && !needsPrimaryRestore && !needsSecondaryRestore) {
      return;
    }

    final tracks = _currentSubtitleTracks();
    TrackInfo? primaryTrack;
    String? expectedPrimaryId;
    if (includePrimary) {
      primaryTrack = await _resolvePrimarySubtitleTrack(
        tracks: tracks,
        hint: primaryTrackIdHint,
      );
      if (_coordinatorDisposed ||
          isDisposed() ||
          epoch != _avoidanceEpoch ||
          !isCurrent(generation)) {
        return;
      }
      expectedPrimaryId = primaryTrack?.id;
    }

    TrackInfo? secondaryTrack;
    String? expectedSecondaryId;
    if (includeSecondary) {
      secondaryTrack = _resolveSecondarySubtitleTrack(
        tracks: _currentSubtitleTracks(),
      );
      expectedSecondaryId = secondaryTrack?.id;
    }

    final futures = <Future<void>>[];
    if (includePrimary) {
      futures.add(
        _reconcileSlot(
          secondary: false,
          epoch: epoch,
          generation: generation,
          shouldShift: shouldShift,
          occludedHeightPx: _osdOccludedHeightPx,
          track: primaryTrack,
          expectedTrackId: expectedPrimaryId,
          primaryTrackIdHint: primaryTrackIdHint,
          control: backend,
        ),
      );
    }
    if (includeSecondary) {
      futures.add(
        _reconcileSlot(
          secondary: true,
          epoch: epoch,
          generation: generation,
          shouldShift: shouldShift,
          occludedHeightPx: _osdOccludedHeightPx,
          track: secondaryTrack,
          expectedTrackId: expectedSecondaryId,
          primaryTrackIdHint: null,
          control: backend,
        ),
      );
    }
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  Future<void> _reconcileSlot({
    required bool secondary,
    required int epoch,
    required int generation,
    required bool shouldShift,
    required int occludedHeightPx,
    required TrackInfo? track,
    required String? expectedTrackId,
    required String? primaryTrackIdHint,
    required SubtitleAvoidanceControl control,
  }) async {
    final slot = secondary ? _secondaryAvoidance : _primaryAvoidance;

    bool isValid() => _isSlotAttemptValid(
      secondary: secondary,
      epoch: epoch,
      generation: generation,
      expectedTrackId: expectedTrackId,
      primaryTrackIdHint: primaryTrackIdHint,
    );

    if (!shouldShift) {
      if (slot.isApplied) {
        await _restoreSlotBaseline(secondary: secondary, expectedEpoch: epoch);
      }
      return;
    }

    final codecAssessment = SubtitleAvoidancePolicy.evaluateTrack(
      track,
      enabled: _osdSubtitleAvoidanceEnabled.value,
      osdOccludedHeightPx: occludedHeightPx,
    );
    if (!codecAssessment.isSafeToShift) {
      if (slot.isApplied) {
        await _restoreSlotBaseline(secondary: secondary, expectedEpoch: epoch);
      }
      return;
    }

    String? sampleText;
    try {
      sampleText = await control.readActiveSubtitleText(secondary: secondary);
    } catch (_) {
      sampleText = null;
    }
    if (!isValid()) return;

    final textAssessment = SubtitleAvoidancePolicy.evaluateTrack(
      track,
      enabled: _osdSubtitleAvoidanceEnabled.value,
      sampleEventText: sampleText,
      osdOccludedHeightPx: occludedHeightPx,
    );
    if (!textAssessment.isSafeToShift) {
      if (slot.isApplied) {
        await _restoreSlotBaseline(secondary: secondary, expectedEpoch: epoch);
      }
      return;
    }

    var useOffset = false;
    try {
      useOffset = await control.supportsSubtitleMarginOffset();
    } catch (_) {
      useOffset = false;
    }
    if (!isValid()) return;

    if (useOffset && secondary) {
      try {
        final secOffset = await control.readSubtitleMarginYOffset(
          secondary: true,
        );
        if (!isValid()) return;
        useOffset = secOffset != null;
      } catch (_) {
        if (!isValid()) return;
        useOffset = false;
      }
    }

    int? currentMarginY;
    try {
      currentMarginY = await control.readSubtitleMarginY(secondary: secondary);
    } catch (_) {
      currentMarginY = null;
    }
    if (!isValid()) return;

    if (useOffset) {
      final userBaseline = currentMarginY ?? 0;
      final fullAssessment = SubtitleAvoidancePolicy.evaluateTrack(
        track,
        enabled: _osdSubtitleAvoidanceEnabled.value,
        sampleEventText: sampleText,
        osdOccludedHeightPx: occludedHeightPx,
        userBaselineMarginPx: userBaseline,
      );
      if (!fullAssessment.isSafeToShift) {
        if (slot.isApplied) {
          await _restoreSlotBaseline(
            secondary: secondary,
            expectedEpoch: epoch,
          );
        }
        return;
      }
      final targetOffset = fullAssessment.additionalMarginPx;
      await _enqueueAvoidanceWrite(isValid, () async {
        if (slot.isApplied && !slot.usedOffsetProperty) {
          await _restoreFallbackMarginInLock(
            control,
            slot,
            secondary: secondary,
            liveMargin: currentMarginY,
          );
        }
        if (targetOffset <= 0) {
          if (slot.isApplied && slot.usedOffsetProperty) {
            try {
              await control.writeSubtitleMarginYOffset(
                secondary: secondary,
                value: 0,
              );
            } catch (_) {}
          }
          slot.reset();
          return;
        }
        if (slot.isApplied &&
            slot.usedOffsetProperty &&
            slot.appliedOffsetPx == targetOffset &&
            slot.trackId == track!.id) {
          return;
        }
        try {
          await control.writeSubtitleMarginYOffset(
            secondary: secondary,
            value: targetOffset,
          );
        } catch (_) {
          return;
        }
        slot
          ..isApplied = true
          ..usedOffsetProperty = true
          ..trackId = track!.id
          ..baselineMarginPx = userBaseline
          ..lastWrittenMarginPx = null
          ..appliedOffsetPx = targetOffset;
      });
      return;
    }

    if (currentMarginY == null) {
      if (slot.isApplied) {
        await _restoreSlotBaseline(secondary: secondary, expectedEpoch: epoch);
      }
      return;
    }

    final int userBaseline;
    if (!slot.isApplied || slot.usedOffsetProperty) {
      userBaseline = currentMarginY;
    } else if (currentMarginY != slot.lastWrittenMarginPx) {
      // External margin adjustment detected while OSD is open: adopt the user's
      // latest margin as baseline so we never snap back to a stale value.
      userBaseline = currentMarginY;
    } else {
      userBaseline = slot.baselineMarginPx ?? currentMarginY;
    }

    final fullAssessment = SubtitleAvoidancePolicy.evaluateTrack(
      track,
      enabled: _osdSubtitleAvoidanceEnabled.value,
      sampleEventText: sampleText,
      osdOccludedHeightPx: occludedHeightPx,
      userBaselineMarginPx: userBaseline,
    );
    if (!fullAssessment.isSafeToShift) {
      if (slot.isApplied) {
        await _restoreSlotBaseline(secondary: secondary, expectedEpoch: epoch);
      }
      return;
    }
    final additional = fullAssessment.additionalMarginPx;
    await _enqueueAvoidanceWrite(isValid, () async {
      if (slot.isApplied && slot.usedOffsetProperty) {
        try {
          await control.writeSubtitleMarginYOffset(
            secondary: secondary,
            value: 0,
          );
        } catch (_) {}
        slot.reset();
      }
      if (additional <= 0) {
        if (slot.isApplied && !slot.usedOffsetProperty) {
          await _restoreFallbackMarginInLock(
            control,
            slot,
            secondary: secondary,
            liveMargin: currentMarginY,
          );
        }
        slot.reset();
        return;
      }
      final targetMargin = userBaseline + additional;
      if (slot.isApplied &&
          !slot.usedOffsetProperty &&
          currentMarginY == targetMargin &&
          slot.lastWrittenMarginPx == targetMargin &&
          slot.baselineMarginPx == userBaseline &&
          slot.trackId == track!.id) {
        return;
      }
      try {
        await control.writeSubtitleMarginY(
          secondary: secondary,
          value: targetMargin,
        );
      } catch (_) {
        return;
      }
      slot
        ..isApplied = true
        ..usedOffsetProperty = false
        ..trackId = track!.id
        ..baselineMarginPx = userBaseline
        ..lastWrittenMarginPx = targetMargin
        ..appliedOffsetPx = additional;
    });
  }

  Future<void> _restoreFallbackMarginInLock(
    SubtitleAvoidanceControl control,
    _SlotAvoidanceState slot, {
    required bool secondary,
    required int? liveMargin,
  }) async {
    final baseline = slot.baselineMarginPx;
    final lastWritten = slot.lastWrittenMarginPx;
    if (baseline != null && (liveMargin == null || liveMargin == lastWritten)) {
      try {
        await control.writeSubtitleMarginY(
          secondary: secondary,
          value: baseline,
        );
      } catch (_) {
        // Best-effort restore during close/dispose/track teardown.
      }
    }
  }

  Future<void> _restoreAllAvoidanceBaselines({
    required bool clearOcclusionState,
  }) async {
    if (_coordinatorDisposed) return;
    final epoch = ++_avoidanceEpoch;
    if (clearOcclusionState) {
      _osdVisible = false;
      _osdOccludedHeightPx = 0;
      _avoidanceSessionGeneration = null;
    }
    if (!_primaryAvoidance.isApplied && !_secondaryAvoidance.isApplied) {
      return;
    }
    await Future.wait(<Future<void>>[
      _restoreSlotBaseline(secondary: false, expectedEpoch: epoch),
      _restoreSlotBaseline(secondary: true, expectedEpoch: epoch),
    ]);
  }

  Future<void> _restoreSlotBaseline({
    required bool secondary,
    int? expectedEpoch,
    bool bumpEpoch = false,
  }) async {
    if (_coordinatorDisposed) return;
    final slot = secondary ? _secondaryAvoidance : _primaryAvoidance;
    if (bumpEpoch) {
      ++_avoidanceEpoch;
    }
    if (!slot.isApplied) return;
    final backend = playerBackend;
    if (backend is! SubtitleAvoidanceControl) {
      slot.reset();
      return;
    }
    final restoreEpoch = expectedEpoch ?? _avoidanceEpoch;
    int? liveMargin;
    if (!slot.usedOffsetProperty) {
      try {
        liveMargin = await backend.readSubtitleMarginY(secondary: secondary);
      } catch (_) {
        liveMargin = null;
      }
      if (_coordinatorDisposed || restoreEpoch != _avoidanceEpoch) {
        return;
      }
    }
    await _enqueueAvoidanceWrite(
      () => !_coordinatorDisposed && restoreEpoch == _avoidanceEpoch,
      () async {
        if (!slot.isApplied) return;
        if (slot.usedOffsetProperty) {
          try {
            await backend.writeSubtitleMarginYOffset(
              secondary: secondary,
              value: 0,
            );
          } catch (_) {
            // Best-effort restore during close/dispose/track teardown.
          }
          slot.reset();
          return;
        }
        await _restoreFallbackMarginInLock(
          backend,
          slot,
          secondary: secondary,
          liveMargin: liveMargin,
        );
        slot.reset();
      },
    );
  }

  Future<void> _enqueueAvoidanceWrite(
    bool Function() isStillValid,
    Future<void> Function() action,
  ) {
    final next = _avoidanceWriteTail.then((_) async {
      if (!isStillValid()) return;
      await action();
    });
    _avoidanceWriteTail = next.catchError((Object _, StackTrace _) {});
    return next;
  }

  Future<void> _restoreOnDispose() async {
    final backend = playerBackend;
    if (backend is! SubtitleAvoidanceControl) return;
    final snapshots = <({
      bool secondary,
      bool isApplied,
      bool usedOffset,
      int? baseline,
      int? lastWritten,
    })>[
      (
        secondary: false,
        isApplied: _primaryAvoidance.isApplied,
        usedOffset: _primaryAvoidance.usedOffsetProperty,
        baseline: _primaryAvoidance.baselineMarginPx,
        lastWritten: _primaryAvoidance.lastWrittenMarginPx,
      ),
      (
        secondary: true,
        isApplied: _secondaryAvoidance.isApplied,
        usedOffset: _secondaryAvoidance.usedOffsetProperty,
        baseline: _secondaryAvoidance.baselineMarginPx,
        lastWritten: _secondaryAvoidance.lastWrittenMarginPx,
      ),
    ];
    _primaryAvoidance.reset();
    _secondaryAvoidance.reset();
    await _enqueueAvoidanceWrite(() => true, () async {
      for (final item in snapshots) {
        if (!item.isApplied) continue;
        try {
          if (item.usedOffset) {
            await backend.writeSubtitleMarginYOffset(
              secondary: item.secondary,
              value: 0,
            );
          } else if (item.baseline != null) {
            final live = await backend.readSubtitleMarginY(
              secondary: item.secondary,
            );
            if (live == null || live == item.lastWritten) {
              await backend.writeSubtitleMarginY(
                secondary: item.secondary,
                value: item.baseline!,
              );
            }
          }
        } catch (_) {
          // Best-effort restore during teardown when backend may already be disposed.
        }
      }
    });
  }

  void dispose() {
    if (_coordinatorDisposed) return;
    if (_primaryAvoidance.isApplied || _secondaryAvoidance.isApplied) {
      unawaited(_restoreOnDispose());
    }
    _coordinatorDisposed = true;
    _avoidanceEpoch++;
    _osdVisible = false;
    _osdOccludedHeightPx = 0;
    _avoidanceSessionGeneration = null;
    _secondarySubtitleTrackId.dispose();
    _subDelaySeconds.dispose();
    _osdSubtitleAvoidanceEnabled.dispose();
  }
}

final class _SlotAvoidanceState {
  bool isApplied = false;
  bool usedOffsetProperty = false;
  String? trackId;
  int? baselineMarginPx;
  int? lastWrittenMarginPx;
  int appliedOffsetPx = 0;

  void reset() {
    isApplied = false;
    usedOffsetProperty = false;
    trackId = null;
    baselineMarginPx = null;
    lastWrittenMarginPx = null;
    appliedOffsetPx = 0;
  }
}
