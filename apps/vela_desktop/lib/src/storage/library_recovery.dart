import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'sqlite_database_isolate.dart';
import 'vela_sqlite_schema.dart';

final class LibraryLockBusy implements Exception {}

final class LibrarySnapshotRestoreError implements Exception {
  const LibrarySnapshotRestoreError(this.stage, {this.resultCode});
  final String stage;
  final int? resultCode;

  @override
  String toString() => 'LibrarySnapshotRestoreError($stage, $resultCode)';
}

enum LibraryFailureKind {
  busyLocked,
  permissionOrIo,
  unsupportedSchema,
  corruptDatabase,
  recoveryRequired,
  migrationFailed,
  unknown,
}

LibraryFailureKind _classifyResultCode(int resultCode) => switch (resultCode & 255) {
  5 || 6 => LibraryFailureKind.busyLocked,
  3 || 8 || 10 || 13 || 14 || 23 => LibraryFailureKind.permissionOrIo,
  11 || 26 => LibraryFailureKind.corruptDatabase,
  _ => LibraryFailureKind.unknown,
};

LibraryFailureKind classifyLibraryFailure(Object error) => switch (error) {
  LibraryLockBusy() => LibraryFailureKind.busyLocked,
  UnsupportedLibrarySchema() => LibraryFailureKind.unsupportedSchema,
  LibraryCheckFailed() => LibraryFailureKind.corruptDatabase,
  LibraryMigrationDeferred() => LibraryFailureKind.recoveryRequired,
  LibraryMigrationRace() => LibraryFailureKind.migrationFailed,
  LibrarySnapshotFailure(:final resultCode) => switch (resultCode & 255) {
    5 || 6 => LibraryFailureKind.busyLocked,
    3 || 8 || 10 || 13 || 14 || 23 => LibraryFailureKind.permissionOrIo,
    _ => LibraryFailureKind.migrationFailed,
  },
  LibraryMigrationFault(:final resultCode) => switch (resultCode & 255) {
    5 || 6 => LibraryFailureKind.busyLocked,
    3 || 8 || 10 || 13 || 14 || 23 => LibraryFailureKind.permissionOrIo,
    _ => LibraryFailureKind.migrationFailed,
  },
  FileSystemException() => LibraryFailureKind.permissionOrIo,
  LibrarySqliteFailure(:final resultCode) => _classifyResultCode(resultCode),
  _ => LibraryFailureKind.unknown,
};

