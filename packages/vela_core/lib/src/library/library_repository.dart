import '../config/vela_profile_backup.dart';
import '../danmaku/danmaku_binding_cache.dart';
import '../danmaku/offline_danmaku_archive.dart';
import '../media/manual_bangumi_series_binding.dart';
import 'library_records.dart';
import 'media_source_endpoint.dart';
import 'series_preference.dart';
import 'watch_record.dart';

/// A durable operation ID links the repository to the file restore journal.
/// Preserve the validated v1 payload until both participants acknowledge it.
typedef LibraryProfileImport = ({
  String operationId,
  VelaProfileBackup profile,
  LibraryImportPhase phase,
});

enum LibraryImportPhase { prepared, applying, applied, committed, rollingBack }

/// One consistent read view, valid only during the repository callback.
/// All associations are original keys. Apply the override journal on reads.
abstract interface class LibrarySnapshot {
  Future<List<LibrarySeriesRecord>> series();
  Future<List<LibraryEpisodeRecord>> episodes(String seriesCanonicalId);
  Future<List<MediaSourceEndpoint>> endpoints();
  Future<List<SourceItemRef>> sourceItems({String? seriesCanonicalId});
  Future<List<IdentityEvidence>> evidence(SourceItemKey key);
  Future<List<IdentityOverride>> overrides();
  Future<List<LibraryWatchRecord>> watchHistory();
  Future<List<PendingWatchRecord>> pendingWatch();
  Future<List<DanmakuEpisodeBinding>> episodeBindings();
  Future<List<DanmakuSeriesBinding>> seriesBindings();
  Future<Map<String, String>> displayOverrides();
  Future<Map<String, ManualBangumiSeriesBinding>> manualBangumiBindings();
  Future<SeriesPreference?> preference(String seriesCanonicalId);
  Future<List<OfflineDanmakuIndexEntry>> offlineIndex(DanmakuBindingKey key);
  Future<LibraryProfileImport?> pendingImport();
}

/// Atomic writes and read-your-writes on the same snapshot. A null override,
/// binding or preference removes that entry. Journal IDs are never reused.
abstract interface class LibraryTransaction implements LibrarySnapshot {
  Future<void> putSeries(LibrarySeriesRecord series);
  Future<void> putEpisode(LibraryEpisodeRecord episode);
  Future<void> putEndpoint(MediaSourceEndpoint endpoint);
  Future<void> putSourceItem(SourceItemRef item);

  /// Retiring a source preserves its journal, evidence and library progress.
  Future<void> removeEndpoint(String endpointId);
  Future<void> removeSourceItem(SourceItemKey key);

  Future<void> appendEvidence(IdentityEvidence evidence);
  Future<void> appendOverride(IdentityOverride decision);
  Future<void> revertOverride(String overrideId, DateTime at);
  Future<void> putWatch(LibraryWatchRecord watch);
  Future<void> removeWatch(String recordId);
  Future<void> putPendingWatch(PendingWatchRecord record);
  Future<void> setEpisodeBinding(DanmakuBindingKey key, DanmakuEpisodeBinding? value);
  Future<void> setSeriesBinding(String seriesKey, DanmakuSeriesBinding? value);
  Future<void> setDisplayOverride(String key, String? title);
  Future<void> setManualBangumiBinding(String key, ManualBangumiSeriesBinding? value);
  Future<void> setPreference(String seriesCanonicalId, SeriesPreference? value);
  Future<void> putOfflineIndex(OfflineDanmakuIndexEntry entry);
  Future<void> removeOfflineIndex(DanmakuBindingKey key, String sourceId);

  /// Phase 1. Persist validated schema v1 intent without changing live rows.
  /// Reject concurrent operations with a different ID or payload.
  Future<void> prepareImport(String operationId, VelaProfileBackup profile);

  /// Phase 2. Commit the applied marker WITH the restored rows. On recovery,
  /// an applied operation only needs file finalization, never a second merge.
  Future<void> markImportApplied(String operationId);

  /// Clear the intent after file finalization or abort a prepared-only import.
  Future<void> finishImport(String operationId);
}

/// Single persistence boundary. Export v1 history and both binding sets inside
/// one readSnapshot callback. Never hold a transaction open across file I/O.
/// Writes serialize and roll back on callback failure. Repeated close is safe.
abstract interface class LibraryRepository {
  Future<T> readSnapshot<T>(Future<T> Function(LibrarySnapshot view) read);
  Future<T> transaction<T>(Future<T> Function(LibraryTransaction tx) write);
  Future<void> flush();
  Future<void> close();
}
