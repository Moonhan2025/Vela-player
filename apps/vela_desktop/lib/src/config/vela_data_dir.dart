import 'dart:io';

import 'package:path/path.dart' as p;

/// Single source of truth for Vela's machine-local data root.
///
/// v0.7.0 resolved this root in four independent places (`vela_state.json`,
/// `vela_danmaku_bindings.json`, `user-danmaku/` and `vela_settings.json`) and
/// each copy fell back to `Directory.systemTemp\Vela` whenever `LOCALAPPDATA`
/// was missing or empty. Sessions started by an automation launcher without
/// `LOCALAPPDATA` therefore wrote bindings, progress and self-sent danmaku into
/// `%TEMP%\Vela` while normal launches kept using `%LOCALAPPDATA%\Vela`,
/// splitting one machine's state across two roots.
///
/// Resolution order (first non-empty wins):
/// 1. `%LOCALAPPDATA%\Vela`
/// 2. `%USERPROFILE%\AppData\Local\Vela`
/// 3. `%TEMP%\Vela` (last resort, only when both are absent)
///
/// A normal desktop launch still resolves to the exact v0.7.0 layout
/// (`%LOCALAPPDATA%\Vela`); this class never creates, migrates or deletes
/// anything by itself.
class VelaDataDir {
  const VelaDataDir._(this.rootPath, this.displayPath);

  /// Leaf folder name shared by all application data files/folders.
  static const String appFolderName = 'Vela';

  /// Redacted diagnostics labels; they never contain a user name or a
  /// drive-letter path.
  static const String localAppDataDisplay = r'%LOCALAPPDATA%\Vela';
  static const String userProfileDisplay = r'%USERPROFILE%\AppData\Local\Vela';
  static const String tempDisplay = r'%TEMP%\Vela';

  /// Actual path of the `Vela` data root.
  final String rootPath;

  /// Redacted `%VAR%\...` form of [rootPath] for diagnostics summaries and
  /// the realtime diagnostics drawer.
  final String displayPath;

  /// Resolves [environment] purely (unit-test entry point).
  ///
  /// Empty or whitespace-only values count as absent. Trailing separators are
  /// dropped before joining so the result never contains a double separator.
  static VelaDataDir resolve(Map<String, String> environment) {
    final localAppData = _nonEmpty(environment['LOCALAPPDATA']);
    if (localAppData != null) {
      return VelaDataDir._(
        p.join(_stripTrailingSeparators(localAppData), appFolderName),
        localAppDataDisplay,
      );
    }
    final userProfile = _nonEmpty(environment['USERPROFILE']);
    if (userProfile != null) {
      return VelaDataDir._(
        p.join(
          _stripTrailingSeparators(userProfile),
          'AppData',
          'Local',
          appFolderName,
        ),
        userProfileDisplay,
      );
    }
    return VelaDataDir._(
      p.join(Directory.systemTemp.path, appFolderName),
      tempDisplay,
    );
  }

  /// Production entry point; resolves from [Platform.environment].
  static VelaDataDir current() => resolve(Platform.environment);

  /// Joins a file or folder [name] directly under [rootPath].
  String child(String name) => p.join(rootPath, name);

  static String? _nonEmpty(String? raw) {
    if (raw == null) {
      return null;
    }
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static String _stripTrailingSeparators(String path) {
    var value = path;
    while (value.length > 1 &&
        (value.endsWith('\\') || value.endsWith('/'))) {
      value = value.substring(0, value.length - 1);
    }
    // `C:` alone is drive-relative; keep the root separator so joining cannot
    // silently move the resolved location onto the process working directory.
    if (value.length == 2 && value.endsWith(':')) {
      return '$value${p.separator}';
    }
    return value;
  }
}