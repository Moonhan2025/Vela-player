import 'package:meta/meta.dart';

import 'effective_watch.dart';
import 'library_records.dart';
import 'source_selection.dart';

enum SeriesPlaybackState { unwatched, watching, upNext, completed, movie, unavailable }
enum SeriesPlaybackActionKind { play, openDrawer, unavailable }
enum PlaybackUnavailableReason { missingEpisode, noPlayableSource, ambiguousEpisode }

@immutable
final class SeriesPlaybackAction {
  const SeriesPlaybackAction._(
    this.state, {
    this.episode,
    this.candidates = const [],
    this.startPositionMs = 0,
    this.label,
    this.progress,
    this.remainingMs,
    this.reason,
  });

  final SeriesPlaybackState state;
  final LibraryEpisodeRecord? episode;
  final List<SourceItemRef> candidates;
  final int startPositionMs;
  final String? label;
  final double? progress;
  final int? remainingMs;
  final PlaybackUnavailableReason? reason;

  SeriesPlaybackActionKind get kind => switch (state) {
    SeriesPlaybackState.completed => SeriesPlaybackActionKind.openDrawer,
    SeriesPlaybackState.unavailable => SeriesPlaybackActionKind.unavailable,
    _ => SeriesPlaybackActionKind.play,
  };

  bool get showProgressBar => progress != null;
  bool get showInContinueWatching => state == SeriesPlaybackState.watching ||
      state == SeriesPlaybackState.upNext ||
      (state == SeriesPlaybackState.movie &&
          SeriesPlaybackActionResolver._admitted(episode!));
}

/// Input rows are the catalog's resolved projection, one per logical episode.
/// A movie has one feature. Regular episode numbers are for ordering only.
abstract final class SeriesPlaybackActionResolver {
  static bool _admitted(LibraryEpisodeRecord row) =>
      (row.completed || row.lastPositionMs > 0 || row.lastWatchedAt != null) &&
      (row.watchedMs == null || EffectiveWatchPolicy.eligible(
        watchedMs: row.watchedMs!, durationMs: row.durationMs,
      ));

  static bool _finished(LibraryEpisodeRecord row) => _admitted(row) &&
      (row.completed || EffectiveWatchPolicy.completed(
        positionMs: row.lastPositionMs, durationMs: row.durationMs,
      ));

  static bool _adjacent(LibraryEpisodeRecord current, LibraryEpisodeRecord next) {
    final season = current.seasonNumber ?? 1;
    return (next.seasonNumber ?? 1) == season
        ? next.episodeNumber == current.episodeNumber! + 1
        : next.seasonNumber == season + 1 && next.episodeNumber == 1;
  }

  static SeriesPlaybackAction resolve({
    required String resolvedSeriesId,
    required Iterable<LibraryEpisodeRecord> episodes,
    required Iterable<SourceItemRef> sources,
    required SourceSelectionPolicy selection,
    bool isMovie = false,
  }) {
    const gap = SeriesPlaybackAction._(
      SeriesPlaybackState.unavailable, reason: PlaybackUnavailableReason.missingEpisode,
    );
    const ambiguous = SeriesPlaybackAction._(
      SeriesPlaybackState.unavailable, reason: PlaybackUnavailableReason.ambiguousEpisode,
    );
    final rows = episodes.where((e) => e.seriesCanonicalId == resolvedSeriesId &&
        (isMovie || ((e.episodeNumber ?? 0) > 0 && (e.seasonNumber ?? 1) > 0)))
        .toList();
    if (rows.isEmpty) return gap;
    if (isMovie && rows.length != 1) return ambiguous;
    final keys = <String>{};
    final numbers = <(int, int)>{};
    for (final e in rows) {
      if (!LogicalEpisodeKey.isValid(resolvedSeriesId, e.episodeKey) ||
          !keys.add(e.episodeKey) ||
          !numbers.add((e.seasonNumber ?? 1, e.episodeNumber ?? 0))) {
        return ambiguous;
      }
    }
    rows.sort((a, b) {
      final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
      return season != 0 ? season : (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
    });

    var latest = -1;
    var unfinished = -1;
    DateTime? lastWatch;
    DateTime? lastUnfinished;
    for (var i = 0; i < rows.length; i++) {
      final e = rows[i];
      final time = e.lastWatchedAt ?? e.updatedAt;
      if (!_admitted(e)) continue;
      if (lastWatch == null || !time.isBefore(lastWatch)) {
        latest = i;
        lastWatch = time;
      }
      if (!_finished(e) && (lastUnfinished == null || !time.isBefore(lastUnfinished))) {
        unfinished = i;
        lastUnfinished = time;
      }
    }

    var target = latest < 0 ? 0 : latest;
    var state = isMovie ? SeriesPlaybackState.movie : latest < 0
        ? SeriesPlaybackState.unwatched : SeriesPlaybackState.watching;
    if (!isMovie) {
      if (latest < 0 && rows.first.episodeNumber != 1) return gap;
      while (_finished(rows[target])) {
        final current = rows[target++];
        if (target == rows.length) {
          // Reaching the finale out of order does not complete the whole series.
          if (rows.first.episodeNumber != 1) return gap;
          for (var i = 1; i < rows.length; i++) {
            if (!_adjacent(rows[i - 1], rows[i])) return gap;
          }
          target = unfinished >= 0 ? unfinished : rows.indexWhere((e) => !_finished(e));
          if (target < 0) {
            return const SeriesPlaybackAction._(SeriesPlaybackState.completed);
          }
        } else if (!_adjacent(current, rows[target])) {
          return gap;
        }
        state = _admitted(rows[target])
            ? SeriesPlaybackState.watching : SeriesPlaybackState.upNext;
      }
    }
    final row = rows[target];
    final key = LogicalEpisodeKey(resolvedSeriesId, row.episodeKey);
    final candidates = selection.candidates(key, sources);
    if (candidates.isEmpty) {
      return SeriesPlaybackAction._(SeriesPlaybackState.unavailable,
        episode: row, reason: PlaybackUnavailableReason.noPlayableSource,
      );
    }
    final done = _finished(row);
    final resume = _admitted(row) && !done;
    final start = resume ? row.lastPositionMs : 0;
    final ratio = resume && row.durationMs > 0 ? start / row.durationMs : null;
    final remaining = isMovie && row.durationMs > 0 && !done ? row.durationMs - start : null;
    final number = row.episodeNumber;
    final label = switch (state) {
      SeriesPlaybackState.watching => ratio == null
          ? '第 $number 集' : '第 $number 集 · ${start * 100 ~/ row.durationMs}%',
      SeriesPlaybackState.upNext => '待看第 $number 集',
      SeriesPlaybackState.movie when done => '已看完',
      SeriesPlaybackState.movie when remaining != null =>
          '剩余 ${(remaining / 60000).ceil()} 分钟',
      _ => null,
    };
    return SeriesPlaybackAction._(state, episode: row, candidates: candidates,
      startPositionMs: start, label: label, progress: ratio, remainingMs: remaining,
    );
  }
}
