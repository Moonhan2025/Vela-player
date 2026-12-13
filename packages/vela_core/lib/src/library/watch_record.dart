import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'library_records.dart';

/// The local history row travels with the original flat legacy fields so
/// migration does not discard retry state, thumbnail keys or binding hints.
/// Only VelaProfileBackup.sanitized may turn these into portable rows.
@immutable
final class LibraryWatchRecord {
  LibraryWatchRecord({
    required this.recordId,
    required this.lastOpenedAt,
    required this.lastPositionMs,
    required this.durationMs,
    required this.displayTitle,
    this.sourceKey,
    this.seriesCanonicalId,
    this.episodeKey,
    this.locator,
    Map<String, Object?> metadata = const {},
  }) : metadata = Map.unmodifiable({
    for (final entry in metadata.entries)
      if (_fields.contains(entry.key) &&
          (entry.value is String || entry.value is int))
        entry.key: entry.value,
  });

  static const _fields = {
    'md5', 'partialHash16Mb', 'bangumiSubjectId', 'seriesKey', 'episodeNumber',
    'lastSlot', 'bangumiChineseTitle', 'bangumiCoverUrl', 'thumbnailKey',
    'failureReason', 'nextRetryAt', 'retryCount', 'rejectedBangumiSubjectId',
  };

  /// Stable row key, including when a v1 import has neither locator nor episode.
  final String recordId;
  final SourceItemKey? sourceKey;
  final String? seriesCanonicalId;
  final String? episodeKey;
  final String? locator;
  final String displayTitle;
  final int lastPositionMs;
  final int durationMs;
  final DateTime lastOpenedAt;
  final Map<String, Object?> metadata;

  Map<String, Object?> toHistoryRow() => {
    ...metadata,
    'episodeKey': ?episodeKey,
    'locator': ?locator,
    'displayTitle': displayTitle,
    'lastPositionMs': lastPositionMs,
    'durationMs': durationMs,
    'lastOpenedAt': lastOpenedAt.toIso8601String(),
  };
}

enum PendingWatchStatus { pending, claimed, dismissed }

/// Unresolved historical progress, separate from playable history. Claiming
/// must update the target episode and this status in one transaction.
@immutable
final class PendingWatchRecord {
  PendingWatchRecord({
    required this.watch,
    this.status = PendingWatchStatus.pending,
    this.claimedBy,
  }) {
    if (watch.locator != null || watch.sourceKey != null ||
        (status == PendingWatchStatus.claimed) != (claimedBy != null)) {
      throw ArgumentError('Invalid pending watch association');
    }
  }

  final LibraryWatchRecord watch;
  final PendingWatchStatus status;
  final SourceItemKey? claimedBy;

  /// Read the raw payload before local history validation drops locator-less
  /// rows. A stable fallback time makes interrupted imports repeatable.
  factory PendingWatchRecord.fromLegacy(
    Map<String, Object?> row, {
    required String recordId,
    required DateTime fallbackTime,
  }) {
    if (jsonString(row['locator'])?.trim().isNotEmpty ?? false) {
      throw ArgumentError('Located rows belong in watch history');
    }
    return PendingWatchRecord(
      watch: LibraryWatchRecord(
        recordId: recordId,
        episodeKey: jsonString(row['episodeKey']),
        displayTitle: jsonString(row['displayTitle']) ?? '',
        lastPositionMs: jsonInt(row['lastPositionMs'], minimum: 0) ?? 0,
        durationMs: jsonInt(row['durationMs'], minimum: 0) ?? 0,
        lastOpenedAt: DateTime.tryParse(jsonString(row['lastOpenedAt']) ?? '') ??
            fallbackTime,
        metadata: row,
      ),
    );
  }
}
