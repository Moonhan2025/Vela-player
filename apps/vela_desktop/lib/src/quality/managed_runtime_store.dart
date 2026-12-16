import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import 'enhancement_runtime_inspector.dart';

/// Directory deletion seam for unit-testing Windows DLL file-lock (`FileSystemException`)
/// deferred cleanup behavior without needing an external locking process.
typedef DirectoryDeleteFn = Future<void> Function(Directory dir);

/// Isolated persistence & layout manager for `VelaDataDir/enhancement_runtime/`.
///
/// Mirrors [VelaEnhancementStore] guarantees:
/// - Atomic writes via `$indexPath.tmp` -> `rename`
/// - Serial write queue chaining concurrent `save` calls
/// - Corruption recovery falling back to [ManagedRuntimeIndex.empty]
/// - Orphan `.tmp` sweep on `load()`
/// - Deferred `pendingCleanupIds` sweep on `load()` for locked Windows DLL dirs
class ManagedRuntimeStore {
  ManagedRuntimeStore({
    String? rootDir,
    this.persistToDisk = true,
    this.writeBarrier,
    DirectoryDeleteFn? deleteDirectory,
  }) : _rootDir = rootDir ?? defaultRootDir(),
       _deleteDirectory = deleteDirectory ?? _defaultDeleteDirectory;

  String _rootDir;
  String get rootDir => _rootDir;
  final bool persistToDisk;
  final Future<void>? writeBarrier;
  final DirectoryDeleteFn _deleteDirectory;

  static String defaultRootDir() =>
      VelaDataDir.current().child('enhancement_runtime');

  String get indexPath => p.join(rootDir, 'managed_runtime.json');
  String get cacheDir => p.join(rootDir, 'cache');
  String get stagingRootDir => p.join(rootDir, 'staging');
  String get releasesRootDir => p.join(rootDir, 'releases');

  ManagedRuntimeIndex _index = ManagedRuntimeIndex.empty;
  Future<void>? _loadFuture;
  Future<void>? _pendingWrite;
  bool _loaded = false;
  bool _hasLocalWrite = false;

  ManagedRuntimeIndex get index => _index;
  bool get isLoaded => _loaded;

  /// Active release directory path when a release is active, else `null`.
  String? get activeReleasePath {
    final active = _index.activeRelease;
    if (active == null || !isSafeInstallId(active.installId)) {
      return null;
    }
    return releaseDirFor(active.installId);
  }

  /// Reads the current release's inventory without modifying the release.
  Future<EnhancementRuntimeInspection?> inspectActiveRelease() async {
    final path = activeReleasePath;
    if (path == null) return null;
    return inspectEnhancementRuntime(
      path,
      origin: EnhancementChainOrigin.managed,
      overlaySha256: _index.activeRelease?.componentSha256s[EnhancementComponentIds.overlay],
      rifeSha256: _index.activeRelease?.componentSha256s[EnhancementComponentIds.rife],
    );
  }

  String stagingDirFor(String installId) {
    if (!isSafeInstallId(installId)) {
      throw ArgumentError.value(installId, 'installId', 'Unsafe installId');
    }
    return p.join(stagingRootDir, installId);
  }

  String releaseDirFor(String installId) {
    if (!isSafeInstallId(installId)) {
      throw ArgumentError.value(installId, 'installId', 'Unsafe installId');
    }
    return p.join(releasesRootDir, installId);
  }

