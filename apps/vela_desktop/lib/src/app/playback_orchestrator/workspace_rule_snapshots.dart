import 'package:vela_core/vela_core.dart';

import '../../storage/index.dart' as storage;

typedef WorkspaceRepositoryResolver = Future<LibraryM4Repository?> Function();
typedef StreamRuleSnapshot = storage.StreamRuleSnapshot;
typedef StreamRuleSnapshotSaveResult = storage.StreamRuleSnapshotSaveResult;

// Keep the repository identity stable for snapshot conflicts and cache invalidation.
// Only the two rule operations need desktop-specific storage.
extension type WorkspaceRuleSnapshots._(storage.SqliteLibraryRepository _repository) implements Object {
  static WorkspaceRuleSnapshots? from(LibraryM4Repository? repository) =>
      repository is storage.SqliteLibraryRepository ? WorkspaceRuleSnapshots._(repository) : null;

  Future<StreamRuleSnapshot?> latestStreamRuleSnapshot(String scope) =>
      _repository.latestStreamRuleSnapshot(scope);

  Future<StreamRuleSnapshotSaveResult> compareAndSaveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot, {
    required String? expectedSnapshotId,
  }) => _repository.compareAndSaveStreamRuleSnapshot(
    snapshot, expectedSnapshotId: expectedSnapshotId,
  );
}
