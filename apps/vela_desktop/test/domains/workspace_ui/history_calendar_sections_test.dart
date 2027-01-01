import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';

WorkspaceHistoryRow _row(
  String key,
  DateTime at, {
  String work = 'a',
  int season = 1,
  int episode = 1,
  String? locator,
  String? sourceRevision,
  List<SourceItemRef> sources = const [],
  int? duration,
  int? position,
  bool? completed,
  String? disabled,
  Future<void> Function()? open,
}) => (
  rowKey: key,
  workId: work,
  season: season,
  episodeKey: 's${season}e$episode',
  episodeNumber: episode,
  online: false,
  locator: locator,
  sources: sources,
  revision: 4,
  sourceRevision: sourceRevision,
  title: 'Same title',
  detail: 'Season $season episode $episode',
  rawQuery: '[Group] raw $key.mkv',
  at: at,
  positionMs: position,
  durationMs: duration,
  completed: completed,
  disabledReason: disabled,
  open: disabled != null ? null : open ?? () async => fail('unexpected open'),
);

void main() {
  final now = DateTime(2027);
  final before = now.subtract(const Duration(microseconds: 1));

  test('local midnight, new year, day 6/7 and a future date are exclusive', () {
    final future = DateTime(2027, 2, 1, 12).toUtc();
    final input = [
      _row('7', DateTime(2026, 12, 25, 23, 59)),
      _row('6', DateTime(2026, 12, 26)),
      _row('2', DateTime(2026, 12, 30, 23, 59)),
      _row('0', now.toUtc()),
      _row('1', before.toUtc()),
      _row('future', future),
    ];
    final sections = historySections(input, now: now);
    expect(sections.map((s) => s.period), HistoryPeriod.values);
    expect(sections.map((s) => s.rows.map((r) => r.rowKey)), [
      ['future', '0'],
      ['1'],
      ['2', '6'],
      ['7'],
    ]);
    expect(sections.first.rows.first.at, future);
    expect(input.first.rowKey, '7');
    expect(() => sections.clear(), throwsUnsupportedError);
    expect(() => sections.first.rows.clear(), throwsUnsupportedError);
  });

  test('empty evidence stays empty and recomputation follows local leap day', () {
    expect(historySections(const [], now: now), isEmpty);
    final leap = DateTime(2024, 2, 29, 23, 59);
    final input = [_row('leap', leap.toUtc())];
    HistoryPeriod period(DateTime at) =>
        historySections(input, now: at).single.period;
    expect(period(leap), HistoryPeriod.today);
    expect(period(DateTime(2024, 3).toUtc()), HistoryPeriod.yesterday);
    expect(period(DateTime(2024, 3, 2)), HistoryPeriod.lastSevenDays);
    expect(period(DateTime(2024, 3, 7)), HistoryPeriod.older);
  });

  test('tied instants keep distinct works, seasons, episodes and revisions', () {
    final input = [
      _row('z', now, work: 'b'),
      _row('q', now, season: 2),
      _row('b', now.toUtc(), episode: 2),
      _row('a:v2', now, locator: 'one.mkv', sourceRevision: 'v2'),
      _row('a:v1', now, locator: 'one.mkv', sourceRevision: 'v1'),
    ];
    for (final rows in [input, input.reversed, [...input, ...input]]) {
      final group = historySections(rows, now: now).single;
      expect(group.rows.map((row) => row.rowKey), ['a:v1', 'a:v2', 'b', 'q', 'z']);
    }
  });

  test('dedup before bucketing keeps a newer disabled observation intact', () {
    final stale = _row('x', before, duration: 120000, position: 31000);
    final missing = _row(
      'x',
      now,
      position: 42000,
      locator: 'gone.mkv',
      disabled: '本地文件不可用',
    );
    for (final rows in [[missing, stale], [stale, missing]]) {
      final row = historySections(rows, now: now).single.rows.single;
      expect(row, missing);
      expect(row.positionMs, 42000);
      expect(row.durationMs, isNull);
      expect(row.completed, isNull);
      expect(row.disabledReason, '本地文件不可用');
      expect(row.open, isNull);
      expect(row.locator, 'gone.mkv');
    }
  });

  test('exact key and time tie keeps first committed progress as a unit', () {
    final first = _row(
      'episode',
      now,
      duration: 120000,
      position: 120000,
      completed: true,
    );
    final second = _row('episode', now, position: 31000);
    final row = historySections([first, second], now: now).single.rows.single;
    expect(row, first);
    expect(row.completed, isTrue);
    expect(row.positionMs, 120000);
  });

  test('one episode retains all source choices and original actions', () async {
    final sources = List<SourceItemRef>.unmodifiable([
      for (final endpoint in ['one', 'two'])
        SourceItemRef(
          endpointId: endpoint,
          providerItemId: 'item',
          kind: MediaSourceKind.localFile,
          locator: '$endpoint.mkv',
        ),
    ]);
    var calls = 0;
    final record = _row(
      'logical',
      now,
      sources: sources,
      open: () async {
        calls++;
      },
    );
    final row = historySections([record, record], now: now).single.rows.single;
    expect(row.sources, same(sources));
    expect(row.locator, isNull);
    expect(row.rawQuery, '[Group] raw logical.mkv');
    expect(row.revision, 4);
    final actions = {
      for (final target in ['one', 'two', 'one'])
        for (final intent in ['play', 'details'])
          row.actionKey(
            intent: intent,
            target: target,
            page: 'history',
            scrollPx: 42,
            focus: 'card',
          ),
    };
    expect(actions, hasLength(4));
    expect(actions.first.rowKey, 'logical');
    expect(actions.first.scrollPx, 42);
    expect(actions.first.focus, 'card');
    expect(calls, 0);
    await row.open!();
    expect(calls, 1);
  });
}
