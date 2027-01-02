import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

typedef _Item = (int, int?, bool);

void main() {
  for (final mode in ['absent', 'disabled', 'enabled']) {
    testWidgets('library availability reaches hero, drawer and details: $mode', (t) async {
      final dir = Directory.systemTemp.createTempSync('drawer-source-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final player = emptyShellFixture(dir).controller;
      final store = AppearanceStore(directory: dir);
      final shell = WorkspaceShellCoordinator(
        controller: player, appearanceStore: store, allowRemoteCoverFetch: false,
        allowFrameExtraction: false, onlineDiscoveryHeroLoader: () async => [],
      );
      addTearDown(player.dispose);
      addTearDown(store.dispose);
      addTearDown(shell.dispose);
      final now = DateTime.utc(2026);
      await player.workspaceLibrary.currentRepository!.catalogTransaction((tx) async {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'story', displayTitle: 'Story', createdAt: now, updatedAt: now,
        ));
        await tx.putEndpoint(MediaSourceEndpoint(
          endpointId: 'disk', displayName: 'Fixture', kind: MediaSourceKind.localFile,
          baseUri: Uri.directory(dir.path), enabled: mode != 'disabled',
        ));
        for (final n in [1, 2]) {
          await tx.putEpisode(LibraryEpisodeRecord(
            seriesCanonicalId: 'story', episodeKey: 'ep-$n', seasonNumber: 1,
            episodeNumber: n, title: 'Chapter $n', updatedAt: now,
          ));
          if (n == 1 && mode != 'absent') {
            await tx.putSourceItem(SourceItemRef(
              endpointId: 'disk', providerItemId: 'single', kind: MediaSourceKind.localFile,
              locator: File('${dir.path}/clip.mp4').path, seriesCanonicalId: 'story', episodeKey: 'ep-1',
            ));
          }
        }
      });
      await shell.refresh();
      final hero = shell.heroItems.singleWhere((e) => e.seriesCanonicalId == 'story');
      await shell.openSeriesDrawer('story');
      final model = shell.drawerModel!;
      final ok = mode == 'enabled';
      expect(hero.primaryButtonLabel, ok ? '立即播放' : '暂不可播');
      expect(model.episodes, hasLength(2));
      await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: [
        WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () {},
          onPrimaryPlay: (_) => fail('unexpected primary'), onPlayEpisode: (_) => fail('unexpected play'),
          onPlayFromFirst: (_) => fail('unexpected first')),
      ]))));
      await t.pumpAndSettle();
      expect(t.widget<TextButton>(find.widgetWithText(TextButton, '从第 1 集播放 ›')).onPressed != null, ok);
      expect(find.text('暂无可用片源'), findsNWidgets(ok ? 1 : 2));
      await t.tap(find.text('查看详情'));
      await t.pumpAndSettle();
      final detail = find.byKey(const ValueKey('work-detail-continue'));
      expect(t.widget<ButtonStyleButton>(detail).onPressed != null, ok);
    });
  }
  for (final (name, rows, state, label, target) in <(String, List<_Item>, SeriesPlaybackState, String, String)>[
    ('only ten', [(2, 10, true)], SeriesPlaybackState.completed, '重温第 10 集', 'ep-0'),
    ('first', [(1, 1, true)], SeriesPlaybackState.completed, '重温第 1 集', 'ep-0'),
    ('missing number', [(2, null, true)], SeriesPlaybackState.completed, '重温首项', 'ep-0'),
    ('zero', [(1, 0, true)], SeriesPlaybackState.unavailable, '暂不可播', ''),
    ('catalog order', [(2, 1, true), (1, 10, true), (1, 8, true)],
      SeriesPlaybackState.completed, '重温第 8 集', 'ep-2'),
    ('next unnumbered', [(1, 9, true), (2, null, false)],
      SeriesPlaybackState.upNext, '播放下一集', 'ep-1'),
    ('next numbered', [(1, 9, true), (1, 10, false)],
      SeriesPlaybackState.upNext, '播放第 10 集', 'ep-1'),
    ('gap', [(1, 8, true), (1, 10, false)],
      SeriesPlaybackState.upNext, '缺少第 9 集，请选集', 'ep-1'),
    ('not started', [(2, 10, false)], SeriesPlaybackState.unwatched, '从第 10 集播放', 'ep-0'),
  ]) {
    testWidgets('drawer primary uses the action target: $name', (t) async {
      final dir = Directory.systemTemp.createTempSync('drawer-primary-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final player = emptyShellFixture(dir).controller;
      final store = AppearanceStore(directory: dir);
      final shell = WorkspaceShellCoordinator(
        controller: player, appearanceStore: store, allowRemoteCoverFetch: false,
        allowFrameExtraction: false, onlineDiscoveryHeroLoader: () async => [],
      );
      addTearDown(player.dispose);
      addTearDown(store.dispose);
      addTearDown(shell.dispose);
      final now = DateTime.utc(2026);
      await player.workspaceLibrary.currentRepository!.catalogTransaction((tx) async {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'story', displayTitle: 'Story', createdAt: now, updatedAt: now,
        ));
        await tx.putEndpoint(MediaSourceEndpoint(
          endpointId: 'disk', displayName: 'Fixture', kind: MediaSourceKind.localFile,
          baseUri: Uri.directory(dir.path),
        ));
        for (final (i, (season, number, done)) in rows.indexed) {
          await tx.putEpisode(LibraryEpisodeRecord(
            seriesCanonicalId: 'story', episodeKey: 'ep-$i', seasonNumber: season,
            episodeNumber: number, title: 'Chapter $i', updatedAt: now, completed: done,
            lastPositionMs: done ? 209958 : 0, durationMs: 210000,
            lastWatchedAt: done ? now : null, watchedMs: done ? 209958 : 0,
          ));
          await tx.putSourceItem(SourceItemRef(
            endpointId: 'disk', providerItemId: 'file-$i', kind: MediaSourceKind.localFile,
            locator: File('${dir.path}/clip-$i.mp4').path,
            seriesCanonicalId: 'story', episodeKey: 'ep-$i',
          ));
        }
      });
      await shell.refresh();
      await shell.openSeriesDrawer('story');
      final model = shell.drawerModel!;
      final action = model.primaryAction;
      expect(action.state, state);
      expect(action.hasUnwatchedGap, name == 'gap');
      final first = state == SeriesPlaybackState.completed;
      if (state == SeriesPlaybackState.unavailable) {
        expect(action.kind, SeriesPlaybackActionKind.unavailable);
        expect(action.reason, PlaybackUnavailableReason.missingEpisode);
        expect(action.episode, isNull);
      } else {
        expect(action.kind, first ? SeriesPlaybackActionKind.openDrawer : SeriesPlaybackActionKind.play);
        expect(first ? model.episodes.first.episodeKey : action.episode?.episodeKey, target);
      }
      final calls = <WorkspaceDrawerModel>[];
      await t.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: [
        WorkspaceSeriesDrawer(isOpen: true, model: model, onClose: () {},
          onPrimaryPlay: calls.add, onPlayEpisode: (_) => fail('unexpected episode'),
          onPlayFromFirst: (_) => fail('unexpected secondary button')),
      ]))));
      await t.pumpAndSettle();
      final button = find.byKey(const ValueKey<String>('workspace-drawer-primary-play'));
      expect(model.primaryActionLabel, label);
      expect(find.descendant(of: button, matching: find.text(label)), findsOneWidget);
      expect(t.getSemantics(button).label, label);
      if (first) {
        final n = model.episodes.first.episodeNumber;
        expect(find.text(n != null && n > 0 ? '从第 $n 集播放 ›' : '从首项播放 ›'), findsOneWidget);
      }
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pump();
      if (state == SeriesPlaybackState.unavailable) {
        expect(t.widget<FilledButton>(button).onPressed, isNull);
        expect(calls, isEmpty);
      } else {
        expect(calls, [same(model)]);
      }
    });
  }
}
