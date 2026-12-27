import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/catalog_projection.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/hero_and_drawer_projection.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_library_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

const _action = SeriesPlaybackAction.online(state: SeriesPlaybackState.watching);
final _epoch = DateTime.utc(1970);

WorkspaceSeriesCardModel _card(String id, {DateTime? watched, DateTime? added, String? title}) =>
    WorkspaceSeriesCardModel(canonicalId: id, title: title ?? id, episodeCount: 1,
        action: _action, lastWatchedAt: watched, addedAt: added, alternateTitles: ['Alt-$id']);

LibrarySeriesRecord _record(String id, [String? title]) => LibrarySeriesRecord(
    canonicalId: id, displayTitle: title ?? id, createdAt: _epoch, updatedAt: _epoch);

void main() {
  testWidgets('48 posters and thumbnails publish once per frame, dispose cancels pending work', (tester) async {
    var calls = 0;
    var disposed = false;
    final cards = WorkspaceCatalogProjection(() => disposed, (changes, metadata, activity) {
      expect(changes, hasLength(48));
      expect(metadata || activity, isFalse);
      calls++;
    });
    final items = List.generate(48, (i) => _card('$i'));
    cards.replaceCoverCards(items, [
      for (final s in items) WorkspaceContinueCardModel(seriesCanonicalId: s.canonicalId,
        title: s.title, action: s.action),
    ]);
    final index = WorkspaceLibraryIndex();
    List<WorkspaceSeriesCardModel> project(WorkspaceLibraryFilter filter, [String query = '']) =>
        index.project(cards.libraryItems, WorkspaceLibrarySort.title, null, filter, query);
    expect(project(WorkspaceLibraryFilter.noCoverOnly), hasLength(48));
    expect(index.sorts, 1);
    final initial = cards.libraryItems;
    for (var i = 0; i < 48; i++) {
      cards.publishMetadata('$i', _record('$i'));
      cards.publishPoster('$i', File('p$i.png'), preview: false, landscape: false, poster: true);
      await tester.idle();
      expect(cards.libraryItems, same(initial));
    }
    expect(calls, 0);
    await tester.pump();
    expect(calls, 1);
    expect(cards.continueItems.every((c) => c.posterFile != null), isTrue);
    expect(project(WorkspaceLibraryFilter.noCoverOnly), isEmpty);
    expect(project(WorkspaceLibraryFilter.all, '  ALT-38 ').single.posterFile!.path, 'p38.png');
    for (var i = 0; i < 48; i++) {
      cards.publishFrame('$i', File('f$i.png'));
    }
    await tester.pump();
    expect(calls, 2);
    expect(project(WorkspaceLibraryFilter.all).every((s) => s.fallbackThumbnailFile != null), isTrue);
    expect(index.sorts, 1);
    cards.publishFrame('1', File('later.png'));
    final scheduled = tester.binding.transientCallbackCount;
    disposed = true;
    cards.cancelArtwork();
    expect(tester.binding.transientCallbackCount, scheduled - 1);
    await tester.pump();
    expect(calls, 2);
  });

  testWidgets('queued poster uses latest metadata and activity', (tester) async {
    final cards = WorkspaceCatalogProjection(() => false, (_, _, _) {});
    cards.replaceCoverCards([_card('a'), _card('b')], []);
    final index = WorkspaceLibraryIndex();
    List<WorkspaceSeriesCardModel> project(String query) => index.project(
        cards.libraryItems, WorkspaceLibrarySort.title, null, WorkspaceLibraryFilter.all, query);
    expect(project('').first.title, 'a');
    cards.publishPoster('a', File('a.png'), preview: false, landscape: false, poster: true);
    cards.publishMetadata('a', _record('a', 'z'), aliases: ['Fresh']);
    cards.applyResolvedSeriesMedia('a', activity: _action, watched: _epoch);
    await tester.pump();
    expect(project('').last.title, 'z');
    final updated = project('fresh').single;
    expect(updated.posterFile!.path, 'a.png');
    expect(updated.lastWatchedAt, _epoch);
    expect(index.sorts, 2);
  });

  testWidgets('linear hero matches full sort for all sizes, ties, missing first and duplicate IDs', (tester) async {
    final rng = Random(12345);
    final cards = WorkspaceCatalogProjection(() => false, (_, _, _) {});
    final quality = <String, int>{};
    for (var i = 0; i < 128; i++) {
      final q = quality['$i'] = rng.nextInt(4);
      if (q == 2) cards.publishFrame('$i', File('$i'), hero: true);
      if (q.isOdd) cards.publishPoster('$i', File('$i'), preview: false, landscape: q == 3, poster: q == 1);
    }
    DateTime? time() => rng.nextBool() ? null : _epoch.add(Duration(days: rng.nextInt(5) - 2));
    for (var size = 0; size <= 256; size++) {
      final items = List.generate(size, (i) => _card('${rng.nextInt(128)}', watched: time(), added: time()));
      final byId = {for (final s in items) s.canonicalId: s};
      final sorted = byId.values.toList()..sort((a, b) {
        final rank = quality[b.canonicalId]!.compareTo(quality[a.canonicalId]!);
        if (rank != 0) return rank;
        final date = (b.lastWatchedAt ?? b.addedAt ?? _epoch).compareTo(a.lastWatchedAt ?? a.addedAt ?? _epoch);
        return date != 0 ? date : a.canonicalId.compareTo(b.canonicalId);
      });
      for (final first in [null, 'missing', items.firstOrNull?.canonicalId, items.lastOrNull?.canonicalId]) {
        final expected = [?byId[first], ...sorted.where((s) => s.canonicalId != first)];
        expect(WorkspacePresentation.selectHero(items, first, cards), orderedEquals(expected.take(4)));
      }
    }
    cards.cancelArtwork();
  });
}
