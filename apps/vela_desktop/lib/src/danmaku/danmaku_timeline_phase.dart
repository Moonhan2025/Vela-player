import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';

/// A publication is wrapped in a new list view on each canvas mount. Its
/// unique first row survives the wrapper and is never the raw source row.
final class _TimelineHead extends DanmakuComment {
  _TimelineHead(DanmakuComment row, this.length)
    : super(
        id: row.id,
        sourceId: row.sourceId,
        timestamp: row.timestamp,
        text: row.text,
        mode: row.mode,
        colorArgb: row.colorArgb,
        fontSize: row.fontSize,
        isSelf: row.isSelf,
      );

  final int length;
  final phase = DanmakuTimelinePhase();
}

typedef _Segment = ({int mediaUs, double animationUs, double rate});
typedef LanePlacement = ({int index, double width, double y});

/// A single bounded cursor per speed policy. Never retain the layout, painter,
/// measure callback, sprite or input list. Seek and publication end its lifetime.
final class DanmakuTimelinePhase {
  static DanmakuComment publishHead(DanmakuComment row, int length) =>
      _TimelineHead(row, length);
  static final _standalone = Expando<DanmakuTimelinePhase>();

  static DanmakuTimelinePhase of(List<DanmakuComment> comments) {
    final head = comments.firstOrNull;
    // queryWindowView may start at zero but omit later entries.
    if (head is _TimelineHead && comments.length == head.length) {
      return head.phase;
    }
    // Without a pipeline, the immutable list itself identifies this timeline.
    return _standalone[comments] ??= DanmakuTimelinePhase();
  }

  static void resetPublished(List<DanmakuComment> comments) {
    final head = comments.firstOrNull;
    if (head is _TimelineHead) head.phase.reset();
  }

  static void changeRate(
    List<DanmakuComment> comments,
    double rate,
    Duration? position,
    Duration? Function()? readHidden,
  ) {
    final head = comments.firstOrNull;
    if (head is! _TimelineHead || head.phase._lastUs == null) return;
    final at = (position ?? readHidden?.call())?.inMicroseconds;
    if (at == null) return;
    final phase = head.phase;
    // End the last observed segment at the supplied media position.
    phase.observe(at, phase._segments.last.rate);
    phase.observe(at, rate);
  }

  final _segments = <_Segment>[];
  int? _lastUs;
  int generation = 0;
  int lifetimeUs = 0;

  void reset() {
    generation++;
    _lastUs = null;
    _segments.clear();
    _lanes.clear();
  }

  // Only the newest active set is needed, including the cursor past dropped
  // candidates. A long chain costs the same to resume as a short one.
  final _lanes = <bool, LaneSnapshot>{};
  LaneSnapshot? resume(bool follow, Record geometry, int now, int budget) {
    final saved = _lanes[follow];
    if (saved == null ||
        saved.geometry != geometry ||
        saved.positionUs > now ||
        saved.count > budget) {
      return null;
    }
    return saved;
  }

  LaneSnapshot? beginSave(
    bool follow,
    Record geometry,
    int positionUs,
    int cursor,
    int count,
  ) {
    final last = _lanes[follow];
    if (last != null && last.positionUs > positionUs) return null;
    // Match the largest canvas rebuild budget, even for self comments.
    if (count > 200) {
      _lanes.remove(follow);
      return null;
    }
    final snapshot = _lanes[follow] ??= LaneSnapshot();
    snapshot._prepare(geometry, positionUs, cursor, count);
    return snapshot;
  }

  // The sampled rate applies to the elapsed interval unless an explicit
  // rate-change position split the interval while the canvas was hidden.
  void observe(int positionUs, double rate) {
    final last = _lastUs;
    if (last == null) {
      _segments.add((mediaUs: 0, animationUs: 0.0, rate: rate));
    } else if (positionUs < last) {
      return; // A second canvas may sample an earlier instant.
    } else if (_segments.last.rate != rate) {
      final anchor = animationAt(last);
      if (_segments.last.mediaUs == last) _segments.removeLast();
      _segments.add((mediaUs: last, animationUs: anchor, rate: rate));
    }
    _lastUs = positionUs;
    if (_segments.length > 1) {
      final cutoff = animationAt(positionUs) - 2 * lifetimeUs;
      while (_segments.length > 1 && _segments[1].animationUs <= cutoff) {
        _segments.removeAt(0);
      }
    }
  }

  double animationAt(int mediaUs) {
    var i = _segments.length - 1;
    while (i > 0 && _segments[i].mediaUs > mediaUs) {
      i--;
    }
    final s = _segments[i];
    return s.animationUs + (mediaUs - s.mediaUs) / s.rate;
  }

  int windowStart(double animationUs) {
    var i = _segments.length - 1;
    while (i > 0 && _segments[i].animationUs > animationUs) {
      i--;
    }
    final s = _segments[i];
    return s.mediaUs + ((animationUs - s.animationUs) * s.rate).floor();
  }
}

/// Reuse numeric storage when the cursor changes. No per-row copies of
/// comments or paint state, and no allocation on ordinary animation ticks.
final class LaneSnapshot {
  late Record geometry;
  late int positionUs;
  late int cursor;
  late int count;
  var _rows = Float64List(0);

  void _prepare(Record key, int now, int next, int size) {
    geometry = key;
    positionUs = now;
    cursor = next;
    count = size;
    if (_rows.length < size * 3) _rows = Float64List(size * 3);
  }

  void write(int i, int index, double width, double y) {
    _rows[i * 3] = index.toDouble();
    _rows[i * 3 + 1] = width;
    _rows[i * 3 + 2] = y;
  }

  LanePlacement operator [](int i) => (
    index: _rows[i * 3].toInt(),
    width: _rows[i * 3 + 1],
    y: _rows[i * 3 + 2],
  );
}
