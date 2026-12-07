import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/versioned_file_store.dart';

/// Machine-local cache for the verified Plan B startup environment signature.
///
/// Stored exclusively in [VelaDataDir] (`vela_startup_env_cache.json`) via
/// [VersionedFileStore] (atomic write + corruption archive) and never exported
/// to `.vela-profile` roaming backups.
final class StartupEnvCacheStore {
  StartupEnvCacheStore({File? file, Directory? directory})
      : assert(file == null || directory == null),
        _file = file ??
            File(
              directory == null
                  ? VelaDataDir.current().child(fileName)
                  : p.join(directory.path, fileName),
            ) {
    _store = VersionedFileStore(
      fileName: fileName,
      schemaVersion: StartupEnvCacheRecord.currentSchemaVersion,
      file: _file,
    );
  }

  static const String fileName = 'vela_startup_env_cache.json';

  final File _file;
  late final VersionedFileStore _store;
  Future<void> _chain = Future<void>.value();

  Future<T> _serial<T>(Future<T> Function() operation) {
    final next = _chain.then((_) => operation());
    _chain = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  /// Reads and validates the cached startup record, returning `null` if missing,
  /// unreadable, or structurally invalid.
  Future<StartupEnvCacheRecord?> read() => _serial(() async {
        final decoded = await _store.read();
        if (decoded == null) {
          return null;
        }
        return StartupEnvCacheRecord.fromJson(decoded);
      });

  /// Atomically persists [record] to disk.
  Future<void> write(StartupEnvCacheRecord record) =>
      _serial(() => _store.write(record.toJson()));

  /// Invalidates and removes the local cache file (best-effort fail-closed).
  Future<void> clear() => _serial(() async {
        var deleted = false;
        try {
          if (await _file.exists()) {
            await _file.delete();
          }
          deleted = true;
        } on FileSystemException {
          deleted = false;
        }
        final tempFile = File('${_file.path}.tmp');
        try {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } on FileSystemException {
          // Ignore stale temp cleanup errors.
        }
        if (!deleted) {
          try {
            await _store.write(<String, Object?>{
              'schemaVersion': StartupEnvCacheRecord.currentSchemaVersion,
              'lastStatusName': 'cleared',
            });
          } on FileSystemException {
            // Best-effort invalidation.
          }
        }
      });
}
