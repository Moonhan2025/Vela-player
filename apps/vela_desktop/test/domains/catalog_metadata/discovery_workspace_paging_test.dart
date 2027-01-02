import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/storage/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';

// Only the read cursor is simulated. The workspace writes through its real
// repository, including SQLite rollback and a second attempt after failure.
Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})> _readPage(
  LibraryM4Repository repository, {
  String? cursor,
  required int limit,
}) async {
  final rows = await (repository as SqliteLibraryRepository).listStreamFavorites(limit: 5);
  final start = cursor == null ? 0 : rows.indexWhere((item) => item.favoriteId == cursor) + 1;
  if (cursor != null && start == 0) {
    return (items: const <StreamFavorite>[], nextCursor: null, invalidated: true);
  }
  final items = List<StreamFavorite>.unmodifiable(rows.skip(start).take(limit.clamp(1, 2)));
  return (
    items: items,
    nextCursor: start + items.length < rows.length ? items.last.favoriteId : null,
    invalidated: false,
  );
}

void main() {
  late Directory root;
  late SqliteLibraryRepository repo;
  late Database db;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('discovery-paging-');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    for (var id = 1; id <= 5; id++) {
      await repo.addStreamFavorite(
        workId: 'bangumi:$id',
        favoriteId: 'fav_$id',
        now: DateTime.utc(2026),
        label: 'Title $id',
        payload: {'bangumiId': id},
      );
    }
    db = sqlite3.open(data.child(p.join('library', 'vela.db')));
    db.execute('''
      CREATE TRIGGER reject_delete BEFORE DELETE ON stream_favorites
      BEGIN SELECT RAISE(ABORT, 'write rejected'); END
    ''');
  });
  tearDown(() async => root.delete(recursive: true));

  testWidgets('failed second-page removal restores the button and next cursor', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var commits = 0;
    Future<void> until(bool Function() ready) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ready(), isTrue);
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(
              body: StreamWorkspace(
                initialDiscoverySection: StreamDiscoverySection.favorites,
                repositoryResolver: () async => repo,
                storeFactory: () => BangumiDiscoveryStore(
                  client: HttpBangumiSearchClient(),
                  favoritePageReader: _readPage,
                ),
                onFavoritesChanged: () => commits++,
              ),
            ),
          ),
        ),
      );
      Finder toggle(int id) => find.byKey(ValueKey('stream-discovery-favorite-favorites-$id'));
      final more = find.byKey(const ValueKey('stream-discovery-more-favorites'));
      await until(() => more.evaluate().isNotEmpty);
      expect(toggle(1), findsOneWidget);
      expect(toggle(3), findsNothing);
      await tester.tap(more);
      await until(() => toggle(3).evaluate().isNotEmpty);
      await tester.tap(toggle(3));
      await until(() => find.text('收藏保存失败，请重试').evaluate().isNotEmpty);
      expect(commits, 0);
      expect(db.select('SELECT * FROM stream_favorites'), hasLength(5));
      expect(
        find.descendant(of: toggle(3), matching: find.byIcon(Icons.favorite_rounded)),
        findsOneWidget,
      );
      expect(toggle(4), findsOneWidget);
      await tester.tap(more);
      await until(() => toggle(5).evaluate().isNotEmpty);
      expect(more, findsNothing);
      db.execute('DROP TRIGGER reject_delete');
      await tester.tap(toggle(3));
      await until(() => commits == 1 && more.evaluate().isNotEmpty);
      expect(toggle(3), findsNothing);
      expect(db.select("SELECT * FROM stream_favorites WHERE work_id='bangumi:3'"), isEmpty);
      expect(toggle(1), findsOneWidget);
      await tester.tap(more);
      await until(() => toggle(5).evaluate().isNotEmpty);
      expect(toggle(4), findsOneWidget);
      expect(toggle(3), findsNothing);
      expect(more, findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      db.close();
      // The repository's last queued read was initiated in the widget zone.
      // Drain it before the fake event loop goes away.
      var closed = false;
      final closing = repo.close().whenComplete(() => closed = true);
      await until(() => closed);
      await closing;
    }
  });
}