/// Keep the lock inode in place. Closing the handle releases ownership even
/// on a failed migration or process exit.
Future<T> withLibraryLock<T>(File lock, Future<T> Function() action, {
  Duration? waitLimit,
}) async {
  await lock.parent.create(recursive: true);
  final handle = await lock.open(mode: FileMode.append);
  try {
    if (waitLimit == null) {
      await handle.lock(FileLock.blockingExclusive);
    } else {
      // Timing out a blocking lock Future would leave a live waiter that
      // could start migration long after the shell had switched to memory.
      final timer = Stopwatch()..start();
      while (true) {
        try {
          await handle.lock(FileLock.exclusive);
          break;
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode != (Platform.isWindows ? 33 : 11)) rethrow;
          if (timer.elapsed >= waitLimit) throw LibraryLockBusy();
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
    }
    return await action();
  } finally {
    await handle.close();
  }
}

typedef LibraryRecoveryReport = ({
  LibraryFailureKind kind,
  int? resultCode,
  List<String> backups,
});

/// Called only after the worker has exited. Move the main file last so a
/// failed sidecar move never leaves an empty path for a new database.
Future<LibraryRecoveryReport> quarantineLibrary(
  String path, Object error, List<int>? originalShm,
) async {
  if (classifyLibraryFailure(error) != LibraryFailureKind.corruptDatabase) {
    throw error;
  }
  final suffix = DateTime.now().microsecondsSinceEpoch;
  final base = '$path.corrupt.$suffix';
  final moved = <String>[];
  for (final ext in ['-wal', '-shm', '-journal', '']) {
    final source = File('$path$ext');
    if (ext.isNotEmpty && !await source.exists()) continue;
    final dest = File('$base$ext');
    await dest.create(exclusive: true);
    await source.rename(dest.path);
    if (ext == '-shm' && originalShm != null) {
      await dest.writeAsBytes(originalShm, flush: true);
    }
    moved.add(p.basename(dest.path));
  }
  final report = (
    kind: LibraryFailureKind.corruptDatabase,
    resultCode: error is LibrarySqliteFailure ? error.resultCode : null,
    backups: List<String>.unmodifiable(moved),
  );
  final log = await File('$base.json').create(exclusive: true);
  await log.writeAsString(jsonEncode({
    'kind': report.kind.name,
    'resultCode': report.resultCode,
    'backups': moved,
    'timestampUs': suffix,
  }), flush: true);
  return report;
}

/// Restores a validated pre-v4 snapshot over [databasePath]. Replaced files
/// are kept as `.pre-restore-*` evidence instead of being deleted.
Future<int> restoreLibraryMigrationSnapshot({
  required String databasePath,
  required String snapshotPath,
}) async {
  if (!p.isAbsolute(databasePath) || !p.isAbsolute(snapshotPath)) {
    throw const LibrarySnapshotRestoreError('path');
  }
  final snapshot = File(snapshotPath);
  if (!await snapshot.exists()) {
    throw const LibrarySnapshotRestoreError('snapshot_missing');
  }
  final version = _validateSnapshotFile(snapshotPath);
  return withLibraryLock(File('$databasePath.restore.lock'), () async {
    final database = File(databasePath);
    await database.parent.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final staged = File('$databasePath.restore-$stamp.tmp');
    try {
      await snapshot.copy(staged.path);
      final stagedVersion = _validateSnapshotFile(staged.path);
      if (stagedVersion != version) {
        throw const LibrarySnapshotRestoreError('copy_version');
      }
      final moved = <(File, File)>[];
      try {
        for (final suffix in const ['', '-wal', '-shm', '-journal']) {
          final current = File('$databasePath$suffix');
          if (!await current.exists()) continue;
          final backup = File('$databasePath.pre-restore-$stamp$suffix');
          await current.rename(backup.path);
          moved.add((backup, current));
        }
        await staged.rename(database.path);
      } catch (_) {
        try {
          if (await staged.exists()) await staged.delete();
        } catch (_) {}
        for (final (backup, original) in moved.reversed) {
          try {
            if (await original.exists()) await original.delete();
          } catch (_) {}
          try {
            await backup.rename(original.path);
          } catch (_) {}
        }
        rethrow;
      }
      return version;
    } on FileSystemException catch (error) {
      throw LibrarySnapshotRestoreError('io', resultCode: error.osError?.errorCode);
    } catch (error) {
      if (error is LibrarySnapshotRestoreError) rethrow;
      throw const LibrarySnapshotRestoreError('restore');
    } finally {
      try {
        if (await staged.exists()) await staged.delete();
      } catch (_) {}
    }
  });
}

int _validateSnapshotFile(String path) {
  Database? db;
  try {
    db = sqlite3.open(path, mode: OpenMode.readOnly);
    final check = db.select('PRAGMA quick_check(1)');
    if (check.length != 1 || check.single.values.single != 'ok') {
      throw const LibrarySnapshotRestoreError('quick_check');
    }
    final version = db.select('PRAGMA user_version').single.values.single as int;
    if (version < 0 || version >= currentLibrarySchemaVersion) {
      throw const LibrarySnapshotRestoreError('unsupported_version');
    }
    for (final row in db.select(
      "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    )) {
      final table = (row['name'] as String).replaceAll('"', '""');
      db.select('SELECT * FROM "$table" LIMIT 1');
    }
    return version;
  } on SqliteException catch (error) {
    throw LibrarySnapshotRestoreError('invalid_snapshot', resultCode: error.resultCode);
  } finally {
    db?.close();
  }
}
