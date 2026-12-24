import 'package:vela_core/vela_core.dart';

import '../../storage/index.dart' as storage;
import '../stream_package_assignment.dart';
import '../vela_player_controller.dart';
import '../workspace_library_coordinator.dart';
import 'workspace_rule_snapshots.dart';

// Keep the existing value types and enum identities across the UI boundary.
typedef StreamBinding = storage.StreamBinding;
typedef StreamFavorite = storage.StreamFavorite;
typedef StreamPackageAssignmentAction = storage.StreamPackageAssignmentAction;
typedef StreamPackageAssignmentItem = storage.StreamPackageAssignmentItem;
typedef StreamPackageAssignmentState = storage.StreamPackageAssignmentState;
typedef StreamPackageAssignmentTarget = storage.StreamPackageAssignmentTarget;
typedef StreamPackageRevertResult = storage.StreamPackageRevertResult;
typedef StreamPackageStoredItem = storage.StreamPackageStoredItem;
typedef StreamRuleSnapshotSaveOutcome = storage.StreamRuleSnapshotSaveOutcome;
typedef StreamStorageRejected = storage.StreamStorageRejected;

/// One resolved repository per review operation, including its revision check.
final class WorkspacePackageReview {
  WorkspacePackageReview._(this._repo);
  final storage.SqliteLibraryRepository _repo;
  late final assignment = StreamPackageAssignment(repositoryResolver: () async => _repo);

  static WorkspacePackageReview? from(LibraryCatalogRepository? repository) =>
      repository is storage.SqliteLibraryRepository ? WorkspacePackageReview._(repository) : null;

  static Future<WorkspacePackageReview?> open(WorkspaceLibraryCoordinator library) async =>
      from(await library.ensureRepository());

  Future<T> readCatalogSnapshot<T>(Future<T> Function(LibraryCatalogSnapshot) read) =>
      _repo.readCatalogSnapshot(read);

  Future<StreamBinding?> readStreamBinding(String id) => _repo.readStreamBinding(id);
}

WorkspaceRepositoryResolver workspaceRepositoryResolver(VelaPlayerController Function() read) =>
    () async => read().library?.resolveRepository();
Future<String?> readWorkspaceRules(VelaPlayerController controller,
    Future<String?> Function(WorkspaceRepositoryResolver) read) {
  final library = controller.library;
  return library == null ? Future.value() : read(library.resolveRepository);
}

/// Production storage, with the existing UI snapshot codec supplied at the
/// call site. A missing repository keeps rule edits in this instance only.
base class WorkspaceStreamStorage<T> {
  WorkspaceStreamStorage(this._resolveRepository, {
    DateTime Function()? clock,
    required T Function(WorkspaceRepositoryResolver, DateTime Function()) bindSnapshot,
  }) : _clock = clock ?? DateTime.now {
    snapshotBinding = bindSnapshot(_resolveRepository, _clock);
  }

  late final T snapshotBinding;
  final WorkspaceRepositoryResolver _resolveRepository;
  final DateTime Function() _clock;
  String? _memoryRuleSnapshot;

  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async {
    final repo = await _resolveRepository();
    if (repo is! storage.SqliteLibraryRepository) return const <StreamFavorite>[];
    return repo.listStreamFavorites(limit: limit);
  }

  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {
    final repo = await _resolveRepository();
    if (repo is! storage.SqliteLibraryRepository) return;
    await repo.addStreamFavorite(
      workId: workId,
      label: label,
      payload: payload,
      now: _clock(),
    );
  }

  Future<void> removeFavorite(String workId) async {
    final repo = await _resolveRepository();
    if (repo is! storage.SqliteLibraryRepository) return;
    await repo.removeStreamFavorite(workId);
  }

  Future<String?> readSnapshot(Future<String?> Function() read) async {
    final repo = await _resolveRepository();
    if (repo == null) return _memoryRuleSnapshot;
    try {
      return await read();
    } catch (_) {
      return null;
    }
  }

  Future<bool> writeSnapshot(String? normalized, Future<bool> Function(String) write) async {
    if (normalized == null) return false;
    final repo = await _resolveRepository();
    if (repo == null) {
      _memoryRuleSnapshot = normalized;
      return true;
    }
    try {
      return await write(normalized);
    } catch (_) {
      return false;
    }
  }
}
