import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart'
    show debugPrintSynchronously, listEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/workspace/library_projection_delta.dart';
import 'package:vela_desktop/src/ui/workspace/library_viewport_anchor.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_library_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

typedef _Card = WorkspaceSeriesCardModel;
typedef _Sort = WorkspaceLibrarySort;
typedef _Filter = WorkspaceLibraryFilter;
typedef _Protocol = MediaSourceProtocol;

const _play = SeriesPlaybackAction.online(state: SeriesPlaybackState.watching);
const _done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);

_Card _card(
  int i, {
  String? title,
  String? alias,
  String? original,
  int? cover,
  bool fallback = false,
  DateTime? watched,
  DateTime? added,
  SeriesPlaybackAction action = _play,
  int seasons = 1,
  MediaSourceProtocol protocol = _Protocol.localDirectory,
  bool matched = false,
  bool special = false,
}) => _Card(
  canonicalId: 'root-$i',
  title: title ?? 'show $i',
  episodeCount: 4,
  action: action,
  originalTitle: original,
  alternateTitles: [alias ?? 'alias $i'],
  remoteCoverUrl: cover == null ? null : 'https://cover.invalid/$i/$cover',
  fallbackThumbnailFile: fallback ? File('thumb-$i') : null,
  lastWatchedAt: watched,
  addedAt: added,
  seasonCount: seasons,
  protocols: {protocol},
  isPureSpecialOnly: special,
  matchStatus: matched
      ? WorkspaceMatchStatus.manual
      : WorkspaceMatchStatus.unmatched,
);

class _Mirror {
  final index = WorkspaceLibraryIndex();
  final control = WorkspaceLibraryIndex();
  int revision = 0, full = 0, reference = 0;
  late final projection = LibraryProjectionDelta((
    items,
    sort,
    protocol,
    filter,
    query,
  ) {
    full++;
    return index.project(items, sort, protocol, filter, query);
  });

  bool compare(
    List<_Card> items, {
    Set<String>? hints,
    _Sort sort = _Sort.title,
    _Filter filter = _Filter.all,
    String query = '',
    _Protocol? protocol,
  }) {
    final prior = full;
    reference++;
    final expected = control.project(items, sort, protocol, filter, query);
    expect(
      projection.publish(
        binding: projection.binding,
        revision: ++revision,
        items: items,
        sort: sort,
        protocol: protocol,
        filter: filter,
        query: query,
        artworkIds: hints,
      ),
      isTrue,
    );
    expect(
      listEquals(projection.rows, expected),
      isTrue,
      reason: 'P24 order or object differs at publication $revision',
    );
    return full != prior;
  }
}

