import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_projection_delta.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_result_projection.dart';

final _now = DateTime(2027);

WorkspaceHistoryRow _row(
  String key,
  DateTime at, {
  String title = '同名',
  String raw = 'Original',
  String detail = '第 1 集',
  int rev = 1,
  int season = 1,
  int position = 32000,
  String? locator,
  bool online = false,
  List<SourceItemRef> sources = const [],
  String? disabled,
  Future<void> Function()? open,
}) => (
  rowKey: key,
  workId: 'work',
  season: season,
  episodeKey: 's${season}e01',
  episodeNumber: 1,
  online: online,
  locator: locator,
  sources: sources,
  revision: rev,
  sourceRevision: 'v$rev',
  title: title,
  detail: detail,
  rawQuery: raw,
  at: at,
  positionMs: position,
  durationMs: 120000,
  completed: position == 120000,
  disabledReason: disabled,
  open: disabled == null ? open : null,
);

(HistoryRead, HistoryProjection) _commit(
  HistoryProjectionDelta index,
  List<WorkspaceHistoryRow> rows, {
  Object binding = 'alpha',
  Object revision = 1,
  DateTime? now,
}) {
  final read = index.begin(binding: binding, revision: revision);
  final batch = index.accept(
    read,
    binding: binding,
    revision: revision,
    rows: rows,
    now: now ?? _now,
  )!;
  return (read, batch);
}

int _expectAll(
  HistoryProjection batch,
  List<WorkspaceHistoryRow> rows,
  DateTime now,
) {
  final reference = historySections(rows, now: now);
  expect(batch.sections.length, reference.length);
  for (final (i, section) in reference.indexed) {
    final got = batch.sections[i];
    expect(got.period, section.period);
    expect(got.rows.length, section.rows.length);
    for (final (j, row) in section.rows.indexed) {
      if (got.rows[j] != row) fail('row mismatch in section $i at $j');
    }
  }
  return reference.fold<int>(0, (n, section) => n + section.rows.length);
}

Iterable<WorkspaceHistoryRow> _flatten(HistoryProjection batch) =>
    batch.sections.expand((section) => section.rows);

