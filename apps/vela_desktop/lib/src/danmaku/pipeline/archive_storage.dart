import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku_parser.dart';
import 'pipeline_models.dart';

/// Storage owns the speculative read, in-progress installs and active LRU pins.
mixin ArchiveStorage on PipelineSession {
  late int _offlineArchiveMaxBytes;
  late final int _maxCompressedBytes;
  late final int _maxDecompressedBytes;

  final Set<String> _activeArchiveHashes = <String>{};
  final Map<String, OfflineDanmakuIndexEntry> _restoredArchiveEntries =
      <String, OfflineDanmakuIndexEntry>{};

  final _archiveWrites = <Future<void>>{};

  // One speculative body, consumed only by an identical content-addressed
  // index row. A changed hash or a clear forces a fresh validated read.
  (OfflineDanmakuIndexEntry, DecodedArchiveBucket)? _preparedBody;

  DateTime? _lastRefresh;
  DateTime? get lastRefresh =>
      _lastRefresh ??
      _restoredArchiveEntries.values
          .map((entry) => entry.validatedAt ?? entry.archivedAt)
          .fold<DateTime?>(null, (prev, next) => prev == null || next.isAfter(prev) ? next : prev);

  int get offlineArchiveMaxBytes => _offlineArchiveMaxBytes;

  int advanceArchiveEpoch() {
    _preparedBody = null;
    return invalidateArchive();
  }

  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() async {
    final archive = offlineArchive;
    if (archive is OfflineDanmakuArchiveManagement) {
      return archive.stats(maxBytes: _offlineArchiveMaxBytes);
    }
    return OfflineDanmakuArchiveStats(
      uniqueBodyCount: 0,
      indexEntryCount: 0,
      uniquePhysicalBytes: 0,
      totalCommentCount: 0,
      maxBytes: _offlineArchiveMaxBytes,
    );
  }

  Future<void> clearOfflineArchive({bool protectActive = false}) async {
    advanceArchiveEpoch();
    final protected = protectActive ? Set<String>.of(_activeArchiveHashes) : const <String>{};
    if (!protectActive) {
      _activeArchiveHashes.clear();
      _restoredArchiveEntries.clear();
    }
    final archive = offlineArchive;
    if (archive is OfflineDanmakuArchiveManagement) {
      await archive.clearAll(protectedSha256: protected);
    }
  }

  Future<void> setOfflineArchiveMaxBytes(int maxBytes) async {
    if (maxBytes <= 0) return;
    final clamped = maxBytes > kMaxOfflineArchiveMaxBytes ? kMaxOfflineArchiveMaxBytes : maxBytes;
    _offlineArchiveMaxBytes = clamped;
    await maybeEvictToLimit();
  }

  Future<bool> prepareArchiveBody(OfflineDanmakuIndexEntry entry, bool Function() current) async {
    final archive = offlineArchive;
    if (archive == null) return false;
    final body = await readAndDecodeArchiveEntry(archive, entry);
    if (!current() || body == null || body.comments.isEmpty) return false;
    _preparedBody = (entry, body);
    return true;
  }
}

extension ArchiveAccess on ArchiveStorage {
  void configureStorage(int maxBytes, int compressedLimit, int decompressedLimit) {
    _offlineArchiveMaxBytes = maxBytes > 0 ? maxBytes : kDefaultOfflineArchiveMaxBytes;
    _maxCompressedBytes = compressedLimit;
    _maxDecompressedBytes = decompressedLimit;
  }

  void discardPreparedBody() => _preparedBody = null;
  void recordRefresh(DateTime time) => _lastRefresh = time;
  void resetArchiveSession() {
    _lastRefresh = null;
    _activeArchiveHashes.clear();
    _restoredArchiveEntries.clear();
  }

  void rememberEntry(OfflineDanmakuIndexEntry entry) {
    _activeArchiveHashes.add(entry.sha256);
    _restoredArchiveEntries[entry.sourceId] = entry;
  }

  OfflineDanmakuIndexEntry? restoredEntryFor(String sourceId) => _restoredArchiveEntries[sourceId];
  void forgetEntry(String sourceId) => _restoredArchiveEntries.remove(sourceId);
  void trackWrite(Future<void> write) => _archiveWrites.add(write);
  void finishWrite(Future<void> write) => _archiveWrites.remove(write);
  Future<List<void>> waitForWrites() => Future.wait(_archiveWrites.toList());

  Future<List<OfflineDanmakuIndexEntry>> safeListArchive(
    OfflineDanmakuArchive archive,
    DanmakuBindingKey bindingKey,
  ) async {
    try {
      return await archive.list(bindingKey);
    } catch (_) {
      return const <OfflineDanmakuIndexEntry>[];
    }
  }

