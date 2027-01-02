import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

/// A partial result may carry usable rows. Its completion never authorizes
/// retiring an unseen source or advancing the endpoint's last full scan.
final class RemoteScanResult {
  const RemoteScanResult._(
    this.series,
    this.batches,
    this.completion,
    this.itemCount,
    this.status, {
    this.pendingMissingCount = 0,
    this.confirmedMissingIds = const {},
  });

  final List<LibrarySeriesRecord> series;
  final List<LibraryScanBatch> batches;
  final LibraryScanCompletion completion;
  final int itemCount;
  final ConnectionStatus status;
  final int pendingMissingCount;
  final Set<String> confirmedMissingIds;

  int get videoCount => itemCount;

  /// The catalog must record each seen row, even if its playback hint was
  /// omitted. A new source stays disabled until a scan confirms Direct Play.
  LibraryScanBatch withPriorPlayHints(
    LibraryScanBatch batch,
    Map<SourceItemKey, SourceItemFacts> previous,
  ) {
    LibraryScanItem merge(LibraryScanItem row) {
      if (row.facts.directPlay != null) return row;
      final facts = previous[row.item.key] ?? row.facts;
      return (
        item: row.item,
        metadata: row.metadata,
        facts: SourceItemFacts(
          sourceKey: row.item.key,
          availability: row.facts.availability,
          directPlay: facts.directPlay ?? false,
          container: facts.container,
          videoWidth: facts.videoWidth,
          videoHeight: facts.videoHeight,
          bitrateBps: facts.bitrateBps,
          resolutionHint: facts.resolutionHint,
          fileSizeBytes: facts.fileSizeBytes,
          modifiedAt: facts.modifiedAt,
          etag: facts.etag,
          seasonNumber: row.facts.seasonNumber ?? facts.seasonNumber,
          episodeNumber: row.facts.episodeNumber ?? facts.episodeNumber,
          subtitles: facts.subtitles,
        ),
      );
    }

    return LibraryScanBatch(
      endpointId: completion.endpointId,
      scanSessionId: completion.scanSessionId,
      items: batch.items.map(merge),
    );
  }
}

/// Shared scan batch construction helpers for remote adapters.
///
/// Guarantees:
/// - Never computes 16MiB partial hashes (M2-R02).
/// - Always emits non-numeric [LogicalEpisodeKey]s (M2-R01).
/// - Only writes allowlisted metadata via [EpisodeMetadataPatch] (M2-R03).
/// - Never persists credentials, userinfo, queries, or fragments in locators (M2-R05).
final class RemoteScanBatchBuilder {
  RemoteScanBatchBuilder(this.checkActive);

  final void Function()? checkActive;
  ConnectionStatus _status = ConnectionStatus.ok;
  int _pendingMissingCount = 0;
  Set<String> _confirmedMissingIds = const {};
  bool get complete => _status == ConnectionStatus.ok;

  void incomplete([ConnectionStatus reason = ConnectionStatus.protocolError]) {
    if (complete || _status == ConnectionStatus.protocolError) _status = reason;
  }

  void markPendingMissing(int count) {
    if (count > 0) _pendingMissingCount = count;
  }

  void recordConfirmedMissing(Iterable<String> providerItemIds) {
    _confirmedMissingIds = Set<String>.unmodifiable(providerItemIds);
  }

  /// The two server protocols share the same recursive Items query. A short
  /// page with a promised total is legal. A short page on its own proves no
  /// absence, and a later count cannot repair an earlier gap.
  Future<Iterable<Map<String, Object?>>> collectServerItems(
    Future<Map<String, Object?>?> Function(int offset, int limit) fetch,
  ) async {
    const size = 200;
    final collected = <String, Map<String, Object?>>{};
    int? total;
    var offset = 0;
    while (true) {
      checkActive?.call();
      final body = await fetch(offset, size);
      checkActive?.call();
      if (body == null) {
        incomplete();
        break;
      }
      final items = body['Items'];
      final declared = body['TotalRecordCount'];
      if (items is! List<Object?> ||
          (declared != null && (declared is! int || declared < 0))) {
        incomplete();
        break;
      }
      final start = body['StartIndex'];
      if (declared == null || (offset > 0 && declared != total) ||
          (start != null && (start is! int || start != offset))) {
        incomplete();
      }
      total ??= declared as int?;
      final before = collected.length;
      for (final item in items) {
        if (item is! Map<String, Object?> ||
            item['Id'] is! String || item['Name'] is! String ||
            item['Type'] is! String) {
          incomplete();
          continue;
        }
        final id = item['Id'] as String;
        final type = (item['Type'] as String).toLowerCase();
        if (id.trim().isEmpty || (item['Name'] as String).trim().isEmpty ||
            !const {'series', 'movie', 'episode'}.contains(type) ||
            collected.containsKey(id)) {
          incomplete();
          continue;
        }
        collected[id] = item;
      }
      final overlap = offset > 0 && collected.length - before < items.length;
      offset += items.length;
      if (total != null && collected.length >= total) {
        if (collected.length != total) incomplete();
        break;
      }
      if (overlap || collected.length == before ||
          (total == null && items.length < size) ||
          (total != null && (!complete || offset >= total))) {
        incomplete();
        break;
      }
    }
    return collected.values;
  }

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

  RemoteScanResult build({
    required String endpointId,
    required String scanSessionId,
    required Iterable<LibrarySeriesRecord> series,
    required List<LibraryScanItem> items,
    required int chunkSize,
    required bool wholeEndpoint,
  }) {
    checkActive?.call();
    if (!wholeEndpoint) incomplete();
    return RemoteScanResult._(
      List.unmodifiable(series),
      buildBatches(endpointId: endpointId, scanSessionId: scanSessionId,
          items: items, chunkSize: chunkSize),
      LibraryScanCompletion(
        endpointId: endpointId,
        scanSessionId: scanSessionId,
        finishedAt: DateTime.now().toUtc(),
        complete: complete,
        cancelled: false,
      ),
      items.length,
      _status,
      pendingMissingCount: wholeEndpoint ? _pendingMissingCount : 0,
      confirmedMissingIds: complete ? _confirmedMissingIds : const {},
    );
  }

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
