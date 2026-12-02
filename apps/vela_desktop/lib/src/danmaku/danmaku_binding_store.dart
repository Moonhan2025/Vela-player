import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

/// Disk-backed [DanmakuBindingCacheStore] for `(MediaIdentity, episodeKey)`
/// episode bindings and the optional desktop danmaku preferences.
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
class DiskDanmakuBindingStore
    implements DanmakuBindingCacheStore, DanmakuSeriesBindingStore {
  DiskDanmakuBindingStore({
    String? filePath,
    this.persistToDisk = true,
    int maxEntries = 256,
    int maxSeriesEntries = 128,
    this.writeBarrier,
  })  : _filePath = filePath ?? defaultFilePath(),
        _memory = InMemoryDanmakuBindingCacheStore(
          maxEntries: maxEntries,
          maxSeriesEntries: maxSeriesEntries,
        );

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
  Map<String, Object?>? _danmakuPreferences;

  Map<String, Object?>? get danmakuPreferences => _danmakuPreferences;

  Future<void> saveDanmakuPreferences(Map<String, Object?> preferences) async {
    _danmakuPreferences = Map.unmodifiable(preferences);
    await _persist();
  }

  /// Path of the JSON document backing this store.
  String get filePath => _filePath;

  /// Number of currently cached episode bindings.
  int get length => _memory.length;

  /// Number of currently cached series bindings.
  int get seriesLength => _memory.seriesLength;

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
      final file = File(_filePath);
      try {
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map<Object?, Object?>) {
            final preferences = decoded['danmakuPreferences'];
            if (preferences is Map<String, Object?>) {
              _danmakuPreferences ??= Map.unmodifiable(preferences);
            }
            final now = DateTime.now();
            final rawBindings = decoded['bindings'];
            if (rawBindings is List<Object?>) {
              final parsed = <DanmakuEpisodeBinding>[];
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
            final rawSeriesBindings = decoded['seriesBindings'];
            if (rawSeriesBindings is List<Object?>) {
              final parsedSeries = <DanmakuSeriesBinding>[];
              for (final raw in rawSeriesBindings) {
                final seriesBinding = DanmakuSeriesBinding.fromJson(raw);
                if (seriesBinding == null) continue;
                if (seriesBinding.isExpired(now)) continue;
                parsedSeries.add(seriesBinding);
              }
              final currentSeriesWrites = _memory.exportAllSeries();
              _memory.importAllSeries(<DanmakuSeriesBinding>[
                ...parsedSeries,
                ...currentSeriesWrites,
              ]);
            }
          }
        }
      } catch (_) {
        // A corrupt bindings document must never block danmaku auto-load, and
        // it must not wipe the cache either: nothing writes to `_memory`
        // before `importAll`, so a concurrent `put` / `remove` that landed
        // during the read survives untouched (an old snapshot must never
        // resurrect an entry the caller just removed).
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
    if (!_loaded) await load();
    await _memory.remove(key);
    await _persist();
  }

  @override
  Future<void> clear() async {
    if (!_loaded) await load();
    await _memory.clear();
    await _persist();
  }

  @override
  DanmakuSeriesBinding? getSeries(String seriesKey) {
    if (!_loaded) warmUp();
    return _memory.getSeries(seriesKey);
  }

  @override
  Future<void> putSeries(DanmakuSeriesBinding binding) async {
    await _memory.putSeries(binding);
    await _persist();
  }

  @override
  Future<void> removeSeries(String seriesKey) async {
    if (!_loaded) await load();
    await _memory.removeSeries(seriesKey);
    await _persist();
  }

  /// Serializes writes so a fast episode switch cannot interleave two
  /// half-written documents.
  Future<void> _persist() async {
    if (!persistToDisk) return;
    final previous = _pendingWrite;
    final next = (previous ?? Future<void>.value()).then((_) => _writeOnce());
    _pendingWrite = next;
    await next.whenComplete(() {
      if (identical(_pendingWrite, next)) _pendingWrite = null;
    });
  }

  Future<void> _writeOnce() async {
    try {
      await load();
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      final file = File(_filePath);
      await file.parent.create(recursive: true);
      final payload = <String, Object?>{
        'version': schemaVersion,
        'danmakuPreferences': ?_danmakuPreferences,
        'bindings': _memory
            .exportAll()
            .map((binding) => binding.toJson())
            .toList(growable: false),
        'seriesBindings': _memory
            .exportAllSeries()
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
