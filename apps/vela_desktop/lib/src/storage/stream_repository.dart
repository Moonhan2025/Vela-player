import 'package:vela_core/vela_core.dart';

import 'sqlite_library_repository.dart' show SqliteLibraryRepository;
import 'stream_repository/binding_queries.dart';
import 'stream_repository/database.dart';
import 'stream_repository/favorite_queries.dart';
import 'stream_repository/models.dart';
import 'stream_repository/package_models.dart';
import 'stream_repository/package_queries.dart';
import 'stream_repository/progress_queries.dart';
import 'stream_repository/snapshot_queries.dart';

export 'stream_repository/models.dart';
export 'stream_repository/package_models.dart'
    hide streamPackageKeyToken, streamPackageMap;
export 'stream_repository/validation.dart' show StreamStorageRejected;

// Only the typed operations below are accessible through the host. The raw
// SQL callbacks stay inside the query implementations.
final class StreamQueries {
  StreamQueries(StreamDatabase db)
    : _progress = ProgressQueries(db),
      _binding = BindingQueries(db),
      _snapshot = SnapshotQueries(db),
      _favorite = FavoriteQueries(db),
      _package = PackageQueries(db);

  final ProgressQueries _progress;
  final BindingQueries _binding;
  final SnapshotQueries _snapshot;
  final FavoriteQueries _favorite;
  final PackageQueries _package;
}

extension StreamLibraryRepository on SqliteLibraryRepository {
  Future<StreamProgress?> readStreamProgress(StreamIdentity identity) =>
      streamQueries._progress.readStreamProgress(identity);

  Future<bool> writeStreamProgress({
    required StreamIdentity identity,
    required int positionMs,
    required int durationMs,
    required int watchedMs,
    required bool completed,
    required int revision,
    required int expectedRevision,
    required DateTime updatedAt,
  }) => streamQueries._progress.writeStreamProgress(
    identity: identity,
    positionMs: positionMs,
    durationMs: durationMs,
    watchedMs: watchedMs,
    completed: completed,
    revision: revision,
    expectedRevision: expectedRevision,
    updatedAt: updatedAt,
  );

  Future<StreamProgress?> resumeStreamProgressForWork(
    String workId, {
    String? chapterKey,
    String? partKey,
  }) => streamQueries._progress.resumeStreamProgressForWork(
    workId,
    chapterKey: chapterKey,
    partKey: partKey,
  );

  Future<StreamProgress?> readStreamContinueProgress(
    LogicalEpisodeKey episode, {
    SourceItemKey? originalSource,
    String? partKey,
  }) => streamQueries._progress.readStreamContinueProgress(
    episode,
    originalSource: originalSource,
    partKey: partKey,
  );

  Future<List<StreamProgress>> listRecentStreamProgress({
    int limit = 50,
    int offset = 0,
    bool continuableOnly = true,
  }) => streamQueries._progress.listRecentStreamProgress(
    limit: limit,
    offset: offset,
    continuableOnly: continuableOnly,
  );

  int get streamProgressWorkReadCount => streamQueries._progress.workReads;

  Future<List<StreamProgress>> listStreamProgressForWorks(Set<String> ids) =>
      streamQueries._progress.listStreamProgressForWorks(ids);

  Future<List<StreamProgress>> listStreamProgressForWork(
    String workId, {
    String? chapterKey,
    int limit = 200,
    int offset = 0,
    bool continuableOnly = true,
  }) => streamQueries._progress.listStreamProgressForWork(
    workId,
    chapterKey: chapterKey,
    limit: limit,
    offset: offset,
    continuableOnly: continuableOnly,
  );

  Future<StreamBindingAppendResult> appendStreamBinding(
    StreamBinding binding,
  ) => streamQueries._binding.appendStreamBinding(binding);

  Future<bool> revokeStreamBinding(String bindingId, {required DateTime at}) =>
      streamQueries._binding.revokeStreamBinding(bindingId, at: at);

  Future<StreamBinding?> reviseStreamBindingEvidence(
    String bindingId, {
    required String evidenceKind,
    String evidenceRef = '',
    Map<String, Object?> evidence = const <String, Object?>{},
    required DateTime updatedAt,
  }) => streamQueries._binding.reviseStreamBindingEvidence(
    bindingId,
    evidenceKind: evidenceKind,
    evidenceRef: evidenceRef,
    evidence: evidence,
    updatedAt: updatedAt,
  );

