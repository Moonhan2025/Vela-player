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
  Future<void>? _pendingWrite;
  bool _loaded = false;

  /// True once [save] updated the in-memory snapshot. A load that started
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
    _hasLocalWrite = true;
    _preferences = preferences;
    if (!persistToDisk) return;
    await _persist();
  }

  /// Awaits any queued write (test / shutdown helper).
  Future<void> flush() async {
    final pending = _pendingWrite;
    if (pending != null) {
      await pending;
    }
  }

  Future<void> _persist() async {
    final previous = _pendingWrite;
    final next = (previous ?? Future<void>.value()).then((_) => _writeOnce());
    _pendingWrite = next;
    await next.whenComplete(() {
      if (identical(_pendingWrite, next)) _pendingWrite = null;
    });
  }

  Future<void> _writeOnce() async {
    try {
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      final file = File(filePath);
      await file.parent.create(recursive: true);
      final payload = const JsonEncoder.withIndent('  ').convert(
        _preferences.toJson(),
      );
      final temp = File('$filePath.tmp');
      await temp.writeAsString(payload);
      await temp.rename(filePath);
    } catch (_) {
      // Non-fatal persistence failure: preferences stay valid in memory for
      // this session and the next save retries.
    }
  }
}