  static bool isSafeInstallId(String id) {
    final trimmed = id.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') {
      return false;
    }
    return !trimmed.contains('/') &&
        !trimmed.contains('\\') &&
        !trimmed.contains(':') &&
        !trimmed.contains('\x00');
  }

  Future<void> load() => _loadFuture ??= _loadFromDisk();

  Future<void> _loadFromDisk() async {
    if (persistToDisk) {
      _sweepOrphanedTempFile();
      final file = File(indexPath);
      try {
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          final parsed = ManagedRuntimeIndex.fromJson(decoded);
          if (!_hasLocalWrite) {
            _index = parsed;
          }
        }
      } catch (_) {
        if (!_hasLocalWrite) {
          _index = ManagedRuntimeIndex.empty;
        }
      }
      await _sweepStaleStagingDirs();
      await _sweepPendingCleanupIds();
    }
    _loaded = true;
  }

  void _sweepOrphanedTempFile() {
    if (_pendingWrite != null) {
      return;
    }
    try {
      final temp = File('$indexPath.tmp');
      if (temp.existsSync()) {
        temp.deleteSync();
      }
    } catch (_) {}
  }

  Future<void> _sweepStaleStagingDirs() async {
    final stagingRoot = Directory(stagingRootDir);
    try {
      if (!await stagingRoot.exists()) return;
      await for (final entity in stagingRoot.list(followLinks: false)) {
        try {
          if (entity is Directory) {
            await _deleteDirectory(entity);
          } else if (entity is File) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _sweepPendingCleanupIds() async {
    if (_index.pendingCleanupIds.isEmpty) {
      return;
    }
    final remaining = <String>[];
    final activeId = _index.activeInstallId.trim();
    for (final rawId in _index.pendingCleanupIds) {
      final id = rawId.trim();
      if (!isSafeInstallId(id) || id == activeId) {
        continue;
      }
      final dir = Directory(releaseDirFor(id));
      final deleted = await tryDeleteDirectory(dir);
      if (!deleted) {
        remaining.add(id);
      }
    }
    if (remaining.length != _index.pendingCleanupIds.length) {
      final prunedReleases = _index.releases
          .where(
            (r) => r.installId == activeId || remaining.contains(r.installId),
          )
          .toList(growable: false);
      await save(
        ManagedRuntimeIndex(
          schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
          activeInstallId: _index.activeInstallId,
          releases: prunedReleases,
          pendingCleanupIds: List<String>.unmodifiable(remaining),
        ),
      );
    }
  }

  Future<void> save(ManagedRuntimeIndex nextIndex) async {
    _hasLocalWrite = true;
    _index = nextIndex;
    if (!persistToDisk) return;
    await _persist(nextIndex);
  }

  /// Unlike best-effort housekeeping, activation must commit the new pointer
  /// on disk before the old runtime may be removed or used by a new reader.
  Future<void> publishActivation(ManagedRuntimeIndex nextIndex) async {
    if (persistToDisk) await _persist(nextIndex, requireCommit: true);
    _hasLocalWrite = true;
    _index = nextIndex;
  }

  Future<void> flush() async {
    final pending = _pendingWrite;
    if (pending != null) {
      await pending;
    }
  }

  /// Waits for any in-flight load/write to settle and rebinds this store to
  /// [nextRootDir], resetting in-memory index flags and reloading from disk.
  Future<void> rebindRootDir(String nextRootDir) async {
    final trimmed = nextRootDir.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(nextRootDir, 'nextRootDir', 'Must not be empty');
    }
    final pendingLoad = _loadFuture;
    if (pendingLoad != null) {
      await pendingLoad;
    }
    await flush();
    if (_rootDir == trimmed ||
        ManagedRuntimePathPolicy.isSameDirectory(_rootDir, trimmed)) {
      return;
    }
    _rootDir = trimmed;
    _index = ManagedRuntimeIndex.empty;
    _loaded = false;
    _loadFuture = null;
    _hasLocalWrite = false;
    await load();
  }

  /// Removes only Vela-managed files and subdirectories (`cache`, `staging`,
  /// `releases`, `managed_runtime.json`) inside [targetRootDir], leaving any
  /// parent directory or unrelated sibling files untouched.
  Future<List<String>> cleanManagedContentsAt(String targetRootDir) async {
    final trimmed = targetRootDir.trim();
    if (trimmed.isEmpty) {
      return const <String>[];
    }
    final targetStore = ManagedRuntimeStore(
      rootDir: trimmed,
      persistToDisk: persistToDisk,
      deleteDirectory: _deleteDirectory,
    );
    await targetStore.clearCacheDirectory();
    final lockedIds = await targetStore.deleteAllReleasesAndStaging();
    for (final subDirPath in <String>[
      targetStore.cacheDir,
      targetStore.stagingRootDir,
      if (lockedIds.isEmpty) targetStore.releasesRootDir,
    ]) {
      await _deleteDirIfEmpty(Directory(subDirPath));
    }
    if (lockedIds.isEmpty) {
      await _deleteFileQuietly(File(targetStore.indexPath));
      await _deleteFileQuietly(File('${targetStore.indexPath}.tmp'));
      await _deleteDirIfEmpty(Directory(trimmed));
    } else if (persistToDisk) {
      await targetStore.save(
        ManagedRuntimeIndex(
          schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
          activeInstallId: '',
          releases: const <ManagedRuntimeReleaseRecord>[],
          pendingCleanupIds: lockedIds,
        ),
      );
      await targetStore.flush();
    }
    return lockedIds;
  }

  Future<void> _deleteDirIfEmpty(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      if (await dir.list(followLinks: false).isEmpty) {
        await _deleteDirectory(dir);
      }
    } catch (_) {}
  }

  static Future<void> _deleteFileQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// Sums the total file bytes inside the currently active release directory
  /// (used as `baseReleaseCopyBytes` for incremental RIFE add-on pre-flight).
  Future<int> computeActiveReleaseBytes() async {
    final path = activeReleasePath;
    if (path == null) return 0;
    return computeDirectoryBytes(Directory(path));
  }

  static Future<int> computeDirectoryBytes(Directory dir) async {
    try {
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Attempts to delete [dir]. Returns `true` if removed or absent, `false` on
  /// [FileSystemException] (e.g. locked Windows DLL).
  Future<bool> tryDeleteDirectory(Directory dir) async {
    try {
      if (!await dir.exists()) {
        return true;
      }
      await _deleteDirectory(dir);
      return true;
    } on FileSystemException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Deletes all release directories other than [keepInstallId]. Returns the
  /// sorted list of release IDs that could not be deleted (to be recorded in
  /// `pendingCleanupIds`).
  Future<List<String>> sweepSupersededReleases({
    required String keepInstallId,
    Iterable<String> existingPendingIds = const <String>[],
  }) async {
    final locked = <String>{...existingPendingIds}..remove(keepInstallId);
    final releasesRoot = Directory(releasesRootDir);
    if (await releasesRoot.exists()) {
      await for (final entity in releasesRoot.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final id = p.basename(entity.path);
        if (id == keepInstallId || !isSafeInstallId(id)) {
          continue;
        }
        final deleted = await tryDeleteDirectory(entity);
        if (deleted) {
          locked.remove(id);
        } else {
          locked.add(id);
        }
      }
    }
    final result = locked.toList()..sort();
    return List<String>.unmodifiable(result);
  }

  /// Deletes all staging directories and all release directories (used on
  /// uninstall). Returns any release IDs locked by Windows DLL mappings.
  Future<List<String>> deleteAllReleasesAndStaging() async {
    await _sweepStaleStagingDirs();
    return sweepSupersededReleases(
      keepInstallId: '',
      existingPendingIds: _index.pendingCleanupIds,
    );
  }

  /// Removes all cached `.part`, `.7z`, and `.meta.json` files inside [cacheDir].
  Future<void> clearCacheDirectory() async {
    final dir = Directory(cacheDir);
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        try {
          if (entity is File) {
            await entity.delete();
          } else if (entity is Directory) {
            await _deleteDirectory(entity);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _persist(
    ManagedRuntimeIndex index, {
    bool requireCommit = false,
  }) async {
    final previous = _pendingWrite;
    final next = (previous ?? Future<void>.value()).then(
      (_) => _writeOnce(index, requireCommit: requireCommit),
    );
    _pendingWrite = next;
    await next.whenComplete(() {
      if (identical(_pendingWrite, next)) _pendingWrite = null;
    });
  }

  Future<void> _writeOnce(
    ManagedRuntimeIndex index, {
    required bool requireCommit,
  }) async {
    try {
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      final file = File(indexPath);
      await file.parent.create(recursive: true);
      final payload =
          const JsonEncoder.withIndent('  ').convert(index.toJson());
      final temp = File('$indexPath.tmp');
      if (await FileSystemEntity.isLink(temp.path)) {
        throw const FileSystemException('Unexpected runtime index link');
      }
      await temp.writeAsString(payload, flush: true);
      await temp.rename(indexPath);
    } catch (_) {
      if (requireCommit) rethrow;
      // Non-fatal housekeeping failure; the active release has not changed.
    }
  }

  static Future<void> _defaultDeleteDirectory(Directory dir) =>
      dir.delete(recursive: true);
}