void main() {
  test('P24 mixed anonymous + named backfill defeats last-id-only patch', () {
    final mirror = _Mirror();
    addTearDown(mirror.projection.dispose);
    final before = [_card(1), _card(2)];
    final after = [_card(1, cover: 1), _card(2, cover: 1)];
    const missing = _Filter.noCoverOnly;
    mirror.compare(before, filter: missing);
    // Deliberately reproduce the rejected shortcut: only #2 was announced.
    final wrong = [before.first, after.last].where(missing.accepts).toList();
    expect(wrong.single.canonicalId, 'root-1');
    expect(mirror.compare(after, hints: {'root-2'}, filter: missing), isTrue);
    expect(mirror.projection.rows, isEmpty);
    expect(mirror.compare(before, hints: {}, filter: missing), isTrue);
    expect(mirror.projection.rows, hasLength(2));
    expect(
      mirror.compare(
        [_card(1, fallback: true), before.last],
        hints: {'root-1'},
        filter: missing,
      ),
      isFalse,
    );
    expect(mirror.projection.rows.first.fallbackThumbnailFile!.path, 'thumb-1');
    debugPrintSynchronously(
      'S1 mixed batch stale visible count: shortcut=1 P24=0 candidate=0',
    );
  });

  test('large library keeps complete old snapshots; 48 dispersed updates avoid a full map', () {
    final mirror = _Mirror();
    addTearDown(mirror.projection.dispose);
    final rows = List.generate(10000, (i) => _card(i));
    mirror.compare(rows);
    final before = mirror.projection.rows;
    final indices = List.generate(48, (i) => (i * 199 + 127) % rows.length);
    for (final i in indices) {
      rows[i] = _card(i, cover: 2);
    }
    expect(
      mirror.compare(rows, hints: {for (final i in indices) 'root-$i'}),
      isFalse,
    );
    final updated = mirror.projection.rows;
    expect(identical(before, updated), isFalse);
    expect(before.every((item) => !item.hasCover), isTrue);
    expect(
      updated.where((item) => item.remoteCoverUrl?.endsWith('/2') == true),
      hasLength(48),
    );
    final changed = [
      for (var i = 0; i < updated.length; i++)
        if (!identical(updated[i], before[i])) i,
    ];
    expect(changed, hasLength(48));
    expect(() => updated[0] = before[0], throwsUnsupportedError);
    expect(mirror.compare(rows, hints: {}), isFalse);
    expect(mirror.projection.rows, same(updated));
    expect(mirror.index.sorts, 1);
    expect(mirror.reference, 3);
    expect(mirror.full, 1);
    debugPrintSynchronously(
      '10000 rows / 48 posters / unchanged frame: P24 full calls=3 '
      'candidate full calls=1 identity scans=2 visible copies=1 retained slots=9952',
    );
  });

  test('first posters in all, cover removal and return from missing-only', () {
    final mirror = _Mirror();
    addTearDown(mirror.projection.dispose);
    final rows = [_card(2), _card(1)];
    final p = mirror.projection;
    mirror.compare(rows);
    rows[0] = _card(2, cover: 1);
    expect(mirror.compare(rows, hints: {'root-2'}), isFalse);
    expect(p.rows.last, same(rows[0]));
    const missing = _Filter.noCoverOnly;
    expect(mirror.compare(rows, filter: missing, hints: {}), isTrue);
    expect(p.rows.single, same(rows[1]));
    rows[1] = _card(1, cover: 1);
    expect(mirror.compare(rows, filter: missing, hints: {'root-1'}), isTrue);
    expect(p.rows, isEmpty);
    rows[0] = _card(2);
    expect(mirror.compare(rows, filter: missing, hints: {'root-2'}), isTrue);
    expect(p.rows.single, same(rows[0]));
    expect(mirror.compare(rows, hints: {}), isTrue);
    expect(p.rows, [rows[1], rows[0]]);
    expect(mirror.index.sorts, 1);
  });

  test(
    'hidden item refresh keeps current list and later enters the right filter',
    () {
      final mirror = _Mirror();
      addTearDown(mirror.projection.dispose);
      final rows = [_card(2, cover: 1), _card(1, cover: 1)];
      mirror.compare(rows, query: 'ALIAS 1');
      final first = mirror.projection.rows;
      var notifications = 0;
      mirror.projection.addListener(() => notifications++);
      expect(mirror.compare(rows, query: 'ALIAS 1', hints: {}), isFalse);
      expect(mirror.projection.rows, same(first));
      rows[0] = _card(2, cover: 2);
      expect(
        mirror.compare(rows, query: ' alias 1 ', hints: {'root-2'}),
        isFalse,
      );
      expect(mirror.projection.rows, same(first));
      expect(notifications, 0);
      expect(mirror.compare(rows, query: 'alias 2', hints: {}), isTrue);
      expect(mirror.projection.rows.single, same(rows.first));
      expect(mirror.index.sorts, 1);
      expect(notifications, 1);
    },
  );

  test(
    'unknown, skipped, replaced, out-of-order and retired inputs fail closed',
    () {
      final mirror = _Mirror();
      final p = mirror.projection;
      final rows = [_card(0, cover: 1), _card(1, cover: 1)];
      mirror.compare(rows);
      final binding = p.binding;
      final layout = p.layout;
      expect(mirror.compare(rows, hints: {'unknown'}), isTrue);
      expect(p.isCurrent(layout, 0, rows.first), isFalse);
      mirror.revision++;
      rows[1] = _card(1, cover: 2);
      expect(mirror.compare(rows, hints: {'root-1'}), isTrue);
      rows[0] = _card(2, cover: 1);
      expect(mirror.compare(rows, hints: {'root-2'}), isTrue);
      rows[0] = _card(2, seasons: 2, cover: 3);
      expect(mirror.compare(rows, hints: {'root-2'}), isTrue);
      bool deliver(Object owner, int rev, _Card item) => p.publish(
        binding: owner,
        revision: rev,
        items: [item],
        sort: _Sort.title,
        protocol: null,
        filter: _Filter.all,
        query: '',
        artworkIds: {'root-2'},
      );
      final old = p.rows;
      expect(deliver(binding, mirror.revision - 1, _card(2)), isFalse);
      expect(deliver(binding, mirror.revision, _card(2)), isFalse);
      expect(p.rows, same(old));
      p.rebind(WorkspaceLibraryIndex().project);
      expect(p.rows, isEmpty);
      final changed = _card(2, title: 'season two', action: _done);
      expect(deliver(p.binding, 1, changed), isTrue);
      expect(deliver(binding, 500, _card(2, cover: 999)), isFalse);
      expect(p.rows.single, same(changed));
      final active = p.binding;
      p.dispose();
      expect(deliver(active, 2, _card(2)), isFalse);
      expect(p.rows, isEmpty);
    },
  );

  test('duplicate roots do not point an action at the wrong row', () {
    final p = LibraryProjectionDelta(WorkspaceLibraryIndex().project);
    addTearDown(p.dispose);
    final duplicate = _card(1, action: _done);
    final rows = [_card(1), _card(2), _card(3)];
    void deliver(int revision) {
      expect(
        p.publish(
          binding: p.binding,
          revision: revision,
          items: rows,
          sort: _Sort.title,
          protocol: null,
          filter: _Filter.all,
          query: '',
          artworkIds: {'root-1'},
        ),
        isTrue,
      );
    }

    deliver(1);
    rows[2] = duplicate;
    deliver(2);
    expect(p.rows, [duplicate, rows[1]]);
    expect(p.positionOf('root-1'), isNull);
    expect(p.isCurrent(p.layout, 0, duplicate), isFalse);
    expect(p.isCurrent(p.layout, 1, rows[1]), isTrue);
    rows.removeAt(0);
    deliver(3);
    expect(p.isCurrent(p.layout, 0, duplicate), isTrue);
  });

  test('action, membership, aliases, sort ties and protocol changes keep P24 rules', () {
    final mirror = _Mirror();
    addTearDown(mirror.projection.dispose);
    final now = DateTime.utc(2026);
    final rows = [
      _card(1, title: 'A'),
      _card(2, title: 'a'),
      _card(3, title: 'A'),
    ];
    mirror.compare(rows);
    expect(mirror.projection.rows, [rows[0], rows[2], rows[1]]);
    final stale = mirror.projection.rows.first;
    final oldLayout = mirror.projection.layout;
    rows[0] = _card(1, title: 'A', action: _done);
    expect(mirror.compare(rows, hints: {'root-1'}), isTrue);
    expect(mirror.projection.isCurrent(oldLayout, 0, stale), isFalse);
    expect(
      mirror.projection.rows.first.action.kind,
      SeriesPlaybackActionKind.openDrawer,
    );
    rows[1] = _card(2, title: 'a', alias: '別名', original: 'Original');
    expect(mirror.compare(rows, hints: {'root-2'}), isTrue);
    mirror.compare(rows, query: '別名');
    expect(mirror.projection.rows.single, same(rows[1]));
    mirror.compare(rows, query: ' ORIGINAL ');
    expect(mirror.projection.rows.single, same(rows[1]));
    rows[1] = _card(2, title: 'a', protocol: _Protocol.emby, watched: now);
    rows[2] = _card(3, title: 'A', added: now, special: true, matched: true);
    for (final filter in _Filter.values) {
      for (final sort in _Sort.values) {
        for (final protocol in <MediaSourceProtocol?>[
          null,
          ..._Protocol.values,
        ]) {
          mirror.compare(rows, sort: sort, filter: filter, protocol: protocol);
        }
      }
    }
    mirror.compare(rows, sort: _Sort.recentlyAdded);
    expect(mirror.projection.rows.first, same(rows.last));
    mirror.compare(rows, sort: _Sort.lastWatched);
    expect(mirror.projection.rows.first, same(rows[1]));
    rows[1] = _card(2, title: 'a', watched: now);
    expect(
      mirror.compare(rows, sort: _Sort.lastWatched, hints: {'root-2'}),
      isTrue,
    );
    mirror.compare(rows, protocol: _Protocol.emby);
    expect(mirror.projection.rows, isEmpty);
  });

  test(
    'seeded successive publications keep every row and previous snapshots',
    () {
      final mirror = _Mirror();
      addTearDown(mirror.projection.dispose);
      final rng = Random(12345);
      final rows = List.generate(256, (i) => _card(i, cover: 0));
      final p = mirror.projection;
      var sort = _Sort.title;
      var query = '';
      var filter = _Filter.all;
      for (var step = 1; step <= 320; step++) {
        final previous = p.rows;
        final frozen = List.of(previous);
        final i = rng.nextInt(rows.length);
        final hints = {'root-$i'};
        switch (step % 10) {
          case 0:
            sort = _Sort.values[rng.nextInt(_Sort.values.length)];
          case 1:
            rows[i] = _card(i, title: 'new $step', cover: step, action: _done);
          case 2:
            query = query.isEmpty ? 'alias 1' : '';
          case 3:
            filter = filter == _Filter.all ? _Filter.noCoverOnly : _Filter.all;
          case 4:
            rows[i] = _card(i, fallback: true);
            hints.clear();
          default:
            rows[i] = _card(i, cover: step);
        }
        mirror.compare(
          rows,
          hints: hints,
          query: query,
          sort: sort,
          filter: filter,
        );
        expect(
          listEquals(previous, frozen),
          isTrue,
          reason: 'mutation at step $step',
        );
      }
      expect(mirror.full, inInclusiveRange(1, 319));
      final full = mirror.full;
      debugPrintSynchronously(
        '320 mirrored publications: full=$full identity-or-delta='
        '${320 - full} mismatches=0',
      );
    },
  );

  testWidgets(
    'only changed visible cell rebuilds; stale gestures cannot invoke a new target',
    (tester) async {
      final mirror = _Mirror();
      final p = mirror.projection;
      final rows = List.generate(4, (i) => _card(i, cover: 1));
      mirror.compare(rows);
      final builds = List.filled(3, 0);
      final taps = <String>[];
      final callbacks = <int, VoidCallback>{};
      Widget host(LibraryProjectionDelta owner) => Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            for (var i = 0; i < 3; i++)
              LibraryViewportCell(
                projection: owner,
                slot: i,
                builder: (_, card, current) {
                  builds[i]++;
                  void tap() {
                    if (current()) taps.add(card.canonicalId);
                  }

                  callbacks[i] = tap;
                  return GestureDetector(
                    onTap: tap,
                    child: Text(card.canonicalId),
                  );
                },
              ),
          ],
        ),
      );
      await tester.pumpWidget(host(p));
      final oldTap = callbacks[1]!;
      rows[1] = _card(1, cover: 2);
      mirror.compare(rows, hints: {'root-1'});
      oldTap();
      expect(taps, isEmpty);
      await tester.pump();
      expect(builds, [1, 2, 1]);
      await tester.tap(find.text('root-1'));
      expect(taps, ['root-1']);
      rows[3] = _card(3, cover: 2);
      mirror.compare(rows, hints: {'root-3'});
      await tester.pump();
      expect(builds, [1, 2, 1]);
      debugPrintSynchronously(
        '3 mounted cells: initial=3 visible poster update=1 '
        'offscreen poster update=0',
      );
      final beforeSort = callbacks[1]!;
      rows[3] = _card(3, title: 'A', cover: 2);
      mirror.compare(rows, hints: {'root-3'});
      beforeSort();
      expect(taps, ['root-1']);
      await tester.pump();
      expect(tester.getTopLeft(find.text('root-3')).dy, 0);
      await tester.tap(find.text('root-3'));
      expect(taps, ['root-1', 'root-3']);
      final oldOwnerTap = callbacks[0]!;
      final other = _Mirror()..compare([_card(3, title: 'season two')]);
      await tester.pumpWidget(host(other.projection));
      oldOwnerTap();
      p.dispose();
      expect(taps, ['root-1', 'root-3']);
      final detached = callbacks[0]!;
      await tester.pumpWidget(const SizedBox.shrink());
      detached();
      expect(taps, ['root-1', 'root-3']);
      other.projection.dispose();
    },
  );

  testWidgets('scroll to a work, leave, sort and restore in a resized grid', (
    tester,
  ) async {
    final mirror = _Mirror();
    final p = mirror.projection;
    final rows = List.generate(
      120,
      (i) => _card(
        i,
        title: i.toString().padLeft(3, '0'),
        added: DateTime.utc(2026).add(Duration(seconds: i)),
      ),
    );
    mirror.compare(rows);
    final scroll = ScrollController(keepScrollOffset: false);
    Widget host(int columns) => Directionality(
      textDirection: TextDirection.ltr,
      child: GridView.builder(
        controller: scroll,
        padding: EdgeInsets.zero,
        itemCount: p.rows.length,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisExtent: 50,
        ),
        itemBuilder: (_, i) => Text(p.rows[i].canonicalId),
      ),
    );
    await tester.pumpWidget(host(2));
    scroll.jumpTo(1012);
    await tester.pump();
    final before = tester.getTopLeft(find.text('root-40')).dy;
    expect(before, -12);
    final anchor = LibraryViewportAnchor.capture(
      p,
      slot: 40,
      itemTopInViewport: before,
    )!;
    await tester.pumpWidget(const SizedBox.shrink());
    mirror.compare(rows, sort: _Sort.recentlyAdded);
    await tester.pumpWidget(host(3));
    double? restore(double max) => anchor.restore(
      p,
      itemTopInContent: (slot) => (slot ~/ 3) * 50.0,
      maxScrollExtent: max,
    );
    expect(restore(100), 100);
    scroll.jumpTo(restore(scroll.position.maxScrollExtent)!);
    await tester.pump();
    expect(tester.getTopLeft(find.text('root-40')).dy, before);
    await tester.pumpWidget(const SizedBox.shrink());
    mirror.compare(rows, query: 'unrelated');
    expect(restore(100), isNull);
    mirror.compare(rows);
    expect(restore(100), isNotNull);
    p.rebind(WorkspaceLibraryIndex().project);
    mirror.compare(rows);
    expect(restore(100), isNull);
    scroll.dispose();
    p.dispose();
  });
}
