import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'sqlite_database_isolate.dart';
import 'vela_sqlite_schema.dart';

final class LibraryLockBusy implements Exception {}

enum LibraryFailureKind {
  busyLocked, permissionOrIo, unsupportedSchema, corruptDatabase, unknown,
}

LibraryFailureKind classifyLibraryFailure(Object error) => switch (error) {
  LibraryLockBusy() => LibraryFailureKind.busyLocked,
  UnsupportedLibrarySchema() => LibraryFailureKind.unsupportedSchema,
  LibraryCheckFailed() => LibraryFailureKind.corruptDatabase,
  FileSystemException() => LibraryFailureKind.permissionOrIo,
  LibrarySqliteFailure(:final resultCode) => switch (resultCode & 255) {
    5 || 6 => LibraryFailureKind.busyLocked,
    3 || 8 || 10 || 13 || 14 || 23 => LibraryFailureKind.permissionOrIo,
    11 || 26 => LibraryFailureKind.corruptDatabase,
    _ => LibraryFailureKind.unknown,
  },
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
