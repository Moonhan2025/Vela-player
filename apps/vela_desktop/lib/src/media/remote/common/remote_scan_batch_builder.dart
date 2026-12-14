import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

/// Shared scan batch construction helpers for remote adapters.
///
/// Guarantees:
/// - Never computes 16MiB partial hashes (M2-R02).
/// - Always emits non-numeric [LogicalEpisodeKey]s (M2-R01).
/// - Only writes allowlisted metadata via [EpisodeMetadataPatch] (M2-R03).
/// - Never persists credentials, userinfo, queries, or fragments in locators (M2-R05).
abstract final class RemoteScanBatchBuilder {
  static String safeHashId(String raw, {int hexLength = 16}) {
    final digest = sha256.convert(utf8.encode(raw)).toString();
    return digest.substring(0, hexLength.clamp(8, digest.length));
  }

  static String buildSeriesId({
    required MediaSourceProtocol protocol,
    required String endpointId,
    required String stableSeriesKey,
  }) {
    final safeEndpoint = _sanitizeKeyToken(endpointId);
    final safeKey = _sanitizeKeyToken(stableSeriesKey);
    if (safeKey != null) {
      final candidate = '${protocol.name}:$safeEndpoint:$safeKey';
      if (_isValidMetadataText(candidate)) return candidate;
    }
    return '${protocol.name}:$safeEndpoint:s-${safeHashId(stableSeriesKey)}';
  }

  static String buildEpisodeKey({
    required String seriesCanonicalId,
    required String fallbackItemId,
    int? seasonNumber,
    int? episodeNumber,
    bool isSpecial = false,
    bool isMovie = false,
  }) {
    String candidate;
    if (isMovie) {
      candidate = 'movie-${_safeEpisodeSuffix(fallbackItemId)}';
    } else if (isSpecial) {
      candidate = 'sp-${_safeEpisodeSuffix(fallbackItemId)}';
    } else if (episodeNumber != null && episodeNumber > 0) {
      final ep = episodeNumber.toString().padLeft(2, '0');
      if (seasonNumber != null && seasonNumber >= 0) {
        final s = seasonNumber.toString().padLeft(2, '0');
        candidate = 's${s}e$ep';
      } else {
        candidate = 'ep-$ep';
      }
    } else {
      candidate = 'item-${_safeEpisodeSuffix(fallbackItemId)}';
    }

    if (LogicalEpisodeKey.isValid(seriesCanonicalId, candidate) &&
        _isValidMetadataText(candidate)) {
      return candidate;
    }
    return 'item-${safeHashId(fallbackItemId)}';
  }

  static final _encoded = RegExp(r'%[a-f0-9]{2}', caseSensitive: false);
  static final _assignment = RegExp(
    r'(?:password|token|cookies?|secret|api[-_]?key|authorization)\s*[:=/]'
    r'|\b(?:sig(?:nature)?|credentials?|auth|passwd)\s*='
    r'|\b(?:basic|bearer)\s+\S+|[\x00-\x1f]|://[^/\s]*@',
    caseSensitive: false,
  );

  /// Mirrors `vela_core`'s `validateSourceMetadata` rules for metadata fields.
  static bool isSafeMetadataText(String value, {bool forbidUrl = true}) {
    if (value.trim().isEmpty) return false;
    var current = value;
    for (var depth = 0; depth < 8; depth++) {
      if (_assignment.hasMatch(current) ||
          (forbidUrl && current.contains('://'))) {
        return false;
      }
      if (!_encoded.hasMatch(current)) {
        final risks = VelaProfileBackup.scanForbiddenSecretsOrPaths(current);
        return !risks.any((risk) =>
            risk == 'credentials' ||
            risk == 'forbidden_field' ||
            risk == 'nesting_limit');
      }
      try {
        current = Uri.decodeComponent(current);
      } on FormatException {
        return false;
      } on ArgumentError {
        return false;
      }
    }
    return false;
  }

  /// Strips query/fragment/userinfo and verifies public locator safety.
  /// Returns `null` if the URI cannot be represented safely as a public locator.
  static String? sanitizePublicLocator(Uri? uri) {
    if (uri == null) return null;
    if (!{'http', 'https', 'dav', 'davs', 'webdav', 'webdavs'}
        .contains(uri.scheme.toLowerCase())) {
      return null;
    }
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
    final clean = uri.replace(
      userInfo: '',
      query: null,
      fragment: null,
    );
    final text = clean.toString();
    if (clean.userInfo.isNotEmpty || clean.hasQuery || clean.hasFragment) {
      return null;
    }
    return isSafeMetadataText(text, forbidUrl: false) ? text : null;
  }

  static String? resolutionHintFromHeight(int? height) {
    if (height == null || height <= 0) return null;
    if (height >= 2000) return '2160p';
    if (height >= 1400) return '1440p';
    if (height >= 1000) return '1080p';
    if (height >= 700) return '720p';
    if (height >= 480) return '480p';
    return '${height}p';
  }

  static final _naturalChunk = RegExp(r'(\d+|\D+)');

  /// Case-insensitive natural string comparison (`EP2` < `EP10`).
  static int naturalCompare(String a, String b) {
    final ma = _naturalChunk.allMatches(a.toLowerCase()).iterator;
    final mb = _naturalChunk.allMatches(b.toLowerCase()).iterator;
    while (true) {
      final hasA = ma.moveNext();
      final hasB = mb.moveNext();
      if (!hasA && !hasB) return 0;
      if (!hasA) return -1;
      if (!hasB) return 1;
      final sa = ma.current.group(0)!;
      final sb = mb.current.group(0)!;
      final na = int.tryParse(sa);
      final nb = int.tryParse(sb);
      final cmp = (na != null && nb != null)
          ? na.compareTo(nb)
          : sa.compareTo(sb);
      if (cmp != 0) return cmp;
    }
  }

  static List<LibraryScanBatch> buildBatches({
    required String endpointId,
    required String scanSessionId,
    required List<LibraryScanItem> items,
    int chunkSize = 100,
  }) {
    if (chunkSize <= 0) throw ArgumentError('chunkSize must be positive');
    if (items.isEmpty) return const [];
    final batches = <LibraryScanBatch>[];
    for (var i = 0; i < items.length; i += chunkSize) {
      final end = (i + chunkSize).clamp(0, items.length);
      batches.add(
        LibraryScanBatch(
          endpointId: endpointId,
          scanSessionId: scanSessionId,
          items: items.sublist(i, end),
        ),
      );
    }
    return List.unmodifiable(batches);
  }

  static LibraryScanCompletion buildCompletion({
    required String endpointId,
    required String scanSessionId,
    DateTime? finishedAt,
    bool complete = true,
    bool cancelled = false,
  }) =>
      LibraryScanCompletion(
        endpointId: endpointId,
        scanSessionId: scanSessionId,
        finishedAt: (finishedAt ?? DateTime.now()).toUtc(),
        complete: complete,
        cancelled: cancelled,
      );

  static String _safeEpisodeSuffix(String raw) {
    final cleaned = _sanitizeKeyToken(raw);
    if (cleaned != null && _isValidMetadataText('x-$cleaned')) {
      return cleaned;
    }
    return safeHashId(raw);
  }

  static String? _sanitizeKeyToken(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (!RegExp(r'^[a-zA-Z0-9_.:-]+$').hasMatch(trimmed)) return null;
    return trimmed;
  }

  static bool _isValidMetadataText(String value) =>
      isSafeMetadataText(value, forbidUrl: true);
}