void main() {
  test('mixed history, settings and command rank match full projection on every edit', () {
    final terms = HistorySearchTerms();
    const entries = [
      CommandPaletteEntry(id: 'recent:old', kind: CommandPaletteEntryKind.recentWatch, title: 'old'),
      CommandPaletteEntry(id: 'series:a', kind: CommandPaletteEntryKind.recentWatch, title: '一 - 月'),
      CommandPaletteEntry(id: 'section:video', kind: CommandPaletteEntryKind.controlCenterSection,
          title: '视频', keywords: ['继续观看']),
    ];
    for (final sections in <List<HistorySection>?>[
      null,
      historySections([
        _row('1', _now, title: '一・月', raw: 'foo-bar', locator: '/secret/only.mkv'),
        _row('2', _now, title: '视频', online: true, locator: 'https://invalid.test/secret'),
      ], now: _now),
      historySections([_row('1', _now, title: '新标题', rev: 2)], now: _now),
      const [],
      null,
    ]) {
      for (final q in ['', '继', '继续观看', 'foo-bar', '一月', '视', '!', '视频',
        ' ', '新标题', 'secret', 'old', 'only', '播放', '。。', '续播']) {
        for (final group in SearchGroup.values) {
          final full = projectSearchResults(query: q, entries: entries, history: sections, group: group);
          final next = projectSearchResults(query: q, entries: entries, history: sections,
              group: group, historyTerms: terms);
          Object identity(SearchResult r) =>
              (r.id, r.group, r.title, r.subtitle, r.disabledReason, r.history, r.entry);
          expect(next.map(identity), orderedEquals(full.map(identity)), reason: '$q/$group');
        }
      }
    }
  });
  test(
    'old equal-time winner is unsafe across snapshots, including actions',
    () async {
      final index = HistoryProjectionDelta();
      final calls = <String>[];
      final prior = _row(
        'a',
        _now,
        raw: 'obsolete',
        open: () async {
          calls.add('wrong');
        },
      );
      final next = _row(
        'a',
        _now.toUtc(),
        season: 2,
        rev: 2,
        raw: 'fresh',
        position: 120000,
        open: () async {
          calls.add('right');
        },
      );
      final other = _row('b', _now);
      final (first, old) = _commit(index, [prior, other]);
      expect(index.search(first, 'obsolete')!.single.history, prior);

      // Negative control: treating a replacement as an append keeps a stale
      // callback and progress, even though both lists have the same row key.
      final input = [other, next, prior];
      final naive = historySections([prior, ...input], now: _now);
      expect(naive.single.rows.first, prior);
      expect(historySections(input, now: _now).single.rows.first, next);
      final (second, result) = _commit(index, input, revision: 2);
      _expectAll(result, input, _now);
      expect(result.order, HistoryOrder.merged);
      expect(result.sortedRows, 0);
      expect(_flatten(old).first, prior);
      expect(index.search(first, 'obsolete'), isNull);
      expect(index.search(second, 'obsolete'), isEmpty);
      final hit = index.search(second, 'fresh')!.single;
      expect(hit.history, next);
      expect(hit.history!.positionMs, 120000);
      expect(hit.history!.completed, isTrue);
      expect(hit.history!.open, same(next.open));
      await hit.history!.open!();
      expect(calls, ['right']);

      final disabled = _row('a', _now, disabled: '暂不可用', rev: 3);
      final (_, latest) = _commit(index, [other, disabled], revision: 3);
      expect(_flatten(latest).first.disabledReason, '暂不可用');
      expect(_flatten(latest).first.open, isNull);
    },
  );

  test('binding, revision, A-B-A, failure, repeat delivery and disposal', () {
    final index = HistoryProjectionDelta();
    final rows = [_row('x', _now)];
    HistoryRead start(String owner) => index.begin(binding: owner, revision: 1);
    HistoryProjection? finish(
      HistoryRead read, {
      String binding = 'A',
      int revision = 1,
    }) => index.accept(
      read,
      binding: binding,
      revision: revision,
      rows: rows,
      now: _now,
    );

    final first = start('A'), second = start('B'), third = start('A');
    expect(finish(first), isNull);
    expect(finish(second, binding: 'B'), isNull);
    index.cancel(first);
    expect(finish(third), isNotNull);
    expect(finish(third), isNull);
    expect(index.isCurrent(third), isTrue);

    final pending = start('A');
    expect(index.search(third, ''), isNull);
    expect(index.search(pending, ''), isNull);
    expect(finish(pending, revision: 2), isNull);
    expect(finish(pending), isNull);
    expect(finish(start('A'), binding: 'other'), isNull);
    final failed = start('A');
    index.cancel(failed);
    expect(finish(failed), isNull);
    final disposed = start('A');
    index.clear();
    expect(finish(disposed), isNull);
    expect(index.search(disposed, ''), isNull);
    final (empty, batch) = _commit(index, const []);
    expect(batch.sections, isEmpty);
    expect(index.search(empty, ''), isEmpty);
  });

  test(
    'dedup before dates, explicit empty, backwards time, profile fallback',
    () {
      final index = HistoryProjectionDelta();
      final before = _now.subtract(const Duration(microseconds: 1));
      final rows = [
        _row('future', DateTime(2027, 2).toUtc()),
        _row('a', _now),
        _row('a', _now.toUtc(), position: 10),
        _row('b', before),
        _row('a', DateTime(2026, 12, 26)),
        _row('c', DateTime(2026, 12, 26)),
        _row('d', DateTime(2026, 12, 25, 23, 59)),
      ];
      final (_, initial) = _commit(index, rows);
      expect(initial.order, HistoryOrder.alreadySorted);
      expect(initial.sortedRows, 0);
      _expectAll(initial, rows, _now);
      expect(initial.sections.map((s) => s.period), HistoryPeriod.values);
      expect(() => initial.sections.clear(), throwsUnsupportedError);
      expect(() => initial.sections.first.rows.clear(), throwsUnsupportedError);
      final tomorrow = DateTime(2027, 1, 2);
      final changed = [
        rows.last,
        rows.first,
        rows[3],
        rows[5],
        _row('a', DateTime(2026, 12, 20)),
      ];
      final (_, merged) = _commit(index, changed, now: tomorrow);
      expect(merged.order, HistoryOrder.merged);
      expect(merged.sortedRows, 1);
      _expectAll(merged, changed, tomorrow);
      final (_, reset) = _commit(index, changed, binding: 'other');
      expect(reset.order, HistoryOrder.full);
      _expectAll(reset, changed, _now);
      final replaced = [_row('s', before), _row('t', _now)];
      final (_, full) = _commit(index, replaced, binding: 'other');
      expect(full.order, HistoryOrder.full);
      _expectAll(full, replaced, _now);
      final (_, cleared) = _commit(index, const [], binding: 'other');
      expect(cleared.sections, isEmpty);
      expect(_flatten(initial).first.rowKey, 'future');
    },
  );

  test(
    'local basenames, aliases, fold tiers and symbols use original search',
    () {
      final index = HistoryProjectionDelta();
      final rows = [
        _row(
          'opaque-id',
          _now,
          title: 'my Vela',
          raw: '日本語',
          sources: [
            for (final name in ['First cut', 'Other cut'])
              SourceItemRef(
                endpointId: name,
                providerItemId: 'ep',
                kind: MediaSourceKind.localFile,
                locator: '/hidden-folder/$name.mkv',
              ),
          ],
        ),
        _row('b', _now, title: 'Vela', online: true, locator: 'private-target'),
        _row('c', _now, title: 'Video enhancement level A', raw: 'A：B'),
        _row(
          'd',
          _now,
          title: '继续观看 · [NC-Raws] Frieren - 01 [1080p].mkv',
          locator: '/hidden-folder/Frieren.mkv',
          raw: '🌙・✨',
          disabled: '已失效',
        ),
        _row('e', _now, title: '葬送のフリーレン', raw: 'Sousou no Frieren Ⅱ'),
      ];
      final (token, snapshot) = _commit(index, rows);
      for (final query in [
        '',
        'VeLa',
        'Ｖｅｌａ',
        'A：B',
        'A:B',
        '🌙✨',
        'Sousou・no',
        'II',
        '：',
        '！',
        '观看记录',
        '日本語',
        'NC-Raws',
        'First cut',
        'Other cut.mkv',
        '续播',
        'hidden-folder',
        'private-target',
        'opaque-id',
        '  Frieren  ',
      ]) {
        final expected = projectSearchResults(
          query: query,
          history: snapshot.sections,
          group: SearchGroup.history,
        );
        final got = index.search(token, query)!;
        expect(got.map((r) => r.id), expected.map((r) => r.id), reason: query);
        for (final (i, result) in expected.indexed) {
          expect(got[i].history, result.history);
          expect(got[i].title, result.title);
          expect(got[i].subtitle, result.subtitle);
          expect(got[i].disabledReason, result.disabledReason);
        }
      }
      for (final hidden in ['hidden-folder', 'private-target', 'opaque-id']) {
        expect(index.search(token, hidden), isEmpty);
      }
      final targets = index.search(token, 'Other cut.mkv')!;
      expect(targets.single.history!.sources, same(rows.first.sources));
      expect(() => targets.clear(), throwsUnsupportedError);
      expect(index.search(token, 'First cut')!.single, same(targets.single));
    },
  );

  test(
    '50k sorted reads, sparse time edits and deletions match all P24 rows',
    () {
      final index = HistoryProjectionDelta();
      final rows = List.generate(
        50000,
        (i) => _row('row-$i', _now.subtract(Duration(minutes: i))),
      );
      final (_, initial) = _commit(index, rows);
      expect(initial.sortedRows, 0);
      final oldFirst = _expectAll(initial, rows, _now);
      final update = List.of(rows);
      for (var i = 1; i <= 48; i++) {
        final j = i * 997;
        update[j] = _row('row-$j', _now.add(Duration(minutes: i)), rev: 2);
      }
      update.removeAt(41);
      update.add(_row('row-1', _now.subtract(const Duration(days: 15))));
      final (_, next) = _commit(index, update, revision: 2);
      final oldNext = _expectAll(next, update, _now);
      expect(next.order, HistoryOrder.merged);
      expect(next.sortedRows, 48);
      expect(_flatten(next).length, 49999);
      expect(_flatten(next).any((r) => r.rowKey == 'row-41'), isFalse);
      expect(_flatten(initial).elementAt(41), rows[41]);
      expect((oldFirst, oldNext), (50000, 49999));
      debugPrint(
        'history unique sort input P24=$oldFirst,$oldNext candidate='
        '${initial.sortedRows},${next.sortedRows} '
        'snapshot scans=${rows.length},${update.length}',
      );
    },
  );

  test(
    'repeated searches reuse projected results only until the next load',
    () {
      final index = HistoryProjectionDelta();
      final rows = [for (var i = 0; i < 250; i++) _row('item-$i', _now)];
      final (read, projection) = _commit(index, rows);
      final reference = Set<SearchResult>.identity();
      final seen = Set<SearchResult>.identity();
      for (final query in [
        '原',
        'Original',
        'original',
        'ＯＲＩＧ',
        '续播',
        '同名',
        '第 1 集',
        '观看',
      ]) {
        final old = projectSearchResults(
          query: query,
          history: projection.sections,
          group: SearchGroup.history,
        );
        final next = index.search(read, query)!;
        expect(next.map((r) => r.id), old.map((r) => r.id));
        reference.addAll(old);
        seen.addAll(next);
      }
      expect(seen, hasLength(250));
      expect(reference.length, greaterThan(seen.length));
      final (newRead, _) = _commit(index, rows);
      expect(index.search(read, '续播'), isNull);
      expect(index.search(newRead, '续播')!.any(seen.contains), isFalse);
      debugPrint(
        'history distinct matching result objects P24=${reference.length} '
        'candidate=${seen.length} queries=8 rows=250',
      );
    },
  );

  test('seeded replacement sequences are equal after every input', () {
    for (final seed in [31, 1729, 42101]) {
      final random = Random(seed);
      final index = HistoryProjectionDelta();
      var rows = [for (var i = 0; i < 80; i++) _row('row:$i', _now)];
      var now = _now;
      var owner = 0;
      for (var i = 0; i < 260; i++) {
        final j = random.nextInt(rows.length);
        final old = rows[j];
        final t = old.at;
        switch (i % 13) {
          case 0:
            rows.add(_row('new:$i', now, rev: i));
          case 1:
            rows.insert(j, _row(old.rowKey, t.toUtc(), rev: i, season: 2));
          case 2:
            rows.add(_row(old.rowKey, t.subtract(const Duration(days: 8))));
          case 3:
            rows.add(_row(old.rowKey, now.add(const Duration(seconds: 30))));
          case 4:
            if (rows.length > 1) rows.removeAt(j);
          case 5:
            now = DateTime(now.year, now.month, now.day + 1);
          case 6:
            rows.shuffle(random);
          case 7:
            final stale = index.begin(binding: owner, revision: i);
            index.cancel(stale);
            expect(
              index.accept(
                stale,
                binding: owner,
                revision: i,
                rows: rows,
                now: now,
              ),
              isNull,
            );
          case 8:
            rows[j] = _row(
              old.rowKey,
              t.subtract(const Duration(days: 2)),
              rev: i,
              position: i,
            );
          case 9:
            owner++;
            rows = rows.reversed.take(70).toList();
          case 10:
            rows.addAll([old, old]);
          case 11:
            rows[j] = _row(old.rowKey, t, rev: i, disabled: '不可用');
          case 12:
            rows[j] = _row(old.rowKey, t, rev: i, raw: 'alias-$i');
        }
        final (_, result) = _commit(
          index,
          rows,
          binding: owner,
          revision: i,
          now: now,
        );
        _expectAll(result, rows, now);
      }
    }
  });
}