  Future<DecodedArchiveBucket?> readAndDecodeArchiveEntry(
    OfflineDanmakuArchive archive,
    OfflineDanmakuIndexEntry entry,
  ) async {
    try {
      final prepared = _preparedBody;
      if (prepared != null &&
          prepared.$1.episode == entry.episode &&
          prepared.$1.sourceId == entry.sourceId &&
          prepared.$1.sha256 == entry.sha256 &&
          prepared.$1.encoding == entry.encoding &&
          prepared.$1.byteCount == entry.byteCount &&
          prepared.$1.commentCount == entry.commentCount) {
        _preparedBody = null;
        return prepared.$2;
      }
      final Uint8List? rawBytes;
      if (archive is BoundedOfflineDanmakuArchive) {
        rawBytes = await archive.readDecompressed(entry);
      } else {
        final diskBytes = await archive.read(entry);
        if (diskBytes == null) return null;
        rawBytes = switch (entry.encoding) {
          OfflineDanmakuBodyEncoding.raw => diskBytes,
          OfflineDanmakuBodyEncoding.gzip => _safeGunzipBytes(
            diskBytes,
            _maxCompressedBytes,
            _maxDecompressedBytes,
          ),
        };
      }
      if (rawBytes == null || rawBytes.isEmpty) return null;
      final input = (bytes: rawBytes, fallbackSourceId: entry.sourceId);
      final body = rawBytes.length > 32 * 1024
          ? await Isolate.run(() => _decodeArchiveBody(input))
          : _decodeArchiveBody(input);
      if (body != null &&
          archive is BoundedOfflineDanmakuArchive &&
          !await archive.isWithinCommentBatchLimits(body.comments.map((c) => c.text))) {
        return null;
      }
      return body;
    } catch (_) {
      return null;
    }
  }

  Future<void> archiveCommentsIfCurrent({
    required DanmakuVersionFence fence,
    required String mediaCanonicalId,
    required String episodeKey,
    required String sourceId,
    required List<DanmakuComment> rawComments,
    required String providerName,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String? platformId,
    String? canonicalTargetKey,
  }) async {
    final archive = offlineArchive;
    if (archive == null ||
        rawComments.isEmpty ||
        sourceId == 'user_local' ||
        sourceId == 'local_sidecar' ||
        mediaCanonicalId.trim().isEmpty ||
        episodeKey.trim().isEmpty) {
      return;
    }
    if (!matchesFence(fence) || !isSourceEnabled(sourceId)) return;
    if (archive is BoundedOfflineDanmakuArchive) {
      try {
        if (!await archive.isWithinCommentBatchLimits(rawComments.map((c) => c.text))) {
          return;
        }
      } catch (_) {
        return;
      }
    }

    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    if (!bindingKey.isValid) return;

    final encodeInput = (
      sourceId: sourceId,
      providerName: providerName,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      platformId: platformId,
      canonicalTargetKey: canonicalTargetKey,
      comments: List<DanmakuComment>.unmodifiable(rawComments),
    );
    final rawBody = rawComments.length > 500
        ? await Isolate.run(() => _encodeArchiveBody(encodeInput))
        : _encodeArchiveBody(encodeInput);

    if (!matchesFence(fence) || !isSourceEnabled(sourceId)) return;

    try {
      final now = clock();
      final OfflineDanmakuIndexEntry written;
      if (archive is BoundedOfflineDanmakuArchive) {
        written = await archive.writeCompressed(
          episode: bindingKey,
          sourceId: sourceId,
          rawBody: rawBody,
          archivedAt: now,
          encoding: OfflineDanmakuBodyEncoding.gzip,
          lastAccessedAt: now,
          validatedAt: now,
          commentCount: rawComments.length,
          providerKey: platformId ?? '',
          bindingFingerprint: canonicalTargetKey ?? '',
        );
      } else {
        final compressed = Uint8List.fromList(gzip.encode(rawBody));
        written = OfflineDanmakuIndexEntry(
          episode: bindingKey,
          sourceId: sourceId,
          sha256: sha256.convert(compressed).toString(),
          byteCount: compressed.length,
          archivedAt: now,
          encoding: OfflineDanmakuBodyEncoding.gzip,
          lastAccessedAt: now,
          validatedAt: now,
          commentCount: rawComments.length,
          providerKey: platformId ?? '',
          bindingFingerprint: canonicalTargetKey ?? '',
        );
        await archive.write(written, compressed);
      }
      if (matchesFence(fence)) {
        _activeArchiveHashes.add(written.sha256);
        _restoredArchiveEntries[sourceId] = written;
      }
      unawaited(maybeEvictToLimit());
    } catch (_) {
      // Archive persistence failure must never crash active playback.
    }
  }

