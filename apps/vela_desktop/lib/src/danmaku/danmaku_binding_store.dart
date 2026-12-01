import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

/// Disk-backed [DanmakuBindingCacheStore] for `(MediaIdentity, episodeKey)`
/// episode bindings.
///
/// Deliberately owns its own file
/// (`%LOCALAPPDATA%\Vela\vela_danmaku_bindings.json`) instead of sharing
/// `vela_state.json`: watch history is rewritten on every progress tick, while
/// bindings change once per episode resolution, so sharing one document would
/// couple two unrelated write cadences and risk one schema clobbering the
/// other.
///
/// LRU eviction is delegated to [InMemoryDanmakuBindingCacheStore] so the
/// on-disk file can never grow past `maxEntries` records. Corrupt or partially
/// valid documents are tolerated: an unreadable file keeps whatever bindings
/// were written while the load was in flight (it never wipes the cache) and
/// individually malformed or expired records are dropped rather than failing
/// the load.
class DiskDanmakuBindingStore implements DanmakuBindingCacheStore {
  DiskDanmakuBindingStore({
    String? filePath,
    this.persistToDisk = true,
    int maxEntries = 256,
    this.writeBarrier,
  })  : _filePath = filePath ?? defaultFilePath(),
        _memory = InMemoryDanmakuBindingCacheStore(maxEntries: maxEntries);

  final String _filePath;
  final bool persistToDisk;
  final InMemoryDanmakuBindingCacheStore _memory;

  /// Test seam only: when non-null, [_writeOnce] awaits it before touching the
  /// filesystem. It lets a unit test hold a write at the temp-file step and
  /// prove that the load-time sweep never deletes a live `$filePath.tmp`.
  /// Production code always leaves this `null`.
  final Future<void>? writeBarrier;
  Future<void>? _loadFuture;
  Future<void>? _pendingWrite;
  bool _loaded = false;

  /// Path of the JSON document backing this store.
  String get filePath => _filePath;

  /// Number of currently cached bindings.
  int get length => _memory.length;

  /// Whether the one-shot disk read has completed.
  bool get isLoaded => _loaded;

  static const int schemaVersion = 1;

  static String defaultFilePath() {
    return VelaDataDir.current().child('vela_danmaku_bindings.json');
  }

  /// Loads the persisted document once. Safe to call repeatedly and safe to
  /// await from the controller before the first auto-load.
  Future<void> load() => _loadFuture ??= _loadFromDisk();

  /// Starts the one-shot disk read without blocking the caller, so a cold
  /// start never waits on disk before showing local danmaku.
  void warmUp() {
    if (_loadFuture == null) {
      unawaited(_loadFuture = _loadFromDisk());
    }
  }

  Future<void> _loadFromDisk() async {
    if (persistToDisk) {
      _sweepOrphanedTempFile();
      // A `put` issued during a cold start lives only in memory until the
      // import below runs. Snapshot those bindings before the read so the
      // corrupt-document path can restore them instead of dropping them.
      final inFlightWrites = _memory.exportAll();
      final file = File(_filePath);
      try {
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map<Object?, Object?>) {
            final rawBindings = decoded['bindings'];
            if (rawBindings is List<Object?>) {
              final parsed = <DanmakuEpisodeBinding>[];
              final now = DateTime.now();
              for (final raw in rawBindings) {
                final binding = DanmakuEpisodeBinding.fromJson(raw);
                if (binding == null) continue;
                if (binding.isExpired(now)) continue;
                parsed.add(binding);
              }
              // A `put` can land while this read is in flight. Snapshot the
              // in-memory bindings first and replay them after the import so
              // the disk snapshot can never clobber a cold-start write.
              final currentWrites = _memory.exportAll();
              _memory.importAll(<DanmakuEpisodeBinding>[
                ...parsed,
                ...currentWrites,
              ]);
            }
          }
        }
      } catch (_) {
        // A corrupt bindings document must never block danmaku auto-load, but
        // it must not wipe the cache either: bindings written since `warmUp()`
        // exist only in memory, and `importAll` (the sole map replacement) is
        // never reached on this path. Re-import the union of the pre-read
        // snapshot and the entries that landed during the read, so a
        // concurrent `put` survives whether it raced ahead of or behind the
        // snapshot.
        _memory.importAll(<DanmakuEpisodeBinding>[
          ...inFlightWrites,
          ..._memory.exportAll(),
        ]);
      }
    }
    _loaded = true;
  }

  /// Removes `$_filePath.tmp` left behind when the process died between the
  /// temp write and the rename in [_writeOnce].
  ///
  /// Runs synchronously as the first step of the load phase. A write already
  /// in flight owns `$_filePath.tmp` (it is the file about to be renamed onto
  /// the main document), so the sweep bails out while [_pendingWrite] is
  /// non-null: deleting a live temp file would turn a successful `put` into a
  /// lost update. Any failure is swallowed so a stuck temp file can never
  /// block danmaku auto-load; the main document is never touched.
  void _sweepOrphanedTempFile() {
    if (_pendingWrite != null) {
      return;
    }
    try {
      final temp = File('$_filePath.tmp');
      if (temp.existsSync()) {
        temp.deleteSync();
      }
    } catch (_) {
      // Best-effort cleanup only.
    }
  }

  @override
  DanmakuEpisodeBinding? get(DanmakuBindingKey key) {
    if (!_loaded) warmUp();
    return _memory.get(key);
  }

  @override
  Future<void> put(DanmakuEpisodeBinding binding) async {
    await _memory.put(binding);
    await _persist();
  }

  @override
  Future<void> remove(DanmakuBindingKey key) async {
    await _memory.remove(key);
    await _persist();
  }

  @override
  Future<void> clear() async {
    await _memory.clear();
    await _persist();
  }

  /// Serializes writes so a fast episode switch cannot interleave two
  /// half-written documents.
  Future<void> _persist() async {
    if (!persistToDisk) return;
    final previous = _pendingWrite;
    final next = (previous ?? Future<void>.value()).then((_) => _writeOnce());
    _pendingWrite = next;
    await next;
  }

  Future<void> _writeOnce() async {
    try {
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      final file = File(_filePath);
      await file.parent.create(recursive: true);
      final payload = <String, Object?>{
        'version': schemaVersion,
        'bindings': _memory
            .exportAll()
            .map((binding) => binding.toJson())
            .toList(growable: false),
      };
      // Write through a sibling temp file then rename so a crash mid-write
      // cannot leave a truncated document that drops every cached binding.
      final temp = File('$_filePath.tmp');
      await temp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
      );
      await temp.rename(_filePath);
    } catch (_) {
      // Non-fatal persistence failure; the in-memory cache still serves the
      // current session.
    }
  }
}