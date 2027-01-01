import 'package:meta/meta.dart';

import '../media/media_display_info.dart';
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
    this.skippedGapCount = 0,
    this.skippedGapFromEpisode,
    this.skippedGapToEpisode,
  });

  const SeriesPlaybackAction.online({
    required this.state,
    this.label,
    this.progress,
    this.startPositionMs = 0,
    this.remainingMs,
  }) : episode = null,
       candidates = const <SourceItemRef>[],
       reason = null,
       skippedGapCount = 0,
       skippedGapFromEpisode = null,
       skippedGapToEpisode = null;

  final SeriesPlaybackState state;
  final LibraryEpisodeRecord? episode;
  final List<SourceItemRef> candidates;
  final int startPositionMs;
  final String? label;
  final double? progress;
  final int? remainingMs;
  final PlaybackUnavailableReason? reason;

  /// Inclusive missing episode range immediately before the selected row.
  final int skippedGapCount;
  final int? skippedGapFromEpisode;
  final int? skippedGapToEpisode;
  bool get hasUnwatchedGap => skippedGapCount > 0;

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
  // Local and remote scan batches use different special-key separators.
  static bool _isFeature(LibraryEpisodeRecord row) =>
      !row.episodeKey.startsWith('sp_') && !row.episodeKey.startsWith('sp-');

  static bool inferIsMovie({
    required Iterable<LibraryEpisodeRecord> episodes,
    String? seriesTitle,
  }) {
    final features = episodes.where(_isFeature).take(2).toList();
    if (features.length != 1) return false;
    final row = features.single;
    return row.episodeNumber == null && (row.episodeKey.startsWith('movie-') ||
        (row.seasonNumber == null && row.episodeKey.startsWith('ep_')) ||
        MediaTitleSanitizer.hasMovieHint(seriesTitle ?? '') ||
        MediaTitleSanitizer.hasMovieHint(row.title));
  }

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
    final nextSeason = next.seasonNumber ?? 1;
    final n = current.episodeNumber;
    if (n == null || next.episodeNumber == null) return true;
    return (nextSeason == season && next.episodeNumber == n + 1) ||
        (nextSeason == season + 1 &&
            (next.episodeNumber == 1 || next.episodeNumber == n + 1));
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
    final series = episodes.where((e) => e.seriesCanonicalId == resolvedSeriesId).toList();
    // Decide before validating numbers. A malformed feature must not turn
    // the remaining extras into the main program.
    final hasFeatures = series.any(_isFeature);
    final rows = hasFeatures
        ? series.where((e) => _isFeature(e) && (e.seasonNumber ?? 1) > 0 &&
            (e.episodeNumber == null || e.episodeNumber! > 0)).toList()
        : series;
    if (rows.isEmpty) return gap;
    if (isMovie && rows.length != 1) return ambiguous;
    final order = <String, int>{};
    final numbers = <(int, int)>{};
    for (final e in rows) {
      if (!LogicalEpisodeKey.isValid(resolvedSeriesId, e.episodeKey) ||
          order.containsKey(e.episodeKey) ||
          (e.episodeNumber != null &&
              !numbers.add((e.seasonNumber ?? 1, e.episodeNumber!)))) {
        return ambiguous;
      }
      order[e.episodeKey] = order.length;
    }
    final multipleSeasons = rows.any((e) =>
        (e.seasonNumber ?? 1) != (rows.first.seasonNumber ?? 1));
    // Preserve catalog order among unnumbered features.
    rows.sort((a, b) {
      final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
      if (season != 0) return season;
      if (a.episodeNumber == null && b.episodeNumber == null) {
        return order[a.episodeKey]!.compareTo(order[b.episodeKey]!);
      }
      return (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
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
    int? gapFrom;
    int? gapTo;
    final terminalEd = !isMovie && target + 1 < rows.length &&
        rows[target].recommendNext && _isFeature(rows[target]) &&
        rows[target].episodeNumber != null && _adjacent(rows[target], rows[target + 1]) &&
        !_finished(rows[target + 1]);
    if (!isMovie && (_finished(rows[target]) || terminalEd)) {
      if (terminalEd) target++;
      while (target < rows.length && _finished(rows[target])) {
        target++;
      }
      if (target == rows.length) {
        // Reaching the finale out of order does not complete the whole series.
        target = unfinished >= 0 ? unfinished : rows.indexWhere((e) => !_finished(e));
        if (target < 0) {
          return const SeriesPlaybackAction._(SeriesPlaybackState.completed);
        }
      } else {
        final current = rows[target - 1];
        final next = rows[target];
        if (!_adjacent(current, next)) {
          // A season jump alone cannot tell us how many files are missing.
          final reset = (next.seasonNumber ?? 1) > (current.seasonNumber ?? 1) &&
              next.episodeNumber! <= current.episodeNumber!;
          final first = reset ? 1 : current.episodeNumber! + 1;
          final last = next.episodeNumber! - 1;
          if (first <= last) {
            gapFrom = first;
            gapTo = last;
          }
        }
      }
      state = _admitted(rows[target])
          ? SeriesPlaybackState.watching : SeriesPlaybackState.upNext;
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
    final season = row.seasonNumber ?? 1;
    final prefix = multipleSeasons || season >= 2 ? '第 $season 季 · ' : '';
    final title = number == null ? null : '$prefix第 $number 集';
    final percent = ratio == null ? null : '${start * 100 ~/ row.durationMs}%';
    final label = switch (state) {
      SeriesPlaybackState.watching when title == null =>
          percent == null ? '继续观看' : '已看 $percent',
      SeriesPlaybackState.watching => percent == null ? title : '$title · $percent',
      SeriesPlaybackState.upNext => title == null ? '待看下一集' : '待看$title',
      SeriesPlaybackState.movie when done => '已看完',
      SeriesPlaybackState.movie when remaining != null =>
          '剩余 ${(remaining / 60000).ceil()} 分钟',
      _ => null,
    };
    return SeriesPlaybackAction._(state, episode: row, candidates: candidates,
      skippedGapCount: gapFrom == null ? 0 : gapTo! - gapFrom + 1,
      skippedGapFromEpisode: gapFrom, skippedGapToEpisode: gapTo,
      startPositionMs: start, label: label, progress: ratio, remainingMs: remaining,
    );
  }
}
