import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'library_records.dart';

/// A stream label has exactly one owner. Legacy JSON stores the episode
/// under displayTitle and the work under bangumiChineseTitle. Missing work
/// metadata stays unknown even when an episode label is available.
@immutable
final class StreamWatchTitles {
  StreamWatchTitles({required String? seriesTitle, required String episodeTitle})
      : seriesTitle = (seriesTitle?.trim().isEmpty ?? true) ? null : seriesTitle!.trim(),
        episodeTitle = episodeTitle.trim();

  final String? seriesTitle;
  final String episodeTitle;
}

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
      if (_fields.contains(entry.key) && _isValidMetadataValue(entry.key, entry.value))
        entry.key: entry.value,
  });

  static const _fields = {
    'md5', 'partialHash16Mb', 'bangumiSubjectId', 'seriesKey', 'episodeNumber',
    'lastSlot', 'bangumiChineseTitle', 'bangumiCoverUrl', 'thumbnailKey',
    'failureReason', 'nextRetryAt', 'retryCount', 'rejectedBangumiSubjectId',
    'localFileRevision', 'strongVersionKey', 'versionConfirmationDigests',
  };

  static final _opaqueRevisionPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9:._-]{0,159}$');
  static final _confirmationDigestPattern = RegExp(r'^[a-f0-9]{64}$');

  static bool isValidLocalFileRevision(Object? value) =>
      _isValidOpaqueToken(value);

  static bool isValidStrongVersionKey(Object? value) =>
      _isValidOpaqueToken(value);

  static bool isValidConfirmationDigests(Object? value) {
    if (value is! String || value.isEmpty) return false;
    final parts = value.split(',');
    if (parts.length > 8) return false;
    String? previous;
    for (final part in parts) {
      if (!_confirmationDigestPattern.hasMatch(part)) return false;
      if (previous != null && part.compareTo(previous) <= 0) return false;
      previous = part;
    }
    return true;
  }

  static bool _isValidOpaqueToken(Object? value) {
    if (value is! String) return false;
    if (value.contains('..') ||
        RegExp(r'^[A-Za-z]:').hasMatch(value) ||
        !_opaqueRevisionPattern.hasMatch(value)) {
      return false;
    }
    return true;
  }

  static bool _isValidMetadataValue(String key, Object? value) {
    if (value is! String && value is! int) return false;
    switch (key) {
      case 'localFileRevision':
        return isValidLocalFileRevision(value);
      case 'strongVersionKey':
        return isValidStrongVersionKey(value);
      case 'versionConfirmationDigests':
        return isValidConfirmationDigests(value);
      default:
        return true;
    }
  }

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
