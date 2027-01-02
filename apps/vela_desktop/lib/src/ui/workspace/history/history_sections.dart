import '../../shell/workspace_shell/workspace_history_and_labels.dart'
    show WorkspaceHistoryRow;

enum HistoryPeriod {
  today('今天'),
  yesterday('昨天'),
  lastSevenDays('近七天'),
  older('更早');

  const HistoryPeriod(this.label);

  final String label;
}

typedef HistorySection = ({
  HistoryPeriod period,
  List<WorkspaceHistoryRow> rows,
});

/// Groups a single offline projection. The producer owns watch evidence,
/// source selection, bookmarks and action validity. No action runs here.
///
/// Recompute with a fresh [now] on calendar or time zone changes. Future
/// dates share today's section without changing the actual observation time.
List<HistorySection> historySections(
  Iterable<WorkspaceHistoryRow> rows, {
  required DateTime now,
}) {
  final newest = <String, WorkspaceHistoryRow>{};
  for (final row in rows) {
    final previous = newest[row.rowKey];
    // Preserve the producer's first occurrence on an exact identity/time tie.
    // Never combine progress or callbacks from separate observations.
    if (previous == null || row.at.isAfter(previous.at)) {
      newest[row.rowKey] = row;
    }
  }

  final ordered = newest.values.toList()
    ..sort((a, b) {
      final byDate = b.at.compareTo(a.at);
      return byDate != 0 ? byDate : a.rowKey.compareTo(b.rowKey);
    });
  return groupOrderedHistory(ordered, now);
}

/// The caller has already resolved duplicate row keys and time ties.
List<HistorySection> groupOrderedHistory(
  Iterable<WorkspaceHistoryRow> ordered,
  DateTime now,
) {
  final today = _localDay(now);
  final groups = <HistoryPeriod, List<WorkspaceHistoryRow>>{};
  for (final row in ordered) {
    final age = today.difference(_localDay(row.at)).inDays;
    final period = switch (age) {
      <= 0 => HistoryPeriod.today,
      1 => HistoryPeriod.yesterday,
      <= 6 => HistoryPeriod.lastSevenDays,
      _ => HistoryPeriod.older,
    };
    (groups[period] ??= []).add(row);
  }
  return List<HistorySection>.unmodifiable([
    for (final period in HistoryPeriod.values)
      if (groups[period] case final items?)
        (period: period, rows: List<WorkspaceHistoryRow>.unmodifiable(items)),
  ]);
}

// Recreate even local instants so a cached civil date from the previous
// time zone cannot leak through. UTC midnight here is only a day ordinal:
// two local midnights can be 23 or 25 hours apart.
DateTime _localDay(DateTime instant) {
  final local = DateTime.fromMicrosecondsSinceEpoch(instant.microsecondsSinceEpoch);
  return DateTime.utc(local.year, local.month, local.day);
}
