import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/storage/index.dart' show SqliteLibraryRepository, StreamLibraryRepository;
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
  group('SQLite favorites via discovery', () {
    late Directory root;
    late VelaDataDir data;
    late SqliteLibraryRepository repo;
    late Database db;
    late bool closed;

    setUp(() async {
      closed = false;
      root = await Directory.systemTemp.createTemp('vela-discovery-');
      data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
      repo = await SqliteLibraryRepository.open(data);
      db = sqlite3.open(data.child(p.join('library', 'vela.db')));
    });

    tearDown(() async {
      db.close();
      if (!closed) await repo.close();
      await root.delete(recursive: true);
    });

    void seed(int count) {
      final stamp = DateTime.utc(2026).toIso8601String();
      db.execute(
        '''WITH RECURSIVE n(i) AS (VALUES(?) UNION ALL SELECT i-1 FROM n WHERE i>0)
        INSERT INTO stream_favorites(favorite_id,work_id,chapter_key,label,created_at,updated_at)
        SELECT printf('row-%05d',i),printf('bangumi:%d',max(i,1)),CASE WHEN i=0 THEN 'ep1' ELSE '' END,
               printf('Title %d',i),?,? FROM n''',
        [count, stamp, stamp],
      );
    }

    for (final count in [501, 1000]) {
      test('tied timestamps exclude chapters across $count works and reopen', () async {
        seed(count);
        final store = BangumiDiscoveryStore(client: HttpBangumiSearchClient());
        expect(store.supportsFavoritesPage(repo), isTrue);
        final expected = List.generate(count, (i) => _row(i + 1).favoriteId);

        Future<void> verifyPages(BangumiDiscoveryStore discovery) async {
          String? cursor;
          for (var offset = 0; offset < expected.length; offset += 20) {
            final page = await discovery.queryFavoritesPage(repository: repo, cursor: cursor);
            expect(page.invalidated, isFalse);
            expect(page.items.map((row) => row.favoriteId), expected.skip(offset).take(20));
            expect(page.items.map((row) => row.chapterKey), everyElement(isEmpty));
            cursor = page.nextCursor;
            expect(cursor != null, offset + 20 < expected.length);
          }
        }

        await verifyPages(store);
        final first = await store.queryFavoritesPage(repository: repo);
        expect(await repo.removeStreamFavorite('bangumi:20'), isTrue);
        expect(await repo.removeStreamFavorite('bangumi:21'), isTrue);
        final stale = await store.queryFavoritesPage(repository: repo, cursor: first.nextCursor!);
        expect(stale.invalidated, isTrue);
        expect(stale.items, isEmpty);
        expect(stale.nextCursor, isNull);
        expected.removeRange(19, 21);
        await verifyPages(store);
        db.close();
        await repo.close();
        repo = await SqliteLibraryRepository.open(data);
        db = sqlite3.open(data.child(p.join('library', 'vela.db')));
        await verifyPages(BangumiDiscoveryStore(client: HttpBangumiSearchClient()));
      });
    }

    testWidgets('failed second-page delete rolls back the card and SQLite row', (tester) async {
      seed(501);
      db.execute('''CREATE TRIGGER reject_delete AFTER DELETE ON stream_favorites
        BEGIN SELECT RAISE(ABORT, 'reject delete'); END''');
      await tester.pumpWidget(_host(StreamWorkspace(
        initialDiscoverySection: favorites,
        repositoryResolver: () async => repo,
        storeFactory: () => BangumiDiscoveryStore(client: HttpBangumiSearchClient()),
      )));
      final session = tester.state<StreamSessionState>(find.byType(StreamWorkspace));
      Future<void> pumpUntil(bool Function() ready) async {
        // The SQLite worker runs outside the widget test's fake clock.
        for (var i = 0; i < 100 && !ready(); i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        expect(ready(), isTrue);
      }

      try {
        await pumpUntil(() => session.favoriteIds.length == 501);
        final view = tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
        final state = view.sections[favorites]!;
        await pumpUntil(() => state.items.length == 20);
        view.loadMore(favorites);
        await pumpUntil(() => state.items.length == 40);
        final before = state.items;
        expect(before[20].id, 21);
        view.toggleFavorite(before[20]);
        expect(view.favoriteIds, isNot(contains(21)));
        await pumpUntil(() => session.notice == '收藏保存失败，请重试');
        await tester.pump();
        expect(view.favoriteIds, contains(21));
        expect(session.favoriteIds, contains(21));
        expect(state.items, same(before));
        const lookup = "SELECT work_id FROM stream_favorites WHERE work_id='bangumi:21'";
        expect(db.select(lookup), hasLength(1));
        db.execute('DROP TRIGGER reject_delete');
        view.toggleFavorite(before[20]);
        await pumpUntil(() => session.favoriteRevision == 1 && state.items.length == 20);
        expect(db.select(lookup), isEmpty);
        view.loadMore(favorites);
        await pumpUntil(() => state.items.length == 40);
        expect(state.items.map((s) => s.id), [for (var i = 1; i <= 41; i++) if (i != 21) i]);
      } finally {
        await tester.pumpWidget(const SizedBox());
        unawaited(repo.close().then((_) => closed = true));
        await pumpUntil(() => closed);
      }
    });
  });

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
