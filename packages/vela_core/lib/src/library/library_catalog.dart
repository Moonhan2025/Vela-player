import 'package:meta/meta.dart';

import '../danmaku/danmaku_binding_cache.dart';
import '../danmaku/offline_danmaku_archive.dart';
import '../media/media_source.dart';
import 'effective_watch.dart';
import 'library_records.dart';
import 'library_repository.dart';
import 'media_source_endpoint.dart';
import 'series_preference.dart';

enum LibrarySeriesOrder { title, lastWatched, recentlyAdded }

@immutable
final class LibrarySeriesQuery {
  LibrarySeriesQuery({
    this.search = '',
    this.endpointId,
    this.protocol,
    this.order = LibrarySeriesOrder.title,
    this.offset = 0,
    this.limit = 50,
  }) {
    if (offset < 0 || limit <= 0) throw ArgumentError('Invalid library page');
  }

  final String search;
  final String? endpointId;
  final MediaSourceProtocol? protocol;
  final LibrarySeriesOrder order;
  final int offset;
  final int limit;
}

/// Unique resolved series, with canonical ID as the final sort tie-breaker.
@immutable
final class LibrarySeriesPage {
  LibrarySeriesPage({required Iterable<LibrarySeriesRecord> items, this.nextOffset})
      : items = List.unmodifiable(items);

  final List<LibrarySeriesRecord> items;
  final int? nextOffset;
  bool get hasMore => nextOffset != null;
}

/// The complete scan write allowlist. Null means preserve. No history,
/// completion, watch timestamp, revision, preferences or manual overrides.
@immutable
final class EpisodeMetadataPatch {
  EpisodeMetadataPatch({
    required this.seriesCanonicalId,
    required this.episodeKey,
    this.title,
    this.seasonNumber,
    this.episodeNumber,
    this.durationMs,
  }) {
    if (!LogicalEpisodeKey.isValid(seriesCanonicalId, episodeKey) ||
        (durationMs ?? 0) < 0 || (seasonNumber ?? 0) < 0 || (episodeNumber ?? 0) < 0) {
      throw ArgumentError('Invalid episode metadata');
    }
    validateSourceMetadata([title]);
  }

  final String seriesCanonicalId;
  final String episodeKey;
  final String? title;
  final int? seasonNumber;
  final int? episodeNumber;
  final int? durationMs;
}

typedef LibraryScanItem = ({
  SourceItemRef item,
  SourceItemFacts facts,
  EpisodeMetadataPatch? metadata,
});

/// A bounded chunk from one scan. The base association remains original even
/// when a manual merge or split projects this item into a different series.
@immutable
final class LibraryScanBatch {
  LibraryScanBatch({
    required this.endpointId,
    required this.scanSessionId,
    required Iterable<LibraryScanItem> items,
  }) : items = List.unmodifiable(items) {
    validateSourceMetadata([endpointId, scanSessionId]);
    final seen = <SourceItemKey>{};
    for (final row in this.items) {
      final item = row.item;
      final patch = row.metadata;
      validateSourceMetadata(
        [item.seriesCanonicalId, item.episodeKey],
        publicLocator: item.kind == MediaSourceKind.localFile ? null : item.locator,
      );
      if (item.endpointId != endpointId || item.key != row.facts.sourceKey ||
          (item.episodeKey != null && !LogicalEpisodeKey.isValid(
            item.seriesCanonicalId ?? '', item.episodeKey!,
          )) ||
          !seen.add(item.key) || (patch != null &&
              (item.seriesCanonicalId != patch.seriesCanonicalId ||
               item.episodeKey != patch.episodeKey))) {
        throw ArgumentError('Inconsistent scan item');
      }
    }
  }

  final String endpointId;
  final String scanSessionId;
  final List<LibraryScanItem> items;
}

@immutable
final class LibraryScanCompletion {
  LibraryScanCompletion({
    required this.endpointId,
    required this.scanSessionId,
    required this.finishedAt,
    required this.complete,
    required this.cancelled,
  }) {
    validateSourceMetadata([endpointId, scanSessionId]);
  }

