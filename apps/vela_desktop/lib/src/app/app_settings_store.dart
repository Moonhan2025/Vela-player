import 'dart:convert';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

/// Minimal machine-local preference store for playback UI switches.
///
/// Watch progress and recent history stay in `LocalWatchHistoryStore`
/// (`%LOCALAPPDATA%\Vela\vela_state.json`); this store only owns lightweight
/// app preferences in a separate `vela_settings.json` so the history schema
/// never grows playback-UI flags.
class AppSettingsStore {
  AppSettingsStore({String? stateFilePath, this.persistToDisk = true})
    : _stateFilePath = stateFilePath ?? defaultStateFilePath();

  final String _stateFilePath;
  final bool persistToDisk;

  bool _autoNextEpisode = true;
  bool _allowSpeedWithEnhancement = false;
  UpdateChannel _updateChannel = UpdateChannel.stable;
  WindowRectBounds? _windowBounds;
  Future<void>? _loadFuture;
  Future<void>? _lastWrite;

  UpdateChannel get updateChannel => _updateChannel;
  WindowRectBounds? get windowBounds => _windowBounds;

  /// Whether reaching the end of an episode should count down into the next
  /// same-folder episode.
  bool get autoNextEpisode => _autoNextEpisode;

  /// Whether playback speed above 1.0x stays unlocked while an AnimeJaNai
  /// enhancement slot (any slot != 0) is active. Defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  static String defaultStateFilePath() {
    return VelaDataDir.current().child('vela_settings.json');
  }

  Future<void> load() async {
    if (persistToDisk) await (_loadFuture ??= _load());
  }

  Future<void> _load() async {
    final file = File(_stateFilePath);
    try {
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, Object?>) {
        try {
          final bounds = WindowRectBounds.fromJson(decoded['windowBounds']);
          _windowBounds = bounds.width >= 900 && bounds.height >= 600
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
        if (playback is Map<String, Object?>) {
          final value = playback['autoNextEpisode'];
          if (value is bool) {
            _autoNextEpisode = value;
          }
          final allowSpeed = playback['allowSpeedWithEnhancement'];
          if (allowSpeed is bool) {
            _allowSpeedWithEnhancement = allowSpeed;
          }
        }
      }
    } catch (_) {
      // Corrupted settings must never block player startup.
    }
  }

  Future<void> setAutoNextEpisode(bool value) async {
    if (persistToDisk) await load();
    _autoNextEpisode = value;
    await _persist();
  }

  Future<void> setAllowSpeedWithEnhancement(bool value) async {
    if (persistToDisk) await load();
    _allowSpeedWithEnhancement = value;
    await _persist();
  }

  Future<void> setUpdateChannel(UpdateChannel value) =>
      _persist(updateChannel: value);

  Future<void> setWindowBounds(WindowRectBounds value) =>
      _persist(windowBounds: value);

  // Playback and update settings share one atomic file and one writer.
  Future<void> _persist({
    UpdateChannel? updateChannel,
    WindowRectBounds? windowBounds,
  }) async {
    if (!persistToDisk) {
      if (updateChannel != null) _updateChannel = updateChannel;
      if (windowBounds != null) _windowBounds = windowBounds;
      return;
    }
    await load();
    Future<void> writeSettings() async {
      if (windowBounds != null && windowBounds == _windowBounds) return;
      final channel = updateChannel ?? _updateChannel;
      final bounds = windowBounds ?? _windowBounds;
      await _writeSettings(channel, bounds);
      _updateChannel = channel;
      _windowBounds = bounds;
    }
    final write = _lastWrite?.then((_) => writeSettings()) ?? writeSettings();
    final settled = _lastWrite = write.then<void>((_) {}, onError: (Object _) {});
    if (updateChannel != null) {
      await write;
    } else {
      await settled;
    }
  }

  Future<void> _writeSettings(
    UpdateChannel channel,
    WindowRectBounds? bounds,
  ) async {
    final file = File(_stateFilePath);
    final temp = File('${file.path}.tmp');
    await file.parent.create(recursive: true);
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(<String, Object?>{
        'version': 1,
        'playback': <String, Object?>{
          'autoNextEpisode': _autoNextEpisode,
          'allowSpeedWithEnhancement': _allowSpeedWithEnhancement,
        },
        'updates': <String, Object?>{'channel': channel.name},
        if (bounds != null) 'windowBounds': bounds.toJson(),
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }
}
