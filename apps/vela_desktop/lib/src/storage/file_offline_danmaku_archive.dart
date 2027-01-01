import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'sqlite_library_repository.dart';

final class FileOfflineDanmakuArchive
    implements OfflineDanmakuArchiveManagement, BoundedOfflineDanmakuArchive {
  FileOfflineDanmakuArchive(
    this._repository, {
    this.maxCompressedBodyBytes = defaultMaxCompressedBodyBytes,
    this.maxDecompressedBodyBytes = defaultMaxDecompressedBodyBytes,
    this.maxCommentCount = defaultMaxCommentCount,
    this.maxSingleCommentLength = defaultMaxSingleCommentLength,
  }) : _root = Directory(_repository.dataDir.child('danmaku_archive')) {
    if (maxCompressedBodyBytes <= 0 ||
        maxDecompressedBodyBytes <= 0 ||
        maxCommentCount <= 0 ||
        maxSingleCommentLength <= 0) {
      throw ArgumentError('Archive safety limits must be positive');
    }
  }

  /// Maximum on-disk compressed body size (16 MiB).
  static const int defaultMaxCompressedBodyBytes = 16 * 1024 * 1024;

  /// Maximum raw/decompressed body size (32 MiB) to guard against gzip bombs.
  static const int defaultMaxDecompressedBodyBytes = 32 * 1024 * 1024;

  /// Maximum number of comments allowed in a single offline archive entry.
  static const int defaultMaxCommentCount = 200000;

  /// Maximum UTF-16 code-unit length allowed for a single danmaku comment.
  static const int defaultMaxSingleCommentLength = 4096;

  static final RegExp _binFilePattern = RegExp(r'^([a-f0-9]{64})\.bin$');

  final SqliteLibraryRepository _repository;
  final Directory _root;
  final int maxCompressedBodyBytes;
  final int maxDecompressedBodyBytes;
  final int maxCommentCount;
  final int maxSingleCommentLength;

  File _file(String hash) =>
      File(p.join(_root.path, hash.substring(0, 2), '$hash.bin'));

  @override
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode) =>
      _repository.readSnapshot((view) => view.offlineIndex(episode));

  @override
  Future<List<OfflineDanmakuIndexEntry>> listAllEntries() =>
      _repository.readM3Snapshot((view) => view.allOfflineIndexEntries());

  @override
  Future<OfflineDanmakuArchiveStats> stats({
    int maxBytes = kDefaultOfflineArchiveMaxBytes,
  }) => _repository.readM3Snapshot((view) async {
    final entries = await view.allOfflineIndexEntries();
    final uniqueBytes = <String, int>{};
    var totalComments = 0;
    for (final entry in entries) {
      uniqueBytes.putIfAbsent(entry.sha256, () => entry.byteCount);
      totalComments += entry.commentCount;
    }
    return OfflineDanmakuArchiveStats(
      uniqueBodyCount: uniqueBytes.length,
      indexEntryCount: entries.length,
      uniquePhysicalBytes: uniqueBytes.values.fold<int>(0, (a, b) => a + b),
      totalCommentCount: totalComments,
      maxBytes: maxBytes,
    );
  });

  bool _isWithinCommentLimits(int commentCount) =>
      commentCount >= 0 && commentCount <= maxCommentCount;

  bool _isWithinByteLimits(OfflineDanmakuIndexEntry entry, int byteLength) =>
      _isWithinCommentLimits(entry.commentCount) &&
      switch (entry.encoding) {
        OfflineDanmakuBodyEncoding.raw => byteLength <= maxDecompressedBodyBytes,
        OfflineDanmakuBodyEncoding.gzip => byteLength <= maxCompressedBodyBytes,
      };

  bool _valid(OfflineDanmakuIndexEntry entry, Uint8List bytes) =>
      _isWithinByteLimits(entry, bytes.length) &&
      bytes.length == entry.byteCount &&
      sha256.convert(bytes).toString() == entry.sha256;

  /// Validates comment batch count and per-comment length limits before
  /// encoding an offline danmaku body.
  @override
  bool isWithinCommentBatchLimits(Iterable<String> commentTexts) {
    var count = 0;
    for (final text in commentTexts) {
      count++;
      if (count > maxCommentCount || text.length > maxSingleCommentLength) {
        return false;
      }
    }
    return true;
  }

  @override
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry) async {
    if (!_isWithinByteLimits(entry, entry.byteCount)) {
      return null;
    }
    try {
      final file = _file(entry.sha256);
      final fileStat = await file.stat();
      if (fileStat.type != FileSystemEntityType.file ||
          fileStat.size != entry.byteCount ||
          !_isWithinByteLimits(entry, fileStat.size)) {
        return null;
      }
      final bytes = await file.readAsBytes();
      return _valid(entry, bytes) ? bytes : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Reads an archived body, verifying on-disk length & SHA-256 and safely
  /// decoding [OfflineDanmakuBodyEncoding.gzip] with a strict decompressed byte
  /// cap. Returns `null` if missing, corrupted, truncated, or over limit.
  @override
  Future<Uint8List?> readDecompressed(OfflineDanmakuIndexEntry entry) async {
    final diskBytes = await read(entry);
    if (diskBytes == null) return null;
    return switch (entry.encoding) {
      OfflineDanmakuBodyEncoding.raw => diskBytes,
      OfflineDanmakuBodyEncoding.gzip => _safeGunzip(diskBytes),
    };
  }

  // Serialize install -> commit and unlink -> collect across archive handles.
  // Never hold a SQLite transaction across a file operation.
  static Future<void> _tail = Future.value();

  Future<T> _exclusive<T>(Future<T> Function() action) {
    final result = _tail.then((_) => _locked(action));
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<T> _locked<T>(Future<T> Function() action) async {
    await _root.create(recursive: true);
    final handle = await File(
      p.join(_root.path, '.archive.lock'),
    ).open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.blockingExclusive);
      return await action();
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> write(OfflineDanmakuIndexEntry entry, Uint8List body) async {
    final bytes = Uint8List.fromList(body);
    if (!_valid(entry, bytes)) {
      throw ArgumentError('Invalid archive body');
    }
    await _exclusive(() async {
      final dest = _file(entry.sha256);
      await dest.parent.create(recursive: true);
      final nonce = Random.secure().nextInt(1 << 32);
      final tmp = File('${dest.path}.$pid.$nonce.tmp');
      await tmp.create(exclusive: true);
      try {
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(dest.path);
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
      final replacedSha = await _repository.transaction((tx) async {
        final previous = (await tx.offlineIndex(entry.episode))
            .where((existing) => existing.sourceId == entry.sourceId)
            .singleOrNull;
        await tx.putOfflineIndex(entry);
        if (previous != null && previous.sha256 != entry.sha256) {
          return previous.sha256;
        }
        return null;
      });
      if (replacedSha != null && !await _repository.referencesBody(replacedSha)) {
        await _deleteFileIfExists(_file(replacedSha));
      }
    });
  }

  /// Encodes [rawBody] using [encoding] (defaulting to gzip), computes SHA-256
  /// and byteCount over the actual on-disk bytes, and atomically persists both
  /// the content-addressed body and SQLite index metadata.
  @override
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
  }) async {
    if (rawBody.length > maxDecompressedBodyBytes) {
      throw ArgumentError.value(
        rawBody.length,
        'rawBody.length',
        'Exceeds max decompressed body limit ($maxDecompressedBodyBytes bytes)',
      );
    }
    if (!_isWithinCommentLimits(commentCount)) {
      throw ArgumentError.value(
        commentCount,
        'commentCount',
        'Exceeds max comment count ($maxCommentCount)',
      );
    }
    final onDiskBytes = switch (encoding) {
      OfflineDanmakuBodyEncoding.raw => Uint8List.fromList(rawBody),
      OfflineDanmakuBodyEncoding.gzip => Uint8List.fromList(gzip.encode(rawBody)),
    };
    if (encoding == OfflineDanmakuBodyEncoding.gzip &&
        onDiskBytes.length > maxCompressedBodyBytes) {
      throw ArgumentError.value(
        onDiskBytes.length,
        'compressed.length',
        'Exceeds max compressed body limit ($maxCompressedBodyBytes bytes)',
      );
    }
    final entry = OfflineDanmakuIndexEntry(
      episode: episode,
      sourceId: sourceId,
      sha256: sha256.convert(onDiskBytes).toString(),
      byteCount: onDiskBytes.length,
      archivedAt: archivedAt,
      bodyVersion: bodyVersion,
      encoding: encoding,
      lastAccessedAt: lastAccessedAt,
      validatedAt: validatedAt,
      commentCount: commentCount,
      providerKey: providerKey,
      bindingFingerprint: bindingFingerprint,
    );
    await write(entry, onDiskBytes);
    return entry;
  }

  @override
  Future<void> touch(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  ) {
    final targetList = targets.toList(growable: false);
    if (targetList.isEmpty) return Future<void>.value();
    return _repository.m3Transaction(
      (tx) => tx.touchOfflineIndex(targetList, accessedAt),
    );
  }

  @override
  Future<void> remove(DanmakuBindingKey episode, String sourceId) =>
      _exclusive(() async {
        final hash = await _repository.transaction((tx) async {
          final entries = await tx.offlineIndex(episode);
          final match = entries.where((e) => e.sourceId == sourceId).singleOrNull;
          if (match != null) await tx.removeOfflineIndex(episode, sourceId);
          return match?.sha256;
        });
        if (hash != null && !await _repository.referencesBody(hash)) {
          await _deleteFileIfExists(_file(hash));
        }
      });

  /// Evicts least-recently-used unprotected entries when unique physical bytes
  /// exceed [maxBytes], continuing until unique physical bytes are at most
  /// `(maxBytes * targetFillRatio).floor()`. Returns the count of evicted index
  /// rows.
  @override
  Future<int> evictToLimit({
    required int maxBytes,
    Set<String> protectedSha256 = const <String>{},
    double targetFillRatio = 0.90,
  }) async {
    if (maxBytes < 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be non-negative');
    }
    if (targetFillRatio.isNaN ||
        targetFillRatio < 0 ||
        targetFillRatio > 1.0) {
      throw ArgumentError.value(
        targetFillRatio,
        'targetFillRatio',
        'Must be between 0.0 and 1.0',
      );
    }
    final protected = _normalizeHashes(protectedSha256);
    final targetBytes = (maxBytes * targetFillRatio).floor();

    return _exclusive(() async {
      final result = await _repository.m3Transaction((tx) async {
        final entries = await tx.allOfflineIndexEntries();
        final bytesByHash = <String, int>{};
        final refCounts = <String, int>{};
        for (final entry in entries) {
          bytesByHash.putIfAbsent(entry.sha256, () => entry.byteCount);
          refCounts[entry.sha256] = (refCounts[entry.sha256] ?? 0) + 1;
        }
        var uniquePhysicalBytes = bytesByHash.values.fold<int>(
          0,
          (a, b) => a + b,
        );
        if (uniquePhysicalBytes <= maxBytes) {
          return (evictedCount: 0, unlinkedHashes: const <String>[]);
        }

        final sorted = List<OfflineDanmakuIndexEntry>.of(entries)
          ..sort((a, b) {
            final aAccessed = (a.lastAccessedAt ?? a.archivedAt).toUtc();
            final bAccessed = (b.lastAccessedAt ?? b.archivedAt).toUtc();
            final accessCmp = aAccessed.compareTo(bAccessed);
            if (accessCmp != 0) return accessCmp;
            final archivedCmp = a.archivedAt.toUtc().compareTo(
              b.archivedAt.toUtc(),
            );
            if (archivedCmp != 0) return archivedCmp;
            final episodeCmp = a.episode.storageKey.compareTo(
              b.episode.storageKey,
            );
            if (episodeCmp != 0) return episodeCmp;
            return a.sourceId.compareTo(b.sourceId);
          });

        var evictedCount = 0;
        final unlinkedHashes = <String>[];
        for (final entry in sorted) {
          if (uniquePhysicalBytes <= targetBytes) break;
          if (protected.contains(entry.sha256)) continue;

          await tx.removeOfflineIndex(entry.episode, entry.sourceId);
          evictedCount++;
          final remainingRefs = (refCounts[entry.sha256] ?? 1) - 1;
          if (remainingRefs <= 0) {
            refCounts.remove(entry.sha256);
            uniquePhysicalBytes -= bytesByHash[entry.sha256] ?? 0;
            unlinkedHashes.add(entry.sha256);
          } else {
            refCounts[entry.sha256] = remainingRefs;
          }
        }
        return (evictedCount: evictedCount, unlinkedHashes: unlinkedHashes);
      });

      for (final hash in result.unlinkedHashes) {
        if (protected.contains(hash)) continue;
        if (!await _repository.referencesBody(hash)) {
          await _deleteFileIfExists(_file(hash));
        }
      }
      return result.evictedCount;
    });
  }

  @override
  Future<void> clearAll({Set<String> protectedSha256 = const <String>{}}) =>
      _exclusive(() async {
        final protected = _normalizeHashes(protectedSha256);
        final unlinked = await _repository.m3Transaction((tx) async {
          final before = await tx.allOfflineIndexEntries();
          final beforeHashes = <String>{for (final e in before) e.sha256};
          await tx.clearOfflineIndex(protectedSha256: protected);
          final after = await tx.allOfflineIndexEntries();
          final afterHashes = <String>{for (final e in after) e.sha256};
          return (
            removed: beforeHashes.difference(afterHashes),
            retained: afterHashes,
          );
        });

        final candidates = <String>{...unlinked.removed};
        if (await _root.exists()) {
          await for (final entity in _root.list(
            recursive: true,
            followLinks: false,
          )) {
            if (entity is! File) continue;
            final match = _binFilePattern.firstMatch(p.basename(entity.path));
            if (match == null) continue;
            final hash = match.group(1)!;
            if (!protected.contains(hash) && !unlinked.retained.contains(hash)) {
              candidates.add(hash);
            }
          }
        }

        for (final hash in candidates) {
          if (protected.contains(hash)) continue;
          if (!await _repository.referencesBody(hash)) {
            await _deleteFileIfExists(_file(hash));
          }
        }
      });

  Uint8List? _safeGunzip(Uint8List compressed) {
    // RFC 1952 minimum gzip member size is 18 bytes (10-byte header +
    // >= 2-byte deflate block + 8-byte CRC32/ISIZE trailer).
    if (compressed.length < 18 ||
        compressed.length > maxCompressedBodyBytes ||
        compressed[0] != 0x1f ||
        compressed[1] != 0x8b ||
        compressed[2] != 0x08) {
      return null;
    }
    final sink = _BoundedBytesSink(maxDecompressedBodyBytes);
    try {
      final converter = gzip.decoder.startChunkedConversion(sink);
      const chunkSize = 8192;
      for (var offset = 0; offset < compressed.length; offset += chunkSize) {
        final end = min(offset + chunkSize, compressed.length);
        converter.add(Uint8List.sublistView(compressed, offset, end));
      }
      converter.close();
      final decoded = sink.takeBytes();
      final trailer = ByteData.sublistView(
        compressed,
        compressed.length - 8,
        compressed.length,
      );
      final expectedCrc = trailer.getUint32(0, Endian.little);
      final expectedSize = trailer.getUint32(4, Endian.little);
      if ((decoded.length & 0xffffffff) != expectedSize ||
          _crc32(decoded) != expectedCrc) {
        return null;
      }
      return decoded;
    } on Exception {
      return null;
    }
  }

  static final Uint32List _crc32Table = _buildCrc32Table();

  static Uint32List _buildCrc32Table() {
    final table = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c;
    }
    return table;
  }

  static int _crc32(Uint8List bytes) {
    var crc = 0xffffffff;
    for (var i = 0; i < bytes.length; i++) {
      crc = _crc32Table[(crc ^ bytes[i]) & 0xff] ^ (crc >>> 8);
    }
    return (crc ^ 0xffffffff) & 0xffffffff;
  }

  static Set<String> _normalizeHashes(Set<String> hashes) => {
    for (final hash in hashes) hash.trim().toLowerCase(),
  }..removeWhere((hash) => hash.isEmpty);

  static Future<void> _deleteFileIfExists(File file) async {
    if (await file.exists()) {
      await file.delete();
    }
  }
}

final class _DecompressedSizeExceeded implements Exception {
  const _DecompressedSizeExceeded();
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _total = 0;
  bool _closed = false;

  @override
  void add(List<int> data) {
    if (_closed) return;
    _total += data.length;
    if (_total > maxBytes) {
      throw const _DecompressedSizeExceeded();
    }
    _builder.add(data);
  }

  @override
  void close() {
    _closed = true;
  }

  Uint8List takeBytes() => _builder.takeBytes();
}