  Future<void> maybeEvictToLimit() async {
    final archive = offlineArchive;
    if (disposed || archive is! OfflineDanmakuArchiveManagement) return;
    try {
      final stats = await archive.stats(maxBytes: _offlineArchiveMaxBytes);
      if (stats.uniquePhysicalBytes > _offlineArchiveMaxBytes) {
        await archive.evictToLimit(
          maxBytes: _offlineArchiveMaxBytes,
          protectedSha256: Set<String>.of(_activeArchiveHashes),
          targetFillRatio: 0.90,
        );
      }
    } catch (_) {
      // Best-effort background LRU eviction.
    }
  }
}

/// Reconstructs a canonical public HTTPS URL from a safe persisted
/// `canonicalTargetKey` when possible, returning `null` for opaque keys.
String? rebuildDirectUrl(String key) {
  final trimmed = key.trim();
  if (trimmed.isEmpty) return null;
  final parts = trimmed.split(':');
  if (parts.length < 2) return null;
  final String? candidate = switch (parts[0]) {
    'bilibili' when parts.length == 3 && parts[1] == 'video' =>
      'https://www.bilibili.com/video/${parts[2]}',
    'bilibili' when parts.length == 4 && parts[1] == 'video' && parts[3].startsWith('p') =>
      'https://www.bilibili.com/video/${parts[2]}?p=${parts[3].substring(1)}',
    'bilibili' when parts.length == 3 && parts[1] == 'bangumi' =>
      'https://www.bilibili.com/bangumi/play/${parts[2]}',
    'qq' when parts.length == 4 && parts[1] == 'cover' =>
      'https://v.qq.com/x/cover/${parts[2]}/${parts[3]}.html',
    'qq' when parts.length == 3 && parts[1] == 'cover' =>
      'https://v.qq.com/x/cover/${parts[2]}.html',
    'qq' when parts.length == 3 && parts[1] == 'page' => 'https://v.qq.com/x/page/${parts[2]}.html',
    'iqiyi' when parts.length == 3 => 'https://www.iqiyi.com/${parts[1]}_${parts[2]}.html',
    'youku' when parts.length == 2 => 'https://v.youku.com/v_show/id_${parts[1]}.html',
    'mgtv' when parts.length == 3 => 'https://www.mgtv.com/b/${parts[1]}/${parts[2]}.html',
    'bahamut' when parts.length == 3 && parts[1] == 'sn' =>
      'https://ani.gamer.com.tw/animeVideo.php?sn=${parts[2]}',
    'acfun' when parts.length == 2 =>
      parts[1].startsWith('aa')
          ? 'https://www.acfun.cn/bangumi/${parts[1]}'
          : 'https://www.acfun.cn/v/${parts[1]}',
    'youtube' when parts.length == 2 => 'https://www.youtube.com/watch?v=${parts[1]}',
    _ => null,
  };
  if (candidate == null) return null;
  final validated = DanmakuDirectUrlPolicy.validate(candidate);
  return validated.isAllowed ? validated.normalizedUrl : null;
}

typedef _ArchiveEncodeInput = ({
  String sourceId,
  String providerName,
  String label,
  String serverUrl,
  String serverLabel,
  int? episodeId,
  int? bangumiId,
  String? bangumiTitle,
  String? platformId,
  String? canonicalTargetKey,
  List<DanmakuComment> comments,
});

typedef DecodedArchiveBucket = ({
  String sourceId,
  String providerName,
  String label,
  String serverUrl,
  String serverLabel,
  int? episodeId,
  int? bangumiId,
  String? bangumiTitle,
  String? platformId,
  String? canonicalTargetKey,
  List<DanmakuComment> comments,
});