  final String endpointId;
  final String scanSessionId;
  final DateTime finishedAt;
  final bool complete;
  final bool cancelled;
  bool get mayMarkMissing => complete && !cancelled;
}

/// Only admitted viewing may refresh history. Never infer watchedMs from seek
/// position, even when explicitly finishing a session.
@immutable
final class ProgressCommit {
  ProgressCommit({
    required this.episode,
    required this.positionMs,
    required this.durationMs,
    required this.watchedMs,
    required this.revision,
    required this.updatedAt,
    this.inCredits = false,
    this.eof = false,
  }) {
    if (positionMs < 0 || revision <= 0 ||
        !EffectiveWatchPolicy.eligible(watchedMs: watchedMs, durationMs: durationMs)) {
      throw ArgumentError('Invalid or ineligible progress');
    }
  }

  final LogicalEpisodeKey episode;
  final int positionMs;
  final int durationMs;
  final int watchedMs;
  final int revision;
  final DateTime updatedAt;
  final bool inCredits;
  final bool eof;

  bool get completed => EffectiveWatchPolicy.completed(
    positionMs: positionMs, durationMs: durationMs, inCredits: inCredits, eof: eof,
  );
}

/// Durable outbox entry. No locator, headers or session credentials.
/// Use the same payload for retries and live delivery.
@immutable
final class PendingPlaybackReport {
  PendingPlaybackReport({
    required this.reportKey,
    required this.endpointId,
    required this.providerItemId,
    required this.seriesCanonicalId,
    required this.episodeKey,
    required this.event,
    required this.positionMs,
    required this.durationMs,
    required this.played,
    required this.revision,
    required this.updatedAt,
    DateTime? createdAt,
    this.paused = false,
  }) : createdAt = createdAt ?? updatedAt {
    validateSourceMetadata([reportKey, endpointId, providerItemId, seriesCanonicalId, episodeKey]);
    if (!LogicalEpisodeKey.isValid(seriesCanonicalId, episodeKey) ||
        revision <= 0 || positionMs < 0) {
      throw ArgumentError('Invalid playback report');
    }
  }

  final String reportKey;
  final String endpointId;
  final String providerItemId;
  final String seriesCanonicalId;
  final String episodeKey;
  final PlaybackReportEvent event;
  final int positionMs;
  final int durationMs;
  final bool played;
  final bool paused;
  final int revision;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool canAcknowledge(String key, int ackedRevision) =>
      key == reportKey && revision <= ackedRevision;
}

typedef PlaybackReportPayload = PendingPlaybackReport;

/// Reads share the M1 callback lifetime and manualBangumiBindings(). Project
/// effective IDs for lookup only and keep every original row available for undo.
abstract interface class LibraryCatalogSnapshot implements LibrarySnapshot {
  Future<LibrarySeriesPage> querySeries(LibrarySeriesQuery query);
  Future<List<SourceItemRef>> sourcesForEpisode(String seriesCanonicalId, String episodeKey);
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(Iterable<SourceItemKey> keys);
  Future<List<PendingPlaybackReport>> pendingPlaybackReports({String? endpointId});
  Future<SeriesPreference?> resolvedPreference(String seriesCanonicalId);
}

abstract interface class LibraryCatalogTransaction
    implements LibraryCatalogSnapshot, LibraryTransaction {
  Future<void> applyScanBatch(LibraryScanBatch batch);

  /// Mark unseen items missing only for the current complete, uncancelled scan.
  Future<void> finishScan(LibraryScanCompletion completion);
  Future<void> patchEpisodeMetadata(EpisodeMetadataPatch patch);

  /// Accept strictly increasing revisions per logical episode. Queue delivery
  /// in this same transaction and perform network I/O only after commit.
  Future<void> commitProgress(ProgressCommit commit);

  /// Replace only with a strictly newer revision of this report key.
  Future<void> putPendingPlaybackReport(PendingPlaybackReport report);

  /// Atomically delete only matching rows with revision <= ackedRevision.
  Future<void> ackPendingPlaybackReport(String reportKey, int ackedRevision);
}

