import '../playback/chapter_model.dart';
import '../playback/player_backend.dart';
import 'library_records.dart';

enum PlaybackReportEvent { playing, progress, stopped }

abstract final class EffectiveWatchPolicy {
  /// force requests a flush, never permission to bypass admission.
  static bool eligible({
    required int watchedMs,
    required int durationMs,
    bool force = false,
  }) => watchedMs >= 30000 ||
      (durationMs > 0 && watchedMs >= (durationMs - 1) ~/ 50 + 1);

  static bool completed({
    required int positionMs,
    required int durationMs,
    bool inCredits = false,
    bool eof = false,
  }) => eof || (durationMs > 0 && positionMs >= durationMs);

  /// Only a terminal, plausibly timed ED can advance the home card.
  /// Any chapter after it, including an unlabelled scene, keeps this episode.
  static bool recommendNext({
    required List<MediaChapter> chapters,
    required int positionMs,
    required int durationMs,
  }) {
    if (durationMs < 300000 || durationMs > 3600000 || chapters.isEmpty) {
      return false;
    }
    final ed = chapters.last;
    final start = ed.start.inMilliseconds;
    return ed.kind == ChapterSegmentKind.ending &&
        start * 4 >= durationMs * 3 &&
        durationMs - start >= 15000 &&
        durationMs - start <= 180000 &&
        (ed.end == null || ed.end!.inMilliseconds >= durationMs) &&
        positionMs >= start && positionMs < durationMs;
  }
}

/// One tracker per logical episode and viewing session. Feed a monotonic clock
/// and all transport transitions. Signal seeks (including restore) explicitly.
/// A position change alone never advances the watch clock.
final class EffectiveWatchTracker {
  EffectiveWatchTracker(this.episode);

  final LogicalEpisodeKey episode;
  int _watchedMs = 0;
  int get watchedMs => _watchedMs;
  int? _previousMs;
  PlaybackStatus? _status;
  int _positionMs = 0;
  int _durationMs = 0;
  int _lastReportMs = 0;
  bool _started = false;
  bool _paused = false;
  bool _closed = false;

  bool eligible({bool force = false}) => EffectiveWatchPolicy.eligible(
    watchedMs: watchedMs, durationMs: _durationMs, force: force,
  );

  /// Retain time, but never bridge two sources with one measured interval.
  void switchSource(LogicalEpisodeKey next) {
    if (next != episode || _closed) throw StateError('Different or closed session');
    _previousMs = null;
    _status = null;
  }

  /// Returned events are ordered. Persist admitted progress and pending events
  /// together before attempting delivery. EOF can cross the gate on its last tick.
  List<PlaybackReportEvent> sample({
    required int elapsedMs,
    required PlaybackState state,
    bool discontinuity = false,
  }) {
    if (_closed) return const [];
    final previous = _previousMs;
    if (elapsedMs < 0 || (previous != null && elapsedMs < previous)) {
      throw ArgumentError('Non-monotonic playback clock');
    }
    final eof = state.status == PlaybackStatus.completed;
    final position = state.position.inMilliseconds;
    if (previous != null && _status == PlaybackStatus.playing &&
        (state.isPlaying || eof) && !discontinuity && position > _positionMs) {
      final delta = elapsedMs - previous;
      // Ignore implausible forward jumps even if a seek notification was lost.
      final advanced = position - _positionMs;
      if (state.rate.isFinite && state.rate > 0 && advanced <= delta * state.rate + 250) {
        _watchedMs += (advanced / state.rate).clamp(0, delta).floor();
      }
    }
    _previousMs = elapsedMs;
    _positionMs = position;
    _status = state.status;
    // Some backends clear media fields on pause/EOF. A transient zero cannot
    // invalidate the known length of this logical episode.
    if (state.duration.inMilliseconds > 0) {
      _durationMs = state.duration.inMilliseconds;
    }
    final events = <PlaybackReportEvent>[];
    if (eligible()) {
      if (!_started) {
        _started = true;
        events.add(PlaybackReportEvent.playing);
      } else if ((state.status == PlaybackStatus.paused && !_paused) ||
          (state.isPlaying && (_paused || watchedMs - _lastReportMs >= 10000))) {
        events.add(PlaybackReportEvent.progress);
      }
      if (events.isNotEmpty) _lastReportMs = watchedMs;
      if (state.status == PlaybackStatus.paused) _paused = true;
      if (state.isPlaying) _paused = false;
    }
    if (eof) events.addAll(close());
    return events;
  }

  List<PlaybackReportEvent> close() {
    if (_closed) return const [];
    _closed = true;
    return _started && eligible(force: true)
        ? const [PlaybackReportEvent.stopped] : const [];
  }
}