Uint8List _encodeArchiveBody(_ArchiveEncodeInput input) {
  final payload = <String, Object?>{
    'v': 1,
    'sourceId': input.sourceId,
    'providerName': input.providerName,
    'label': input.label,
    'serverUrl': input.serverUrl,
    'serverLabel': input.serverLabel,
    if (input.episodeId != null) 'episodeId': input.episodeId,
    if (input.bangumiId != null) 'bangumiId': input.bangumiId,
    if (input.bangumiTitle != null) 'bangumiTitle': input.bangumiTitle,
    if (input.platformId != null) 'platformId': input.platformId,
    if (input.canonicalTargetKey != null) 'canonicalTargetKey': input.canonicalTargetKey,
    'comments': <Map<String, Object?>>[
      for (final c in input.comments)
        <String, Object?>{
          'id': c.id,
          't': c.timestamp.inMilliseconds,
          'm': c.mode.index,
          'c': c.colorArgb,
          's': c.fontSize,
          'x': c.text,
          if (c.isSelf) 'u': true,
        },
    ],
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
}

DecodedArchiveBucket? _decodeArchiveBody(({Uint8List bytes, String fallbackSourceId}) input) {
  try {
    final text = utf8.decode(input.bytes, allowMalformed: false);
    if (text.trim().isEmpty) return null;
    final decoded = jsonDecode(text);
    if (decoded is Map<String, Object?> && (decoded['v'] == 1 || decoded['version'] == 1)) {
      final rawComments = decoded['comments'];
      if (rawComments is! List<Object?>) return null;
      final sourceId = (decoded['sourceId'] as String?)?.trim().isNotEmpty == true
          ? (decoded['sourceId'] as String).trim()
          : input.fallbackSourceId;
      final comments = <DanmakuComment>[];
      for (var i = 0; i < rawComments.length; i++) {
        final item = rawComments[i];
        if (item is! Map<Object?, Object?>) continue;
        final commentText = (item['x'] as String?) ?? (item['text'] as String?) ?? '';
        if (commentText.trim().isEmpty) continue;
        final tsRaw = item['t'] ?? item['timestampMs'];
        if (tsRaw is! num || tsRaw.isNaN || tsRaw < 0) continue;
        final modeRaw = item['m'] ?? item['mode'];
        final mode = switch (modeRaw) {
          final int idx when idx >= 0 && idx < DanmakuMode.values.length => DanmakuMode.values[idx],
          final String name => DanmakuMode.values.firstWhere(
            (m) => m.name == name,
            orElse: () => DanmakuMode.scrollRtl,
          ),
          _ => DanmakuMode.scrollRtl,
        };
        final colorRaw = item['c'] ?? item['colorArgb'];
        final sizeRaw = item['s'] ?? item['fontSize'];
        comments.add(
          DanmakuComment(
            id: (item['id'] as String?) ?? '$sourceId#$i',
            sourceId: sourceId,
            timestamp: Duration(milliseconds: tsRaw.toInt()),
            text: commentText,
            mode: mode,
            colorArgb: colorRaw is num ? colorRaw.toInt() : 0xFFFFFFFF,
            fontSize: sizeRaw is num ? sizeRaw.toDouble() : 25.0,
            isSelf: item['u'] == true || item['isSelf'] == true,
          ),
        );
      }
      if (comments.isEmpty) return null;
      comments.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      return (
        sourceId: sourceId,
        providerName: (decoded['providerName'] as String?) ?? 'danmu_api',
        label: (decoded['label'] as String?) ?? sourceId,
        serverUrl: (decoded['serverUrl'] as String?) ?? '',
        serverLabel: (decoded['serverLabel'] as String?) ?? '',
        episodeId: (decoded['episodeId'] as num?)?.toInt(),
        bangumiId: (decoded['bangumiId'] as num?)?.toInt(),
        bangumiTitle: decoded['bangumiTitle'] as String?,
        platformId: decoded['platformId'] as String?,
        canonicalTargetKey: decoded['canonicalTargetKey'] as String?,
        comments: List<DanmakuComment>.unmodifiable(comments),
      );
    }

    final fallbackComments = DanmakuParser.parseJson(text, sourceId: input.fallbackSourceId);
    if (fallbackComments.isEmpty) return null;
    return (
      sourceId: input.fallbackSourceId,
      providerName: 'danmu_api',
      label: input.fallbackSourceId,
      serverUrl: '',
      serverLabel: '',
      episodeId: null,
      bangumiId: null,
      bangumiTitle: null,
      platformId: null,
      canonicalTargetKey: null,
      comments: List<DanmakuComment>.unmodifiable(fallbackComments),
    );
  } catch (_) {
    return null;
  }
}

Uint8List? _safeGunzipBytes(Uint8List compressed, int maxCompressed, int maxDecompressed) {
  if (compressed.length < 18 ||
      compressed.length > maxCompressed ||
      compressed[0] != 0x1f ||
      compressed[1] != 0x8b ||
      compressed[2] != 0x08) {
    return null;
  }
  try {
    final decoded = Uint8List.fromList(gzip.decode(compressed));
    if (decoded.length > maxDecompressed) {
      return null;
    }
    return decoded;
  } catch (_) {
    return null;
  }
}
