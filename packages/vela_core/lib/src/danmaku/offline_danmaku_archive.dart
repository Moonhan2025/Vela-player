import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'danmaku_binding_cache.dart';

/// Default offline danmaku archive disk budget (256 MiB).
const int kDefaultOfflineArchiveMaxBytes = 256 * 1024 * 1024;

/// Default freshness TTL for cached offline danmaku entries (7 days).
const Duration kDefaultOfflineArchiveTtl = Duration(days: 7);

/// Minimum configurable offline danmaku archive disk budget (16 MiB).
const int kMinOfflineArchiveMaxBytes = 16 * 1024 * 1024;

/// Maximum configurable offline danmaku archive disk budget (2 GiB).
const int kMaxOfflineArchiveMaxBytes = 2048 * 1024 * 1024;

/// Compression / storage encoding of a content-addressed danmaku body.
enum OfflineDanmakuBodyEncoding { raw, gzip }

/// Multiple episode/source rows may reference the same immutable body.
@immutable
final class OfflineDanmakuIndexEntry {
  OfflineDanmakuIndexEntry({
    required this.episode,
    required this.sourceId,
    required String sha256,
    required this.byteCount,
    required this.archivedAt,
    this.bodyVersion = 1,
    this.encoding = OfflineDanmakuBodyEncoding.raw,
    this.lastAccessedAt,
    this.validatedAt,
    this.commentCount = 0,
    this.providerKey = '',
    this.bindingFingerprint = '',
  }) : sha256 = sha256.toLowerCase() {
    if (!episode.isValid ||
        episode.mediaCanonicalId.trim().isEmpty ||
        sourceId.trim().isEmpty ||
        byteCount < 0 ||
        bodyVersion < 1 ||
        commentCount < 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(this.sha256)) {
      throw ArgumentError('Invalid offline danmaku entry');
    }
  }

  final DanmakuBindingKey episode;
  final String sourceId;
  final String sha256;
  final int byteCount;
  final DateTime archivedAt;
  final int bodyVersion;
  final OfflineDanmakuBodyEncoding encoding;
  final DateTime? lastAccessedAt;
  final DateTime? validatedAt;
  final int commentCount;
  final String providerKey;
  final String bindingFingerprint;

  /// Freshness is anchored to [validatedAt] (falling back to [archivedAt]).
  /// [lastAccessedAt] only informs LRU eviction and never extends TTL.
  bool isStaleAt(
    DateTime now, {
    Duration ttl = kDefaultOfflineArchiveTtl,
  }) => now.difference(validatedAt ?? archivedAt) > ttl;

  OfflineDanmakuIndexEntry copyWith({
    DanmakuBindingKey? episode,
    String? sourceId,
    String? sha256,
    int? byteCount,
    DateTime? archivedAt,
    int? bodyVersion,
    OfflineDanmakuBodyEncoding? encoding,
    Object? lastAccessedAt = keepNullable,
    Object? validatedAt = keepNullable,
    int? commentCount,
    String? providerKey,
    String? bindingFingerprint,
  }) => OfflineDanmakuIndexEntry(
    episode: episode ?? this.episode,
    sourceId: sourceId ?? this.sourceId,
    sha256: sha256 ?? this.sha256,
    byteCount: byteCount ?? this.byteCount,
    archivedAt: archivedAt ?? this.archivedAt,
    bodyVersion: bodyVersion ?? this.bodyVersion,
    encoding: encoding ?? this.encoding,
    lastAccessedAt: copyNullable(lastAccessedAt, this.lastAccessedAt),
    validatedAt: copyNullable(validatedAt, this.validatedAt),
    commentCount: commentCount ?? this.commentCount,
    providerKey: providerKey ?? this.providerKey,
    bindingFingerprint: bindingFingerprint ?? this.bindingFingerprint,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OfflineDanmakuIndexEntry &&
          episode == other.episode &&
          sourceId == other.sourceId &&
          sha256 == other.sha256 &&
          byteCount == other.byteCount &&
          archivedAt == other.archivedAt &&
          bodyVersion == other.bodyVersion &&
          encoding == other.encoding &&
          lastAccessedAt == other.lastAccessedAt &&
          validatedAt == other.validatedAt &&
          commentCount == other.commentCount &&
          providerKey == other.providerKey &&
          bindingFingerprint == other.bindingFingerprint;

  @override
  int get hashCode => Object.hash(
    episode,
    sourceId,
    sha256,
    byteCount,
    archivedAt,
    bodyVersion,
    encoding,
    lastAccessedAt,
    validatedAt,
    commentCount,
    providerKey,
    bindingFingerprint,
  );
}

/// Aggregated physical storage and index usage statistics for offline danmaku.
@immutable
final class OfflineDanmakuArchiveStats {
  const OfflineDanmakuArchiveStats({
    required this.uniqueBodyCount,
    required this.indexEntryCount,
    required this.uniquePhysicalBytes,
    required this.totalCommentCount,
    this.maxBytes = kDefaultOfflineArchiveMaxBytes,
  });

  final int uniqueBodyCount;
  final int indexEntryCount;
  final int uniquePhysicalBytes;
  final int totalCommentCount;
  final int maxBytes;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OfflineDanmakuArchiveStats &&
          uniqueBodyCount == other.uniqueBodyCount &&
          indexEntryCount == other.indexEntryCount &&
          uniquePhysicalBytes == other.uniquePhysicalBytes &&
          totalCommentCount == other.totalCommentCount &&
          maxBytes == other.maxBytes;

  @override
  int get hashCode => Object.hash(
    uniqueBodyCount,
    indexEntryCount,
    uniquePhysicalBytes,
    totalCommentCount,
    maxBytes,
  );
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

/// Optional M3 management extension for inspecting, touching, evicting, and
/// clearing content-addressed offline danmaku archives.
abstract interface class OfflineDanmakuArchiveManagement
    implements OfflineDanmakuArchive {
  Future<OfflineDanmakuArchiveStats> stats({
    int maxBytes = kDefaultOfflineArchiveMaxBytes,
  });

  Future<List<OfflineDanmakuIndexEntry>> listAllEntries();

  Future<void> touch(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  );

  Future<int> evictToLimit({
    required int maxBytes,
    Set<String> protectedSha256 = const <String>{},
    double targetFillRatio = 0.90,
  });

  Future<void> clearAll({Set<String> protectedSha256 = const <String>{}});
}

/// Storage capability retained by lazy adapters. File implementations check
/// both compressed and expanded sizes before returning the decoded body.
abstract interface class BoundedOfflineDanmakuArchive
    implements OfflineDanmakuArchive {
  FutureOr<bool> isWithinCommentBatchLimits(Iterable<String> commentTexts);
  Future<Uint8List?> readDecompressed(OfflineDanmakuIndexEntry entry);
  Future<OfflineDanmakuIndexEntry> writeCompressed({
    required DanmakuBindingKey episode,
    required String sourceId,
    required Uint8List rawBody,
    required DateTime archivedAt,
    int bodyVersion = 1,
    OfflineDanmakuBodyEncoding encoding = OfflineDanmakuBodyEncoding.gzip,
    DateTime? lastAccessedAt,
    DateTime? validatedAt,
    int commentCount = 0,
    String providerKey = '',
    String bindingFingerprint = '',
  });
}
