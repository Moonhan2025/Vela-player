import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/session.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/store.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

Widget _host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
    child: Scaffold(body: child),
  ),
);

const favorites = StreamDiscoverySection.favorites;

class _Repository implements LibraryM4Repository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

StreamFavorite _row(int n, {int? id, String chapter = '', int? payloadId}) => StreamFavorite(
  favoriteId: 'row-${n.toString().padLeft(5, '0')}',
  workId: 'bangumi:${id ?? n}',
  chapterKey: chapter,
  label: 'Title $n',
  createdAt: DateTime.utc(2026),
  payload: {'bangumiId': payloadId ?? id ?? n},
);

typedef _Page = ({List<StreamFavorite> items, String? nextCursor, bool invalidated});

class _Store extends BangumiDiscoveryStore {
  _Store(this.rows) : super(client: HttpBangumiSearchClient());
  List<StreamFavorite> rows;
  final cursors = <String?>[];
  Completer<_Page>? delayed;
  bool invalidate = false;

  @override
  bool supportsFavoritesPage(LibraryM4Repository repository) => true;

  @override
  Future<_Page> queryFavoritesPage({
    required LibraryM4Repository repository,
    String? cursor,
    int limit = 20,
  }) async {
    if (limit == 20) {
      cursors.add(cursor);
      final pause = delayed;
      if (pause != null) {
        delayed = null;
        return pause.future;
      }
      if (invalidate) {
        invalidate = false;
        return (items: <StreamFavorite>[], nextCursor: null, invalidated: true);
      }
    }
    final start = cursor == null ? 0 : rows.indexWhere((row) => row.favoriteId == cursor) + 1;
    if (cursor != null && start == 0) throw StateError('Unknown cursor');
    final result = rows.skip(start).take(limit).toList();
    return (
      items: List<StreamFavorite>.unmodifiable(result),
      nextCursor: start + result.length < rows.length ? result.last.favoriteId : null,
      invalidated: false,
    );
  }
}

class _Legacy implements StreamWorkspaceStore {
  bool fail = true;
  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async => [
    _row(5),
    _row(4),
    _row(3),
  ];
  @override
  Future<String?> readRuleSnapshot() async => null;
  @override
  Future<void> removeFavorite(String workId) async {
    if (fail) throw StateError('write rejected');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<DiscoveryRequestState> _mount(WidgetTester tester, _Store store, {_Legacy? legacy}) async {
  final repo = _Repository();
  await tester.pumpWidget(
    _host(
      StreamWorkspace(
        initialDiscoverySection: favorites,
        workspaceStore: legacy,
        repositoryResolver: () async => repo,
        storeFactory: () => store,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
}

void main() {
  for (final count in [0, 1, 499, 500, 501, 1000]) {
    testWidgets('tied timestamp rows keep stable order, count $count', (tester) async {
      final rows = List.generate(count, (i) => _row(i + 1));
      final store = _Store(rows);
      final view = await _mount(tester, store);
      final state = view.sections[favorites]!;
      expect(view.favoriteIds, hasLength(count));
      final pages = count == 0 ? 1 : (count + 19) ~/ 20;
      for (var i = 1; i < pages; i++) {
        expect(state.hasMore, isTrue);
        expect(state.cursor, rows[i * 20 - 1].favoriteId);
        view.loadMore(favorites);
        await tester.pump();
      }
      expect(state.items.map((s) => s.id), List.generate(count, (i) => i + 1));
      expect(state.hasMore, isFalse);
      expect(state.cursor, isNull);
      expect(store.cursors, hasLength(pages));
      if (count == 501) {
        await tester.pumpWidget(const SizedBox());
        final reopened = await _mount(tester, _Store(rows));
        expect(reopened.favoriteIds, contains(501));
        expect(reopened.sections[favorites]!.items, hasLength(20));
        expect(reopened.sections[favorites]!.cursor, rows[19].favoriteId);
      }
    });
  }

  testWidgets('chapters, conflicts and duplicates advance by raw cursor', (tester) async {
    final store = _Store([
      StreamFavorite(favoriteId: 'row-00001', workId: 'bangumi:1', createdAt: DateTime.utc(2026)),
      for (var i = 2; i <= 18; i++) _row(i, chapter: 'episode-$i'),
      _row(19, payloadId: 21),
      _row(20),
      _row(21, id: 20),
      _row(22),
    ]);
    final view = await _mount(tester, store);
    final state = view.sections[favorites]!;
    expect(state.items.single.id, 20);
    expect(view.favoriteIds, {20, 22});
    view.loadMore(favorites);
    await tester.pumpAndSettle();
    expect(state.items.map((s) => s.id), [20, 22]);
    expect(state.items.first.name, 'Title 20');
    expect(state.hasMore, isFalse);
  });

  testWidgets('invalidated next cursor replaces the old snapshot, late pages are ignored', (
    tester,
  ) async {
    final store = _Store(List.generate(22, (n) => _row(n + 1)));
    final view = await _mount(tester, store);
    final state = view.sections[favorites]!;
    final delayed = store.delayed = Completer<_Page>();
    view.loadMore(favorites);
    await tester.pump();
    expect(store.cursors.last, 'row-00020');
    store.clearMemoryCache();
    await tester.pumpAndSettle();
    delayed.complete((items: [_row(888)], nextCursor: null, invalidated: false));
    await tester.pumpAndSettle();
    expect(state.items, hasLength(20));
    expect(view.favoriteIds.contains(888), isFalse);
    store.rows = [_row(99)];
    store.invalidate = true;
    view.loadMore(favorites);
    await tester.pumpAndSettle();
    expect(store.cursors, [null, 'row-00020', null, 'row-00020', null]);
    expect(state.items.single.id, 99);
    expect(view.favoriteIds, {99});
    expect(state.hasMore, isFalse);
  });

  testWidgets('injected legacy store preserves order and rolls back failed unfavorite', (
    tester,
  ) async {
    final store = _Store([]);
    final legacy = _Legacy();
    final view = await _mount(tester, store, legacy: legacy);
    final state = view.sections[favorites]!;
    expect(state.items.map((s) => s.id), [5, 4, 3]);
    final before = state.items;
    final session = tester.state<StreamSessionState>(find.byType(StreamWorkspace));
    session.activeSubject = before[1];
    session.workModel = WorkDetailViewModel(workId: 'bangumi:4', title: 'Title 4');
    view.toggleFavorite(before[1]);
    await tester.pumpAndSettle();
    expect(view.favoriteIds, {3, 4, 5});
    expect(state.items, same(before));
    expect(session.workModel!.isFavorite, isTrue);
    expect(session.favoriteIds, {3, 4, 5});
    expect(session.notice, contains('失败'));
    legacy.fail = false;
    view.toggleFavorite(before[1]);
    await tester.pumpAndSettle();
    expect(state.items.map((s) => s.id), [5, 3]);
    expect(view.favoriteIds, {3, 5});
    expect(store.cursors, isEmpty);
  });
}
