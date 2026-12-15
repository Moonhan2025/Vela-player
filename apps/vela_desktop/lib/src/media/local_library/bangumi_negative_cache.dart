import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../config/vela_data_dir.dart';
import '../../config/versioned_file_store.dart';

typedef BangumiNegativeCacheKey = ({
  String seriesCanonicalId,
  String queryFingerprint,
});

/// Only digests and timestamps are persisted. A changed query bypasses an
/// earlier miss even for the same resolved series.
final class BangumiNegativeCache {
  BangumiNegativeCache({
    VelaDataDir? dataDir,
    this.ttl = const Duration(hours: 24),
    this.maxEntries = 2048,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _store = VersionedFileStore(
         fileName: _fileName,
         schemaVersion: 1,
         file: File((dataDir ?? VelaDataDir.current()).child(_fileName)),
       ) {
    if (maxEntries < 1) throw ArgumentError.value(maxEntries, 'maxEntries');
    if (ttl <= Duration.zero) throw ArgumentError.value(ttl, 'ttl');
  }

  static const _fileName = 'bangumi_negative_cache.json';
  final VersionedFileStore _store;
  final DateTime Function() _clock;
  final Duration ttl;
  final int maxEntries;

  // VersionedFileStore serializes single operations. Order the entire
  // read-modify-write as well, including clearAll from a second instance.
  static Future<void> _tail = Future.value();
  static int _generation = 0;
  int _loadedGeneration = -1;
  Map<String, int> _entries = {};

  Future<T> _serial<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  String _digest(BangumiNegativeCacheKey key) => sha256.convert(utf8.encode(
    jsonEncode([key.seriesCanonicalId, key.queryFingerprint]),
  )).toString();

  bool _valid(int stamp, int now) => stamp <= now && now - stamp < ttl.inMilliseconds;

  Future<void> _load(int now) async {
    if (_loadedGeneration == _generation) return;
    final payload = await _store.read();
    final entries = <String, int>{};
    if (payload != null) {
      for (final MapEntry(key: hash, value: stamp) in payload.entries) {
        if (hash.length == 64 && stamp is int && _valid(stamp, now)) {
          entries[hash] = stamp;
        }
      }
    }
    _trim(entries);
    _entries = entries;
    _loadedGeneration = _generation;
  }

  void _trim(Map<String, int> entries) {
    while (entries.length > maxEntries) {
      entries.remove(entries.keys.first);
    }
  }

  Future<void> _save(Map<String, int> entries) async {
    await _store.write(entries);
    _entries = entries;
    _loadedGeneration = ++_generation;
  }

  Future<bool> isMiss(BangumiNegativeCacheKey key) => _serial(() async {
    final now = _clock().millisecondsSinceEpoch;
    await _load(now);
    final stamp = _entries[_digest(key)];
    return stamp != null && _valid(stamp, now);
  });

  Future<void> forget(BangumiNegativeCacheKey key) => _serial(() async {
    await _load(_clock().millisecondsSinceEpoch);
    if (_entries.containsKey(_digest(key))) await _save(Map.of(_entries)..remove(_digest(key)));
  });

  Future<void> recordMiss(BangumiNegativeCacheKey key) => _serial(() async {
    final now = _clock().millisecondsSinceEpoch;
    await _load(now);
    final digest = _digest(key);
    final entries = Map.of(_entries)
      ..removeWhere((_, stamp) => !_valid(stamp, now))
      ..remove(digest)
      ..[digest] = now;
    _trim(entries);
    await _save(entries);
  });

  Future<void> clearAll() => _serial(() => _save({}));
}
