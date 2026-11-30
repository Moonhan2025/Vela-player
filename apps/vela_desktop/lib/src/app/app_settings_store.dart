import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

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

  /// Whether reaching the end of an episode should count down into the next
  /// same-folder episode.
  bool get autoNextEpisode => _autoNextEpisode;

  /// Whether playback speed above 1.0x stays unlocked while an AnimeJaNai
  /// enhancement slot (any slot != 0) is active. Defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  static String defaultStateFilePath() {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      return p.join(localAppData, 'Vela', 'vela_settings.json');
    }
    return p.join(Directory.systemTemp.path, 'Vela', 'vela_settings.json');
  }

  Future<void> load() async {
    if (!persistToDisk) return;
    final file = File(_stateFilePath);
    if (!await file.exists()) return;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, Object?>) {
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
    _autoNextEpisode = value;
    await _persist();
  }

  Future<void> setAllowSpeedWithEnhancement(bool value) async {
    _allowSpeedWithEnhancement = value;
    await _persist();
  }

  /// Rewrites the whole settings map; every persisted key MUST be included
  /// here or it would be silently dropped on the next write.
  Future<void> _persist() async {
    if (!persistToDisk) return;
    try {
      final file = File(_stateFilePath);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(<String, Object?>{
          'version': 1,
          'playback': <String, Object?>{
            'autoNextEpisode': _autoNextEpisode,
            'allowSpeedWithEnhancement': _allowSpeedWithEnhancement,
          },
        }),
      );
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }
}
