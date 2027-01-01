import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/versioned_file_store.dart';

/// Minimal machine-local preference store for playback UI switches.
///
/// Watch progress and recent history stay in `LocalWatchHistoryStore`
/// (`%LOCALAPPDATA%\Vela\vela_state.json`); this store only owns lightweight
/// app preferences in a separate `vela_settings.json` so the history schema
/// never grows playback-UI flags.
class AppSettingsStore {
  AppSettingsStore({String? stateFilePath, this.persistToDisk = true})
    : _fileStore = VersionedFileStore(
        file: File(stateFilePath ?? defaultStateFilePath()),
        fileName: 'vela_settings.json',
        schemaVersion: 1,
        // Preserve the existing top-level settings format for older releases.
        writeEnvelope: false,
      ),
      _proxyFileStore = VersionedFileStore(
        file: File(
          p.join(
            p.dirname(stateFilePath ?? defaultStateFilePath()),
            'vela_danmaku_proxy.json',
          ),
        ),
        fileName: 'vela_danmaku_proxy.json',
        schemaVersion: 1,
      );

  final VersionedFileStore _fileStore;
  final VersionedFileStore _proxyFileStore;
  final bool persistToDisk;

  PlaybackPreferences _playbackPreferences = PlaybackPreferences.defaults;
  DanmakuOutboundProxyConfig _danmakuOutboundProxy =
      DanmakuOutboundProxyConfig.defaults;
  AppRuntimePreferences _runtimePreferences = AppRuntimePreferences.defaults;
  final ValueNotifier<AppRuntimePreferences> _runtimePreferencesNotifier =
      ValueNotifier<AppRuntimePreferences>(AppRuntimePreferences.defaults);
  List<SeriesTrackMemoryEntry> _seriesTrackMemory = const [];
  static const _seriesTrackMemoryLimit = 200;
  bool _allowSpeedWithEnhancement = false;
  UpdateChannel _updateChannel = UpdateChannel.stable;
  WindowRectBounds? _windowBounds;
  Future<void>? _loadFuture;
  Future<void>? _lastWrite;
  bool _disposed = false;
  final _allowOverlay = ValueNotifier(false);
  Future<void>? _overlayPreparation;
  bool? _overlayIsolation;
  int _overlayRevision = 0;

  ValueListenable<bool> get allowOverwolfOverlay => _allowOverlay;
  int get overlayRevision => _overlayRevision;
  bool get isolateOverwolf => _overlayIsolation ?? true;

  static bool _allowsOverlay(EnvelopeDecodeResult? doc) {
    if (doc == null || doc.status == EnvelopeDecodeStatus.futureVersion) {
      return false;
    }
    final data = doc.payload;
    if (data == null || data['allowOverwolfOverlay'] != true) return false;
    final version = data['version'];
    if (doc.status == EnvelopeDecodeStatus.ok && !data.containsKey('version')) {
      return true;
    }
    return version is int && version == 1;
  }

  // Startup recovery waits for the first frame. Never await load() here.
  Future<void> prepareOverwolfPolicy() =>
      _overlayPreparation ??= _prepareOverwolfPolicy();

  Future<void> _prepareOverwolfPolicy() async {
    final allow = persistToDisk
        ? _allowsOverlay(await _fileStore.peek())
        : _allowOverlay.value;
    _overlayIsolation ??=
        _disposed || !allow || (persistToDisk && _overlayRevision != 0);
  }

  Future<void> setAllowOverwolfOverlay(
    bool value, {
    bool Function()? canWrite,
  }) {
    final revision = ++_overlayRevision;
    return _persist(
      overlay: value,
      reportFailure: true,
      checkWrite: () {
        if (_disposed ||
            revision != _overlayRevision ||
            canWrite?.call() == false) {
          throw StateError('Overlay setting is no longer writable');
        }
      },
    );
  }

  Future<void> restoreOverwolfIsolation({bool Function()? canWrite}) {
    _overlayIsolation = true;
    return setAllowOverwolfOverlay(false, canWrite: canWrite);
  }

