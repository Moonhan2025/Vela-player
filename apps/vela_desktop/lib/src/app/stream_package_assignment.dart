import '../storage/sqlite_library_repository.dart';

/// Pure application input for one whole-package or single-item correction.
/// It carries only stable IDs and targets; locators/paths/URLs stay outside
/// persistence and are never used as keys.
final class StreamPackageAssignmentInput {
  StreamPackageAssignmentInput({
    required String packageId,
    required String workId,
    required this.expectedRevision,
    required List<StreamPackageAssignmentItem> items,
    this.at,
    this.fault,
  })  : packageId = packageId.trim(),
        workId = workId.trim(),
        items = List<StreamPackageAssignmentItem>.unmodifiable(items);

  final String packageId;
  final String workId;
  final int expectedRevision;
  final List<StreamPackageAssignmentItem> items;
  final DateTime? at;
  final StreamPackageAssignmentFault? fault;

  StreamPackageCommitRequest toRequest() => StreamPackageCommitRequest(
        packageId: packageId,
        workId: workId,
        expectedRevision: expectedRevision,
        items: items,
        at: at,
        fault: fault,
      );
}

final class StreamPackageAssignmentRevertInput {
  StreamPackageAssignmentRevertInput({
    required String packageId,
    required String workId,
    required this.revision,
    required this.baseRevision,
    this.at,
  })  : packageId = packageId.trim(),
        workId = workId.trim();

  final String packageId;
  final String workId;
  final int revision;
  final int baseRevision;
  final DateTime? at;

  StreamPackageRevertRequest toRequest() => StreamPackageRevertRequest(
        packageId: packageId,
        workId: workId,
        revision: revision,
        baseRevision: baseRevision,
        at: at,
      );
}

/// Stateless bridge from pure application inputs to the existing SQLite
/// repository package transaction layer. No second store or cache is created.
final class StreamPackageAssignment {
  const StreamPackageAssignment({required this.repositoryResolver});

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;

  Future<StreamPackageCommitResult> commit(
    StreamPackageAssignmentInput input,
  ) async {
    final repo = await _resolveRepository();
    if (repo == null) {
      throw StateError('Package assignment repository unavailable');
    }
    return repo.commitStreamPackageAssignment(input.toRequest());
  }

  Future<StreamPackageCommitResult> correctItem({
    required String packageId,
    required String workId,
    required int expectedRevision,
    required StreamPackageAssignmentItem item,
    DateTime? at,
    StreamPackageAssignmentFault? fault,
  }) =>
      commit(
        StreamPackageAssignmentInput(
          packageId: packageId,
          workId: workId,
          expectedRevision: expectedRevision,
          items: <StreamPackageAssignmentItem>[item],
          at: at,
          fault: fault,
        ),
      );

  Future<StreamPackageRevertResult> revert(
    StreamPackageAssignmentRevertInput input,
  ) async {
    final repo = await _resolveRepository();
    if (repo == null) {
      throw StateError('Package assignment repository unavailable');
    }
    return repo.revertStreamPackageAssignment(input.toRequest());
  }

  Future<StreamPackageAssignmentState?> read({
    required String packageId,
    required String workId,
  }) async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      return await repo.readStreamPackageAssignment(packageId, workId);
    } catch (_) {
      return null;
    }
  }

  Future<SqliteLibraryRepository?> _resolveRepository() async {
    try {
      return await repositoryResolver();
    } catch (_) {
      return null;
    }
  }
}
