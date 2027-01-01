import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

/// Isolated persistence for `vela_enhancement.json`.
///
/// The document lives next to the other machine-local state files under
/// `%LOCALAPPDATA%\Vela` and records only enhancement preferences (enabled
/// flag, preset, runtime source, proxy override and semantic slot bindings).
///
/// Design constraints (M5a):
/// - Atomic writes: serialize to a sibling `$filePath.tmp` first, then rename
///   over the real document, so a crash mid-write can never leave a truncated
///   JSON document behind.
/// - Serial write queue: concurrent `save` calls are chained, mirroring
///   `DiskDanmakuBindingStore`, so a fast sequence of preset changes can not
///   interleave two half-written documents.
/// - Corruption recovery: an unreadable or malformed document falls back to
///   [EnhancementPreferences.defaults] and never blocks startup. The corrupt
///   file is left untouched until the next successful save.
/// - Orphan sweep: a `$filePath.tmp` left by a killed process is removed on
///   load (unless a write is genuinely in flight).
/// - Strict isolation: this store only ever touches [filePath] and its `.tmp`
///   sibling. It never writes the install directory and never rewrites
///   `vela_runtime.json` (asserted by tests).
class VelaEnhancementStore {
  VelaEnhancementStore({
    String? filePath,
    this.persistToDisk = true,
    this.writeBarrier,
  }) : filePath = filePath ?? defaultFilePath();

  /// Absolute path of the enhancement preferences document.
  final String filePath;

  /// `false` keeps the store purely in memory (tests / headless wiring).
  final bool persistToDisk;

  /// Test seam only: awaited before the temp-file write, letting a unit test
  /// prove that the load-time temp sweep never deletes a live `.tmp`.
  final Future<void>? writeBarrier;

  static const int schemaVersion = EnhancementPreferences.schemaVersion;

  static String defaultFilePath() =>
      VelaDataDir.current().child('vela_enhancement.json');

  EnhancementPreferences _preferences = EnhancementPreferences.defaults;
  Future<void>? _loadFuture;
  Future<String?>? _pendingWrite;
  int _optimisticRevision = 0;
  bool _loaded = false;

  /// True once a local write updated the in-memory snapshot. A load that started
  /// earlier (cold start racing the first user action) must not overwrite the
  /// newer value with the stale on-disk document.
  bool _hasLocalWrite = false;

  /// Last known preferences (defaults until [load] completes).
  EnhancementPreferences get preferences => _preferences;

  bool get isLoaded => _loaded;

  /// Loads the persisted preferences exactly once. Repeated calls share the
  /// same future; a corrupt document never throws.
  Future<void> load() => _loadFuture ??= _loadFromDisk();

  Future<void> reload() async {
    await _loadFuture;
    await flush();
    _hasLocalWrite = false;
    await (_loadFuture = _loadFromDisk());
  }

  /// Starts the one-shot disk read without blocking the caller.
  void warmUp() {
    if (_loadFuture == null) {
      unawaited(_loadFuture = _loadFromDisk());
    }
  }

  Future<void> _loadFromDisk() async {
    if (persistToDisk) {
      _sweepOrphanedTempFile();
      final file = File(filePath);
      try {
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          final parsed = EnhancementPreferences.fromJson(decoded);
          if (parsed != null && !_hasLocalWrite) {
            _preferences = parsed;
          }
        }
      } catch (_) {
        // Corrupt JSON / unreadable file: fall back to defaults unless a
        // local save already produced a newer snapshot. The bad file is
        // deliberately not deleted so the user can inspect it.
        if (!_hasLocalWrite) {
          _preferences = EnhancementPreferences.defaults;
        }
      }
    }
    _loaded = true;
  }

  /// Removes `$filePath.tmp` left behind by a process that died between the
  /// temp write and the rename.
  ///
  /// A write already in flight owns the temp file, so the sweep bails out
  /// while [_pendingWrite] is non-null. Failures are swallowed: a stuck temp
  /// file must never prevent startup.
  void _sweepOrphanedTempFile() {
    if (_pendingWrite != null) {
      return;
    }
    try {
      final temp = File('$filePath.tmp');
      if (temp.existsSync()) {
        temp.deleteSync();
      }
    } catch (_) {
      // Best-effort cleanup only.
    }
  }

  /// Persists [preferences] (memory update first, then the serialized write).
  Future<void> save(EnhancementPreferences preferences) async {
    _optimisticRevision++;
    _publish(preferences);
    if (persistToDisk) await _persist(preferences);
  }

  /// Manual edits must be confirmed before exposing the new slots or quota.
  /// An intervening optimistic save owns memory even if its disk write fails.
  Future<void> saveWorkshop(EnhancementPreferences preferences) async {
    if (!persistToDisk) {
      _publish(preferences);
      return;
    }
    final failure = await _persist(preferences, revision: _optimisticRevision);
    if (failure != null) {
      throw StateError('画质方案未保存，请重试 ($failure slots=${preferences.customSlots.length})');
    }
  }

  void _publish(EnhancementPreferences preferences) {
    _hasLocalWrite = true;
    _preferences = preferences;
  }

  /// Awaits any queued write (test / shutdown helper).
  Future<void> flush() async {
    final pending = _pendingWrite;
    if (pending != null) {
      await pending;
    }
  }

  Future<String?> _persist(EnhancementPreferences snapshot, {int? revision}) {
    final previous = _pendingWrite;
    final next = (previous ?? Future<String?>.value()).then(
      (_) => _writeOnce(snapshot, revision),
    );
    _pendingWrite = next;
    return next.whenComplete(() {
      if (identical(_pendingWrite, next)) _pendingWrite = null;
    });
  }

  // The queue returns a path-free failure to this write's owner only.
  Future<String?> _writeOnce(EnhancementPreferences snapshot, int? revision) async {
    var stage = 'barrier';
    try {
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      stage = 'directory';
      final file = File(filePath);
      await file.parent.create(recursive: true);
      stage = 'encode';
      final payload = const JsonEncoder.withIndent('  ').convert(
        snapshot.toJson(),
      );
      final temp = File('$filePath.tmp');
      stage = 'temporary';
      await temp.writeAsString(payload);
      stage = 'replace';
      if (revision == null) {
        await temp.rename(filePath);
      } else {
        // Commit the same-directory rename and snapshot in one event turn.
        if (revision != _optimisticRevision) return 'superseded';
        try {
          temp.renameSync(filePath);
        } on FileSystemException catch (error) {
          // Match VersionedFileStore's Windows sharing policy. A synchronous
          // commit keeps the revision check and replacement inseparable.
          if (!Platform.isWindows ||
              !const {5, 32, 33}.contains(error.osError?.errorCode)) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 35));
          if (revision != _optimisticRevision) return 'superseded';
          temp.renameSync(filePath);
        }
        _publish(snapshot);
      }
      return null;
    } on FileSystemException catch (error) {
      return '$stage os=${error.osError?.errorCode}';
    } catch (_) {
      return stage;
    }
  }
}