  UpdateChannel get updateChannel => _updateChannel;
  WindowRectBounds? get windowBounds => _windowBounds;
  PlaybackPreferences get playbackPreferences => _playbackPreferences;
  AppRuntimePreferences get runtimePreferences => _runtimePreferences;
  ValueListenable<AppRuntimePreferences> get runtimePreferencesListenable =>
      _runtimePreferencesNotifier;
  bool get allowMultiInstance => _runtimePreferences.allowMultiInstance;
  DownloadSourcePreferences get downloadSourcePreferences =>
      _runtimePreferences.downloadSource;
  Map<String, Object> get downloadSourceDiagnostics =>
      downloadSourcePreferences.toDiagnostics();

  /// Machine-local danmaku outbound proxy configuration stored separately from
  /// `vela_settings.json`, runtime config and `.vela-profile` backups.
  DanmakuOutboundProxyConfig get danmakuOutboundProxy =>
      _danmakuOutboundProxy;

  Future<void> setDanmakuOutboundProxy(
    DanmakuOutboundProxyConfig value,
  ) async {
    final validation = value.validate();
    if (!validation.isValid) {
      throw ArgumentError.value(validation.errorCode, 'value');
    }
    if (persistToDisk) await load();
    final normalized = value.mode == DanmakuOutboundProxyMode.custom
        ? DanmakuOutboundProxyConfig(
            mode: DanmakuOutboundProxyMode.custom,
            customProxyUrl: validation.normalizedUrl,
          )
        : DanmakuOutboundProxyConfig(mode: value.mode);
    _danmakuOutboundProxy = normalized;
    if (!persistToDisk) return;
    await _proxyFileStore.write(<String, Object?>{
      'version': 1,
      'mode': normalized.mode.name,
      if (normalized.customProxyUrl != null)
        'customProxyUrl': normalized.customProxyUrl,
    });
  }

  Future<void> setDownloadSourcePreferences(DownloadSourcePreferences value) =>
      _persist(downloadSource: value);

  bool get lowMemoryMode => _runtimePreferences.lowMemoryMode;
  bool get lowMemoryReduceMotion => _runtimePreferences.lowMemoryReduceMotion;
  bool get effectiveReduceMotion => _runtimePreferences.effectiveReduceMotion;
  bool get skipStartupSplash => _runtimePreferences.skipStartupSplash;
  bool get effectiveSkipStartupSplash =>
      _runtimePreferences.effectiveSkipStartupSplash;
  List<SeriesTrackMemoryEntry> get seriesTrackMemory => _seriesTrackMemory;

  /// Whether reaching the end of an episode should count down into the next
  /// same-folder episode.
  bool get autoNextEpisode => _playbackPreferences.autoPlayNextEpisode;

