import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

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
/// valid documents are tolerated: an unreadable file resets to empty and
/// individually malformed or expired records are dropped rather than failing
/// the load.
class DiskDanmakuBindingStore implements DanmakuBindingCacheStore {
  DiskDanmakuBindingStore({
    String? filePath,
    this.persistToDisk = true,
    int maxEntries = 256,
  })  : _filePath = filePath ?? defaultFilePath(),
        _memory = InMemoryDanmakuBindingCacheStore(maxEntries: maxEntries);

  final String _filePath;
  final bool persistToDisk;
  final InMemoryDanmakuBindingCacheStore _memory;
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
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.isNotEmpty) {
      return p.join(localAppData, 'Vela', 'vela_danmaku_bindings.json');
    }
    return p.join(
      Directory.systemTemp.path,
      'Vela',
      'vela_danmaku_bindings.json',
    );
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
              final inFlightWrites = _memory.exportAll();
              _memory.importAll(<DanmakuEpisodeBinding>[
                ...parsed,
                ...inFlightWrites,
              ]);
            }
          }
        }
      } catch (_) {
        // A corrupt bindings document must never block danmaku auto-load.
        _memory.clear();
      }
    }
    _loaded = true;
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