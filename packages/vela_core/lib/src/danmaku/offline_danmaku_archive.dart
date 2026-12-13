import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'danmaku_binding_cache.dart';

/// Multiple episode/source rows may reference the same immutable body.
@immutable
final class OfflineDanmakuIndexEntry {
  OfflineDanmakuIndexEntry({
    required this.episode,
    required this.sourceId,
    required String sha256,
    required this.byteCount,
    required this.archivedAt,
  }) : sha256 = sha256.toLowerCase() {
    if (!episode.isValid ||
        episode.mediaCanonicalId.trim().isEmpty ||
        sourceId.trim().isEmpty ||
        byteCount < 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(this.sha256)) {
      throw ArgumentError('Invalid offline danmaku entry');
    }
  }

  final DanmakuBindingKey episode;
  final String sourceId;
  final String sha256;
  final int byteCount;
  final DateTime archivedAt;
}

/// Implementations atomically install a separate content-addressed file before
/// committing its index. Verify length and SHA-256 on write and read. Removing
/// one index row must not invalidate another reference to the same body.
abstract interface class OfflineDanmakuArchive {
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode);
  Future<void> write(OfflineDanmakuIndexEntry entry, Uint8List body);
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry);
  Future<void> remove(DanmakuBindingKey episode, String sourceId);
}
