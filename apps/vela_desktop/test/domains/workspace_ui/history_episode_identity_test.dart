import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';

class _Owner extends Fake implements VelaPlayerController {
  @override
  final workspaceLibrary = WorkspaceLibraryCoordinator();
  @override
  final historyStore = LocalWatchHistoryStore(persistToDisk: false);
  @override
  List<RecentWatchEntry> recentWatch = [];
  final played = <String>[];
  @override
  Future<void> openRecentEntry(RecentWatchEntry entry) async {
    played.add(entry.locator);
  }
}

void main() {
  final at = DateTime.utc(2026, 12, 31, 23, 59);
  RecentWatchEntry row(String locator, String key, {String? revision, String? raw}) =>
      RecentWatchEntry(
        locator: locator, displayTitle: raw ?? 'Episode', episodeKey: key,
        bangumiChineseTitle: 'Same', episodeNumber: 1, lastOpenedAt: at,
        localFileRevision: revision, lastPosition: const Duration(seconds: 31),
        duration: Duration.zero,
      );
  late _Owner owner;
  late WorkspaceHistory history;
  var disposed = false;
  setUp(() {
    owner = _Owner();
    disposed = false;
    history = WorkspaceHistory(
      controller: () => owner, isDisposed: () => disposed, catalog: () => null,
      sources: () => const [], libraryItems: () => const [], endpoints: (_) => null,
      refresh: () async => fail('offline projection must not fetch'),
      onRecovered: (_) => fail('offline projection must not recover titles'),
    );
    addTearDown(owner.workspaceLibrary.dispose);
    addTearDown(owner.historyStore.close);
  });

  test('raw query, revision, missing file and stable return identity', () async {
    final dir = await Directory.systemTemp.createTemp('vela-raw-');
    addTearDown(() => dir.delete(recursive: true));
    final raw = '[Group] ${'title' * 20} S02E01 [1080p].mkv';
    final path = (await File(p.join(dir.path, raw)).create()).path;
    owner.recentWatch = [
      row(path, 's02e01', revision: 'v1', raw: raw),
      row(path, 's02e01', revision: 'v2', raw: raw),
      row(p.join(dir.path, 'missing.mkv'), 's02e02'),
    ];
    final first = await history.projectedRows();
    expect(first, hasLength(3));
    expect(first.map((e) => e.rowKey).toSet(), hasLength(3));
    expect(first.map((e) => e.title), everyElement('Same'));
    expect(first.map((e) => e.durationMs), everyElement(isNull));
    final missing = first.singleWhere((e) => e.episodeKey == 's02e02');
    expect(missing.open, isNull);
    expect(missing.disabledReason, isNotNull);
    final file = first.singleWhere((e) => e.sourceRevision == 'v1');
    expect(file.locator, path);
    expect(file.rawQuery, raw);
    expect(file.positionMs, 31000);
    expect(file.workId, isNull);
    expect(file.season, isNull);
    final action = file.actionKey(intent: 'play', target: path, page: 'history',
        scrollPx: 42, focus: 'card');
    expect(action.rowKey, file.rowKey);
    expect(action.scrollPx, 42);
    expect(action.focus, 'card');
    expect(action, isNot(file.actionKey(intent: 'details', target: path, page: 'history',
        scrollPx: 42, focus: 'card')));
    owner.recentWatch = owner.recentWatch.reversed.toList();
    expect((await history.projectedRows()).map((e) => e.rowKey),
        first.map((e) => e.rowKey));
  });

  test('explicit online only, exact season, conflict disabled, reset drops old work', () async {
    owner.recentWatch = [
      for (final n in [1, 2])
        row('vela-stream://bangumi%3A7/provisional%3Av1%3Ab7%3As$n%3Amain%3A1',
            'provisional:v1:b7:s$n:main:1'),
      row('vela-stream://bangumi%3A7/bangumi%3A8%3Aep%3A1', 'bangumi:8:ep:1'),
    ];
    final rows = await history.projectedRows();
    expect(rows, hasLength(3));
    expect(rows.where((e) => e.open != null).map((e) => e.season), [1, 2]);
    expect(rows.singleWhere((e) => e.open == null).disabledReason, isNotNull);
    expect(owner.played, isEmpty);
    final play = rows.singleWhere((e) => e.season == 2).open!;
    await play();
    expect(owner.played, [owner.recentWatch[1].locator]);
    final stale = history.projectedRows();
    history.reset();
    expect(await stale, isEmpty);
    await play();
    expect(owner.played, hasLength(1));
    disposed = true;
    expect(await history.projectedRows(), isEmpty);
  });
}