abstract interface class LibraryCatalogRepository implements LibraryRepository {
  Future<T> readCatalogSnapshot<T>(Future<T> Function(LibraryCatalogSnapshot view) read);
  Future<T> catalogTransaction<T>(Future<T> Function(LibraryCatalogTransaction tx) write);
}

/// Optional M3 snapshot extension for batch preference/archive reads and
/// crash-recoverable five-phase import journals.
abstract interface class LibraryM3Snapshot implements LibraryCatalogSnapshot {
  Future<Map<String, SeriesPreference>> allPreferences();
  Future<List<OfflineDanmakuIndexEntry>> allOfflineIndexEntries();
  Future<String?> pendingImportRollbackSnapshot(String operationId);
}

/// Optional M3 write transaction extension for offline archive lifecycle and
/// five-phase atomic profile restore journals.
abstract interface class LibraryM3Transaction
    implements LibraryM3Snapshot, LibraryCatalogTransaction {
  Future<void> touchOfflineIndex(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  );
  Future<int> clearOfflineIndex({
    Set<String> protectedSha256 = const <String>{},
  });
  Future<void> updateImportPhase(
    String operationId,
    LibraryImportPhase phase, {
    String? rollbackSnapshotJson,
  });
}

/// Optional M3 repository extension unified with [LibraryCatalogRepository].
abstract interface class LibraryM3Repository
    implements LibraryCatalogRepository {
  Future<T> readM3Snapshot<T>(
    Future<T> Function(LibraryM3Snapshot view) read,
  );
  Future<T> m3Transaction<T>(
    Future<T> Function(LibraryM3Transaction tx) write,
  );
}

/// Optional bulk reads. Shared IDs count distinct resolved series and exclude
/// manual bindings. Map keys are Bangumi IDs, values are resolved series IDs.
abstract interface class LibraryM4Snapshot implements LibraryM3Snapshot {
  Future<List<LibraryEpisodeRecord>> allEpisodes();
  Future<Map<String, List<String>>> findSharedAutoBangumiIds({
    int minSeriesCount = 3,
  });
}

/// Auto metadata changes must preserve manual bindings, display overrides,
/// episode identity and watch progress. Reset only fields owned by auto matching.
abstract interface class LibraryM4Transaction
    implements LibraryM4Snapshot, LibraryM3Transaction {
  Future<bool> patchAutoMatchedSeriesMetadata({
    required String seriesCanonicalId,
    required String displayTitle,
    String? originalTitle,
    String? coverUri,
    int? bangumiId,
    Iterable<String> aliases = const [],
    required DateTime updatedAt,
  });

  Future<int> resetAutoMatchedBangumiMetadata({required DateTime updatedAt});
}

/// Optional local maintenance. A normal open only checks the classifier
/// revision. Explicit scans and resets also repair restored older rows.
/// Confirmed official sort numbers are sparse when recap episodes are hidden.
typedef ChapterMove = ({SourceItemRef source, int? sort, String chapter});

abstract interface class ChapterGroupMaintenance {
  Future<bool> applyChapterGroup({
    required List<ChapterMove> moves,
    required int season,
    required String title,
    required String original,
    required String? poster,
    required int subject,
    required bool Function() valid,
  });
}

abstract interface class LocalLibraryMaintenance {
  Future<bool> reclassifyLocalLibrary({bool force = false, bool resetAll = false});
}

abstract interface class LibraryM4Repository implements LibraryM3Repository {
  Future<T> readM4Snapshot<T>(Future<T> Function(LibraryM4Snapshot view) read);
  Future<T> m4Transaction<T>(Future<T> Function(LibraryM4Transaction tx) write);
}
