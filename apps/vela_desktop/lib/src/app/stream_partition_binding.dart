import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../storage/sqlite_library_repository.dart';
import 'multi_source_playback_coordinator.dart';

/// Bridges coordinator stream callbacks to the existing SQLite stream
/// repository without caching a second store or fabricating evidence.
final class StreamPartitionBinding {
  const StreamPartitionBinding({required this.repositoryResolver});

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;

  /// No synchronous trusted asset/binding/timeline evidence exists for
  /// local/NAS/library sources. Weak facts, filenames, hashes and URLs are
  /// never revisions; community identities are supplied by openStreamCandidate.
  StreamIdentity? resolveStreamIdentity(
    LogicalEpisodeKey episode,
    SourceItemRef source,
    SourceItemFacts? facts,
  ) =>
      null;

  Future<StreamPartitionProgress?> readStreamPartition(
    StreamIdentity identity,
  ) async {
    if (identity.isolated) return null;
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      final progress = await repo.readStreamProgress(identity);
      if (progress == null) return null;
      return StreamPartitionProgress(
        positionMs: progress.positionMs,
        durationMs: progress.durationMs,
        watchedMs: progress.watchedMs,
        completed: progress.completed,
        // stream_progress has no recommendNext/eof/paused columns.
        recommendNext: false,
        lastWatchedAt: progress.updatedAt,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> writeStreamPartition(
    StreamIdentity identity,
    StreamPartitionWrite write,
  ) async {
    if (identity.isolated) return;
    if (identity.episode != write.episode ||
        identity.sourceKey != write.source.key) {
      return;
    }
    if (write.positionMs <= 0 &&
        write.watchedMs <= 0 &&
        !write.completed &&
        !write.eof &&
        !write.recommendNext) {
      return;
    }
    final positionMs = write.positionMs < 0 ? 0 : write.positionMs;
    final durationMs = write.durationMs < 0 ? 0 : write.durationMs;
    final watchedMs = write.watchedMs < 0 ? 0 : write.watchedMs;
    final completed = write.completed || write.eof;
    final repo = await _resolveRepository();
    if (repo == null) return;
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        final current = await repo.readStreamProgress(identity);
        if (current != null && write.at.isBefore(current.updatedAt)) return;
        final expectedRevision = current?.revision ?? 0;
        final applied = await repo.writeStreamProgress(
          identity: identity,
          positionMs: positionMs,
          durationMs: durationMs,
          watchedMs: watchedMs,
          completed: completed,
          revision: expectedRevision + 1,
          expectedRevision: expectedRevision,
          updatedAt: write.at,
        );
        if (applied) return;
      }
    } catch (_) {
      // Exact partition persistence must not interrupt closing/failure paths.
    }
  }

  Future<StreamProgress?> readContinueWatching(
    LogicalEpisodeKey episode, {
    SourceItemKey? originalSource,
    String? partKey,
  }) async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      return await repo.readStreamContinueProgress(
        episode,
        originalSource: originalSource,
        partKey: partKey,
      );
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