  Future<StreamBinding?> readStreamBinding(String bindingId) =>
      streamQueries._binding.readStreamBinding(bindingId);

  Future<List<StreamBinding>> readStreamBindingsForResource(
    String resourceId,
    String resourceRevision, {
    bool includeRetired = false,
  }) => streamQueries._binding.readStreamBindingsForResource(
    resourceId,
    resourceRevision,
    includeRetired: includeRetired,
  );

  Future<List<StreamBinding>> readStreamBindingsForChapter(
    String workId,
    String chapterKey, {
    String? partKey,
    bool includeRetired = false,
  }) => streamQueries._binding.readStreamBindingsForChapter(
    workId,
    chapterKey,
    partKey: partKey,
    includeRetired: includeRetired,
  );

  Future<StreamRuleSnapshotSaveResult> saveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot,
  ) => streamQueries._snapshot.saveStreamRuleSnapshot(snapshot);

  Future<StreamRuleSnapshotSaveResult> compareAndSaveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot, {
    required String? expectedSnapshotId,
    StreamRuleSnapshotFault? fault,
  }) => streamQueries._snapshot.compareAndSaveStreamRuleSnapshot(
    snapshot,
    expectedSnapshotId: expectedSnapshotId,
    fault: fault,
  );

  Future<StreamRuleSnapshot?> readStreamRuleSnapshot(
    String scopeKey,
    String snapshotId,
  ) => streamQueries._snapshot.readStreamRuleSnapshot(scopeKey, snapshotId);

  Future<StreamRuleSnapshot?> latestStreamRuleSnapshot(String scopeKey) =>
      streamQueries._snapshot.latestStreamRuleSnapshot(scopeKey);

  Future<List<StreamRuleSnapshot>> listStreamRuleSnapshots(
    String scopeKey, {
    int limit = 100,
  }) => streamQueries._snapshot.listStreamRuleSnapshots(scopeKey, limit: limit);

  Future<int> rollbackStreamRuleSnapshots(
    String scopeKey, {
    required String toSnapshotId,
  }) => streamQueries._snapshot.rollbackStreamRuleSnapshots(
    scopeKey,
    toSnapshotId: toSnapshotId,
  );

  Future<StreamFavorite> addStreamFavorite({
    required String workId,
    String chapterKey = '',
    String? favoriteId,
    String label = '',
    Map<String, Object?> payload = const <String, Object?>{},
    DateTime? now,
  }) => streamQueries._favorite.addStreamFavorite(
    workId: workId,
    chapterKey: chapterKey,
    favoriteId: favoriteId,
    label: label,
    payload: payload,
    now: now,
  );

  Future<bool> removeStreamFavorite(String workId, {String chapterKey = ''}) =>
      streamQueries._favorite.removeStreamFavorite(
        workId,
        chapterKey: chapterKey,
      );

  Future<StreamFavorite?> readStreamFavorite(
    String workId, {
    String chapterKey = '',
  }) => streamQueries._favorite.readStreamFavorite(
    workId,
    chapterKey: chapterKey,
  );

  Future<List<StreamFavorite>> listStreamFavorites({int limit = 100}) =>
      streamQueries._favorite.listStreamFavorites(limit: limit);
}

extension StreamPackageAssignmentRepository on SqliteLibraryRepository {
  Future<StreamPackageCommitResult> commitStreamPackageAssignment(
    StreamPackageCommitRequest request,
  ) => streamQueries._package.commitStreamPackageAssignment(request);

  Future<StreamPackageCommitResult> correctStreamPackageItem({
    required String packageId,
    required String workId,
    required int expectedRevision,
    required StreamPackageAssignmentItem item,
    DateTime? at,
    StreamPackageAssignmentFault? fault,
  }) => streamQueries._package.correctStreamPackageItem(
    packageId: packageId,
    workId: workId,
    expectedRevision: expectedRevision,
    item: item,
    at: at,
    fault: fault,
  );

  Future<StreamPackageRevertResult> revertStreamPackageAssignment(
    StreamPackageRevertRequest request,
  ) => streamQueries._package.revertStreamPackageAssignment(request);

  Future<StreamPackageAssignmentState?> readStreamPackageAssignment(
    String packageId,
    String workId,
  ) => streamQueries._package.readStreamPackageAssignment(packageId, workId);
}
