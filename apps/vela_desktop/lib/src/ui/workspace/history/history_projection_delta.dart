import '../../shell/workspace_shell/workspace_history_and_labels.dart'
    show WorkspaceHistoryRow;
import '../search/search_result_projection.dart' show HistorySearchTerms, SearchResult;
import 'history_sections.dart';

/// One read, including retries where both the binding and revision repeat.
final class HistoryRead {
  HistoryRead._(this.binding, this.revision);

  final Object binding;
  final Object revision;
}

enum HistoryOrder { alreadySorted, merged, full }

/// [sortedRows] counts distinct winners supplied to sort, not elapsed time.
/// The complete producer snapshot is still scanned on every successful read.
typedef HistoryProjection = ({
  List<HistorySection> sections,
  HistoryOrder order,
  int sortedRows,
});

/// Per-consumer projection of complete offline reads. No partial publication,
/// I/O, source selection or playback. Keep the page's pending/error guard:
/// rows left on screen during a refresh must not be actionable.
final class HistoryProjectionDelta {
  HistoryRead? _read;
  List<HistorySection>? _previous;
  HistorySearchTerms? _terms;
  bool _ready = false;

  HistoryRead begin({required Object binding, required Object revision}) {
    if (_read?.binding != binding) _previous = null;
    _ready = false;
    _terms = null;
    return _read = HistoryRead._(binding, revision);
  }

  /// Call on disposal, unbind, or deactivation. A failed, cancelled or
  /// incomplete read must call [cancel] instead of submitting an empty list.
  void clear() {
    _read = null;
    _previous = null;
    _terms = null;
    _ready = false;
  }

  void cancel(HistoryRead read) {
    if (identical(_read, read) && !_ready) clear();
  }

  bool isCurrent(HistoryRead read) => _ready && identical(_read, read);

  /// [binding] and [revision] must be the consumer's live values at receipt.
  /// A successful empty snapshot is authoritative, including after a clear.
  HistoryProjection? accept(
    HistoryRead read, {
    required Object binding,
    required Object revision,
    required List<WorkspaceHistoryRow> rows,
    required DateTime now,
  }) {
    if (!identical(_read, read) || _ready) return null;
    if (read.binding != binding || read.revision != revision) {
      clear();
      return null;
    }
    final projected = _project(rows, _previous, now);
    _previous = projected.sections;
    _ready = true;
    return projected;
  }

  /// A rejected request returns null, distinct from no matches.
  List<SearchResult>? search(HistoryRead read, String query) {
    if (!isCurrent(read)) return null;
    return (_terms ??= HistorySearchTerms(_previous!)).find(query);
  }
}

int _compare(WorkspaceHistoryRow a, WorkspaceHistoryRow b) {
  final byDate = b.at.compareTo(a.at);
  return byDate != 0 ? byDate : a.rowKey.compareTo(b.rowKey);
}

HistoryProjection _project(
  List<WorkspaceHistoryRow> rows,
  List<HistorySection>? previous,
  DateTime now,
) {
  final newest = <String, WorkspaceHistoryRow>{};
  var sorted = true;
  WorkspaceHistoryRow? last;
  for (final row in rows) {
    if (sorted && last != null && _compare(last, row) > 0) sorted = false;
    last = row;
    final first = newest[row.rowKey];
    // Same key and time: the *current producer's* first row wins.
    if (first == null || row.at.isAfter(first.at)) newest[row.rowKey] = row;
  }

  // StreamHistoryTitles.projectRows already sorts. First insertion order
  // therefore equals winner order even with later duplicate observations.
  if (sorted) {
    return (
      sections: groupOrderedHistory(newest.values, now),
      order: HistoryOrder.alreadySorted,
      sortedRows: 0,
    );
  }

  final count = newest.length;
  HistoryProjection full() => (
    sections: historySections(rows, now: now),
    order: HistoryOrder.full,
    sortedRows: count,
  );
  if (previous == null || previous.isEmpty) return full();

  // Reuse order only. All data, including the action, comes from the new
  // snapshot. Missing keys are deletions. Time may move in either direction.
  final kept = <WorkspaceHistoryRow>[];
  for (final group in previous) {
    for (final prior in group.rows) {
      final next = newest[prior.rowKey];
      if (next == null || !prior.at.isAtSameMomentAs(next.at)) continue;
      // A historical change of civil time can reorder day buckets.
      if (kept.isNotEmpty && _compare(kept.last, next) >= 0) return full();
      kept.add(next);
      newest.remove(prior.rowKey);
    }
  }
  if (newest.length > kept.length) return full();

  final changes = newest.values.toList()..sort(_compare);
  return (
    sections: groupOrderedHistory(_merge(kept, changes), now),
    order: HistoryOrder.merged,
    sortedRows: changes.length,
  );
}

Iterable<WorkspaceHistoryRow> _merge(
  List<WorkspaceHistoryRow> kept,
  List<WorkspaceHistoryRow> changes,
) sync* {
  var i = 0;
  for (final row in kept) {
    while (i < changes.length && _compare(changes[i], row) < 0) {
      yield changes[i++];
    }
    yield row;
  }
  while (i < changes.length) {
    yield changes[i++];
  }
}