  /// Whether playback speed above 1.0x stays unlocked while an AnimeJaNai
  /// enhancement slot (any slot != 0) is active. Defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  static String defaultStateFilePath() {
    return VelaDataDir.current().child('vela_settings.json');
  }

  // Startup readers and writers share the barrier. Recovery itself calls
  // reload() directly, so it never waits for its own transaction.
  Future<void>? startupRecovery;

  Future<void> load() async {
    if (startupRecovery case final ready?) await ready;
    if (persistToDisk) await (_loadFuture ??= _load());
  }

  /// Re-reads the settings file after a `.vela-profile` import. The read is
  /// fail-open: corrupted documents keep the previous in-memory preferences.
  Future<void> reload() async {
    if (!persistToDisk) return;
    // A startup prefetch may still be reading the replaced file. Queue the
    // recovered read behind it and make subsequent loads and writers await it.
    _loadFuture = _loadFuture?.then((_) => _load()) ?? _load();
    await _loadFuture;
  }

  Future<void> _load() async {
    try {
      final proxyDoc = await _proxyFileStore.read();
      if (proxyDoc != null) {
        final mode = DanmakuOutboundProxyMode.values
            .where((value) => value.name == proxyDoc['mode'])
            .firstOrNull;
        final rawUrl = proxyDoc['customProxyUrl'];
        final candidate = DanmakuOutboundProxyConfig(
          mode: mode ?? DanmakuOutboundProxyMode.off,
          customProxyUrl: rawUrl is String ? rawUrl : null,
        );
        final validation = candidate.validate();
        if (mode != null && validation.isValid) {
          _danmakuOutboundProxy = candidate.mode ==
                  DanmakuOutboundProxyMode.custom
              ? DanmakuOutboundProxyConfig(
                  mode: DanmakuOutboundProxyMode.custom,
                  customProxyUrl: validation.normalizedUrl,
                )
              : DanmakuOutboundProxyConfig(mode: candidate.mode);
        }
      }
    } catch (_) {
      // Corrupted proxy config falls back to direct connections.
    }
    try {
      var allow = false;
      final document = await _fileStore.readChecked(
        onDecoded: (doc) => allow = _allowsOverlay(doc),
      );
      if (!_disposed) _allowOverlay.value = allow;
      // Rolling back a first import deletes the file. An unreadable file,
      // unlike a confirmed absence, retains the last usable preferences.
      final decoded = document.missing
          ? const <String, Object?>{}
          : document.payload;
      if (decoded != null) {
        _updateChannel = UpdateChannel.stable;
        _allowSpeedWithEnhancement = false;
        _seriesTrackMemory = const [];
        _runtimePreferences = AppRuntimePreferences.fromJson(decoded['runtime']);
        _publishRuntimePreferences();
        try {
          final bounds = WindowRectBounds.fromJson(decoded['windowBounds']);
          _windowBounds = bounds.width >= kPipWindowMinLogicalWidth &&
                  bounds.height >= kPipWindowMinLogicalHeight
              ? bounds
              : null;
        } on FormatException {
          _windowBounds = null;
        }
        final updates = decoded['updates'];
        if (updates is Map && updates['channel'] == UpdateChannel.prerelease.name) {
          _updateChannel = UpdateChannel.prerelease;
        }
        final playback = decoded['playback'];
        _playbackPreferences = PlaybackPreferences.fromJson(playback);
        if (playback is Map<String, Object?>) {
          final allowSpeed = playback['allowSpeedWithEnhancement'];
          if (allowSpeed is bool) {
            _allowSpeedWithEnhancement = allowSpeed;
          }
        }
        final memory = decoded['seriesTrackMemory'];
        if (memory is List) {
          final byKey = <String, SeriesTrackMemoryEntry>{};
          for (final raw in memory) {
            final entry = SeriesTrackMemoryEntry.fromJson(raw);
            if (entry.seriesKey.isEmpty) continue;
            final previous = byKey[entry.seriesKey];
            if (previous == null ||
                previous.updatedAtEpochMs < entry.updatedAtEpochMs) {
              byKey[entry.seriesKey] = entry;
            }
          }
          final entries = byKey.values.indexed.toList()..sort((a, b) {
            final byTime = b.$2.updatedAtEpochMs.compareTo(a.$2.updatedAtEpochMs);
            return byTime == 0 ? a.$1.compareTo(b.$1) : byTime;
          });
          _seriesTrackMemory = List.unmodifiable(
            entries.take(_seriesTrackMemoryLimit).map((entry) => entry.$2),
          );
        }
      }
    } catch (_) {
      // Corrupted settings must never block player startup.
    }
  }

  Future<void> setAutoNextEpisode(bool value) => updatePlaybackPreferences(
    (current) => current.copyWith(autoPlayNextEpisode: value),
  );

  Future<void> setPlaybackPreferences(PlaybackPreferences value) =>
      updatePlaybackPreferences((_) => value);

  Future<void> updatePlaybackPreferences(
    PlaybackPreferences Function(PlaybackPreferences current) apply,
  ) async {
    if (persistToDisk) await load();
    _playbackPreferences = apply(_playbackPreferences);
    await _persist();
  }

  Future<void> rememberSeriesTracks(
    String seriesKey, {
    String? audioTrackHint,
    String? subtitleTrackHint,
  }) async {
    if (seriesKey.isEmpty) return;
    if (persistToDisk) await load();
    final previous = _seriesTrackMemory
        .where((entry) => entry.seriesKey == seriesKey)
        .firstOrNull;
    final entry = (previous ?? SeriesTrackMemoryEntry(
      seriesKey: seriesKey,
      updatedAtEpochMs: 0,
    )).copyWith(
      audioTrackHint: audioTrackHint,
      subtitleTrackHint: subtitleTrackHint,
      updatedAtEpochMs: DateTime.now().millisecondsSinceEpoch,
    );
    _seriesTrackMemory = List.unmodifiable([
      if (entry.audioTrackHint != null || entry.subtitleTrackHint != null) entry,
      ..._seriesTrackMemory
          .where((previous) => previous.seriesKey != seriesKey)
          .take(_seriesTrackMemoryLimit - 1),
    ]);
    await _persist();
  }

  Future<void> setAllowSpeedWithEnhancement(bool value) async {
    if (persistToDisk) await load();
    _allowSpeedWithEnhancement = value;
    await _persist();
  }

  Future<void> setAllowMultiInstance(bool value) =>
      _updateRuntimePreferences((current) => current.copyWith(allowMultiInstance: value));

  Future<void> setLowMemoryMode(bool value) =>
      _updateRuntimePreferences((current) => current.withLowMemoryMode(value));

  Future<void> setLowMemoryReduceMotion(bool value) => _updateRuntimePreferences(
    (current) => current.copyWith(lowMemoryReduceMotion: value),
  );

  Future<void> setAlternatePosters(bool value) async {
    if (persistToDisk) await load();
    _runtimePreferences = _runtimePreferences.copyWith(alternatePosters: value);
    _publishRuntimePreferences();
    // Keep an opt-out effective even when the disk is temporarily read-only.
    await _persist(reportFailure: true);
  }

  Future<void> setSkipStartupSplash(bool value) => _updateRuntimePreferences(
    (current) => current.copyWith(skipStartupSplash: value),
  );

  Future<void> _updateRuntimePreferences(
    AppRuntimePreferences Function(AppRuntimePreferences current) apply,
  ) async {
    if (persistToDisk) await load();
    _runtimePreferences = apply(_runtimePreferences);
    _publishRuntimePreferences();
    await _persist();
  }

  void _publishRuntimePreferences() {
    if (!_disposed) {
      _runtimePreferencesNotifier.value = _runtimePreferences;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _allowOverlay.dispose();
    _runtimePreferencesNotifier.dispose();
  }

  Future<void> setUpdateChannel(UpdateChannel value) =>
      _persist(updateChannel: value);

  Future<void> setWindowBounds(WindowRectBounds value) =>
      _persist(windowBounds: value);

  // Playback and update settings share one atomic file and one writer.
  Future<void> _persist({
    bool reportFailure = false,
    bool? overlay,
    void Function()? checkWrite,
    UpdateChannel? updateChannel,
    WindowRectBounds? windowBounds,
    DownloadSourcePreferences? downloadSource,
  }) async {
    void publish() {
      if (overlay != null && !_disposed) _allowOverlay.value = overlay;
      if (downloadSource == null) return;
      _runtimePreferences = _runtimePreferences.copyWith(downloadSource: downloadSource);
      _publishRuntimePreferences();
    }

    if (!persistToDisk) {
      checkWrite?.call();
      publish();
      if (updateChannel != null) _updateChannel = updateChannel;
      if (windowBounds != null) _windowBounds = windowBounds;
      return;
    }
    await load();
    checkWrite?.call();
    Future<void> writeSettings() async {
      if (windowBounds != null && windowBounds == _windowBounds) return;
      final channel = updateChannel ?? _updateChannel;
      final bounds = windowBounds ?? _windowBounds;
      await _writeSettings(channel, bounds, downloadSource, overlay, checkWrite);
      publish();
      _updateChannel = channel;
      _windowBounds = bounds;
    }
    final write = _lastWrite?.then((_) => writeSettings()) ?? writeSettings();
    final settled = _lastWrite = write.then<void>((_) {}, onError: (Object _) {});
    if (reportFailure || updateChannel != null || downloadSource != null) {
      await write;
    } else {
      await settled;
    }
  }

  Future<void> _writeSettings(
    UpdateChannel channel,
    WindowRectBounds? bounds,
    DownloadSourcePreferences? downloadSource,
    bool? overlay,
    void Function()? checkWrite,
  ) async {
    await _fileStore.write(<String, Object?>{
      'version': 1,
      'allowOverwolfOverlay': overlay ?? _allowOverlay.value,
      'runtime': _runtimePreferences.copyWith(downloadSource: downloadSource).toJson(),
      'playback': <String, Object?>{
        ..._playbackPreferences.toJson(),
        'autoNextEpisode': autoNextEpisode,
        'allowSpeedWithEnhancement': _allowSpeedWithEnhancement,
      },
      'seriesTrackMemory': [
        for (final entry in _seriesTrackMemory) entry.toJson(),
      ],
      'updates': <String, Object?>{'channel': channel.name},
      if (bounds != null) 'windowBounds': bounds.toJson(),
    }, checkWrite: checkWrite);
  }
}
