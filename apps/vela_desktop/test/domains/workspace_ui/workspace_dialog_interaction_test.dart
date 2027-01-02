import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_preferences_and_nav.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_star_orbit_empty_state.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

class _HistoryOwner extends Fake implements VelaPlayerController {
  @override
  final workspaceLibrary = WorkspaceLibraryCoordinator();
  @override
  final historyStore = LocalWatchHistoryStore(persistToDisk: false);
  @override
  final recentWatch = <RecentWatchEntry>[];
  final opened = <RecentWatchEntry>[];
  int picked = 0;

  @override
  Future<void> pickAndOpenLocalVideo() async {
    picked++;
  }

  @override
  Future<void> openRecentEntry(RecentWatchEntry entry) async => opened.add(entry);
}

Finder _key(String value) => find.byKey(ValueKey(value));

Future<BuildContext> _mount(WidgetTester t, VelaVisualTokens tokens, [Widget? child]) async {
  await t.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(MaterialApp(
    home: VelaAppearanceScope(tokens: tokens, child: Scaffold(body: child)),
  ));
  return t.element(find.byType(Scaffold));
}

WorkspaceShellCoordinator _shell() {
  final dir = Directory.systemTemp.createTempSync('dialog-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final player = emptyShellFixture(dir).controller;
  final store = AppearanceStore(directory: dir);
  final shell = WorkspaceShellCoordinator(
    controller: player, appearanceStore: store,
    allowRemoteCoverFetch: false, allowFrameExtraction: false,
  );
  addTearDown(player.dispose);
  addTearDown(store.dispose);
  addTearDown(shell.dispose);
  return shell;
}

void main() {
  for (final (saved, system) in [
    for (final theme in VelaSurfaceTheme.values) (theme, null),
    (VelaSurfaceTheme.chromaticDark, Brightness.light),
    (VelaSurfaceTheme.chromaticLight, Brightness.dark),
    (VelaSurfaceTheme.oledBlack, Brightness.light),
  ]) {
    final theme = system == null ? saved.name : '${saved.name} following ${system.name}';
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences(surfaceTheme: saved, followSystemBrightness: system != null),
      systemIsDark: system == null ? null : system == Brightness.dark,
    );

    testWidgets('import dialog actions and readable text on $theme', (t) async {
      final shell = _shell();
      final context = await _mount(t, tokens);
      final before = shell.activeTab;
      final cancel = shell.openImportDialog(context);
      await t.pumpAndSettle();
      final palette = VelaAppearanceScope.of(t.element(find.byType(AlertDialog)));
      expect(palette.isLight, system == null ? saved == VelaSurfaceTheme.chromaticLight
          : system == Brightness.light && saved != VelaSurfaceTheme.oledBlack);
      expect(palette.oledPureBlack, saved == VelaSurfaceTheme.oledBlack);
      expect(t.widget<AlertDialog>(find.byType(AlertDialog)).backgroundColor, tokens.surfaceColor);
      expect(t.widget<Text>(find.text('导入媒体')).style?.color, tokens.textPrimaryColor);
      expect(t.widget<Text>(find.textContaining('选择直接打开')).style?.color, tokens.textSecondaryColor);
      final main = t.widget<FilledButton>(find.byType(FilledButton));
      final manageButton = t.widget<OutlinedButton>(find.byType(OutlinedButton));
      expect(manageButton.style?.foregroundColor?.resolve({}), tokens.textPrimaryColor);
      expect(main.style?.backgroundColor?.resolve({}), tokens.actionAccentColor);
      expect(main.style?.foregroundColor?.resolve({}), tokens.onActionAccentColor);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      await cancel;
      expect(shell.activeTab, before);
      final manage = shell.openImportDialog(context);
      await t.pumpAndSettle();
      await t.tap(find.text('管理片源'));
      await t.pumpAndSettle();
      await manage;
      expect(shell.activeTab, WorkspaceTab.sources);
    });

    testWidgets('same title, adjacent counts and distinct seasons merge exactly on $theme', (t) async {
      final shell = _shell();
      final repo = shell.controller.workspaceLibrary.currentRepository!;
      final context = await _mount(t, tokens);
      final model = WorkspaceDrawerModel(
        seriesCanonicalId: 'from', title: '原作', subtitle: '1 集', primaryActionLabel: '播放',
        primaryAction: const SeriesPlaybackAction.online(state: SeriesPlaybackState.watching),
      );
      await shell.openMergeSeriesDialog(context, model);
      expect(find.byType(AlertDialog), findsNothing);
      final now = DateTime.utc(2026);
      await repo.catalogTransaction((tx) async {
        for (final (id, name, season, count) in [
          ('from', '原作', 1, 1), ('tv', 'TV Edition', 1, 12), ('bd', 'BD Edition', 2, 13),
        ]) {
          await tx.putSeries(LibrarySeriesRecord(
            canonicalId: id, displayTitle: id == 'from' ? name : '同名番剧',
            originalTitle: name, createdAt: now, updatedAt: now,
          ));
          for (var i = 1; i <= count; i++) {
            await tx.putEpisode(LibraryEpisodeRecord(
              seriesCanonicalId: id, episodeKey: 's${season}e$i',
              seasonNumber: season, episodeNumber: i, title: 'E$i', updatedAt: now,
            ));
          }
        }
      });
      await shell.refresh();
      final cancel = shell.openMergeSeriesDialog(context, model);
      await t.pumpAndSettle();
      expect(find.text('同名番剧'), findsNWidgets(2));
      expect(find.text('原作'), findsNothing);
      expect(t.widget<Text>(find.textContaining('合并「')).style?.color, tokens.textPrimaryColor);
      for (final (name, season, count) in [('TV Edition', 1, 12), ('BD Edition', 2, 13)]) {
        final subtitle = t.widget<Text>(find.textContaining(name));
        expect(subtitle.data, contains('第 $season 季'));
        expect(subtitle.data, contains('$count 集'));
        expect(subtitle.style?.color, tokens.textSecondaryColor);
      }
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      await cancel;
      expect(await repo.readCatalogSnapshot((view) => view.overrides()), isEmpty);
      final confirm = shell.openMergeSeriesDialog(context, model);
      await t.pumpAndSettle();
      await t.tap(find.textContaining('BD Edition'));
      await t.pumpAndSettle();
      await confirm;
      final saved = (await repo.readCatalogSnapshot((view) => view.overrides())).single;
      expect((saved.fromSeriesId, saved.toSeriesId), ('from', 'bd'));
      await shell.controller.revertIdentityOverride(saved.overrideId);
      expect((await repo.readCatalogSnapshot((view) => view.overrides())).single.revertedAt, isNotNull);
    });

    testWidgets('blocked playback history explains before activation on $theme', (t) async {
      final owner = (await t.runAsync(() async => _HistoryOwner()))!;
      addTearDown(owner.workspaceLibrary.dispose);
      addTearDown(owner.historyStore.close);
      final history = WorkspaceHistory(
        controller: () => owner, isDisposed: () => false, catalog: () => null,
        sources: () => const [], libraryItems: () => const [], endpoints: (_) => null,
        refresh: () async {}, onRecovered: (_) => fail('unexpected metadata'),
      );
      owner.recentWatch.add(RecentWatchEntry(
        locator: 'vela-stream://bangumi%3A7/bangumi%3A7%3Aep%3A101',
        episodeKey: 'bangumi:7:ep:101', bangumiSubjectId: 9,
        bangumiChineseTitle: '旧记录', displayTitle: '旧集', episodeNumber: 1,
        lastPosition: const Duration(minutes: 2), duration: const Duration(minutes: 20),
        lastOpenedAt: DateTime.utc(2026),
      ));
      final context = await _mount(t, tokens);
      final done = history.showHistory(context);
      await t.pumpAndSettle();
      expect(find.text('在线记录身份不符'), findsOneWidget);
      final item = find.ancestor(of: find.text('在线记录身份不符'), matching: find.byType(ListTile));
      expect(t.widget<ListTile>(item).enabled, isFalse);
      expect(t.widget<ListTile>(item).onTap, isNull);
      await t.tap(item);
      await t.pumpAndSettle();
      expect(find.text('观看历史'), findsOneWidget);
      expect(owner.opened, isEmpty);
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      await done;
      expect(owner.opened, isEmpty);
    });

    testWidgets('playback history theme, empty, cancel and activate on $theme', (t) async {
      // The store drains its save tail during test teardown, outside the
      // widget clock. Its initial completed future must belong there too.
      final owner = (await t.runAsync(() async => _HistoryOwner()))!;
      addTearDown(owner.workspaceLibrary.dispose);
      addTearDown(owner.historyStore.close);
      final history = WorkspaceHistory(
        controller: () => owner, isDisposed: () => false, catalog: () => null,
        sources: () => const [], libraryItems: () => const [], endpoints: (_) => null,
        refresh: () async {}, onRecovered: (_) => fail('unexpected metadata'),
      );
      final context = await _mount(t, tokens);
      final empty = history.showHistory(context);
      await t.pumpAndSettle();
      expect(t.widget<Text>(find.text('观看历史')).style?.color, tokens.textPrimaryColor);
      expect(t.widget<Text>(find.text('暂无观看历史')).style?.color, tokens.textSecondaryColor);
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      await empty;
      owner.recentWatch.add(RecentWatchEntry(
        locator: 'vela-stream://bangumi%3A7/bangumi%3A7%3Aep%3A101', episodeKey: 'bangumi:7:ep:101',
        bangumiSubjectId: 7, bangumiChineseTitle: '剧情示例', displayTitle: '测试集',
        lastPosition: const Duration(minutes: 2), duration: const Duration(minutes: 20),
        lastOpenedAt: DateTime.utc(2026), episodeNumber: 1,
      ));
      for (final play in [false, true]) {
        final done = history.showHistory(context);
        await t.pumpAndSettle();
        expect(t.widget<Text>(find.text('剧情示例')).style?.color, tokens.textPrimaryColor);
        expect(t.widget<Text>(find.textContaining('10%')).style?.color, tokens.textSecondaryColor);
        await t.tap(play ? find.text('剧情示例') : find.byTooltip('关闭'));
        await t.pumpAndSettle();
        await done;
        expect(owner.opened, play ? owner.recentWatch : isEmpty);
      }
    });
  }

  testWidgets('file import dispatches once and keeps the home tab', (t) async {
    final owner = (await t.runAsync(() async => _HistoryOwner()))!;
    addTearDown(owner.workspaceLibrary.dispose);
    addTearDown(owner.historyStore.close);
    final nav = WorkspaceNavigation(WorkspaceTab.home,
      controller: () => owner, isDisposed: () => false, onChanged: () {},
      schedule: () {}, publish: () {}, reloadDrawer: (_) async {},
      endpointCount: () => 0, onRequestCloseMediaForPalette: null,
    );
    final context = await _mount(t, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults));
    final done = nav.openImportDialog(context);
    await t.pumpAndSettle();
    await t.tap(find.text('打开本地视频'));
    await t.pumpAndSettle();
    await done;
    expect(owner.picked, 1);
    expect(nav.activeTab, WorkspaceTab.home);
  });

  testWidgets('orbit separates playable and attachment drops and identifies search', (t) async {
    await _mount(t, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        WorkspaceStarOrbitEmptyState(onOpenCommandPalette: () {}));
    expect(find.textContaining('播放时可拖入字幕或弹幕'), findsOneWidget);
    expect(find.text('Ctrl+K'), findsOneWidget);
    expect(find.textContaining('搜索番剧、观看记录、片源或设置'), findsOneWidget);
  });

  testWidgets('disabled orbit search advertises no active key or tap', (t) async {
    await _mount(t, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        const WorkspaceStarOrbitEmptyState());
    expect(find.text('Ctrl+K'), findsNothing);
    final label = find.text('搜索番剧、观看记录、片源或设置');
    expect(label, findsOneWidget);
    final button = find.ancestor(of: label, matching: find.byType(TextButton));
    expect(t.widget<TextButton>(button).onPressed, isNull);
    expect(t.getSemantics(button).hint, isEmpty);
    expect(t.getSemantics(button), isSemantics(isEnabled: false, hasTapAction: false));
  });

  for (final grid in [true, false]) {
    testWidgets('keyboard chapter and independent source actions, grid=$grid', (t) async {
      final requests = <WorkPlayRequest>[];
      final file = File('synthetic-frame.png');
      final key = await ResizeImage(FileImage(file), width: 400).obtainKey(ImageConfiguration.empty);
      final image = await t.runAsync(() => createTestImage(width: 160, height: 90));
      imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(
        Future.value(ImageInfo(image: image!)),
      ));
      addTearDown(() => imageCache.evict(key));
      await _mount(t, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        WorkDetailView(
          onPlayChapter: requests.add,
          model: WorkDetailViewModel(
            workId: 'work', title: '番剧',
            seasons: [WorkSeasonViewData(
              seasonKey: 'first', label: '第 1 季',
              chapters: [WorkChapterViewData(
                chapterKey: 'first', title: '第一集', thumbnailFile: file, episodeNumber: 1,
                sources: const [
                  WorkPlaySourceViewData(sourceId: 'a', displayName: '本地一', isLocal: true),
                  WorkPlaySourceViewData(sourceId: 'b', displayName: '本地二', isLocal: true),
                  WorkPlaySourceViewData(sourceId: 'c', displayName: '离线源',
                      availability: SourceItemAvailability.offline),
                ],
              )],
            )],
          ),
        ),
      );
      await t.pumpAndSettle();
      if (!grid) {
        await t.tap(_key('work-detail-view-list'));
        await t.pumpAndSettle();
      }
      Future<void> tabTo(FocusNode node) async {
        for (var n = 0; n < 25 && !node.hasPrimaryFocus; n++) {
          await t.sendKeyEvent(LogicalKeyboardKey.tab);
          await t.pumpAndSettle();
        }
        expect(node.hasPrimaryFocus, isTrue);
      }

      final chapter = _key('work-detail-chapter-first');
      final more = _key('work-detail-chapter-more-first');
      final alpha = find.ancestor(of: more, matching: find.byType(AnimatedOpacity)).first;
      if (grid) {
        expect(t.widget<AnimatedOpacity>(alpha).opacity, 0);
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(t.getCenter(chapter));
        await t.pumpAndSettle();
        expect(t.widget<AnimatedOpacity>(alpha).opacity, 1);
        await mouse.moveTo(Offset.zero);
        await t.pumpAndSettle();
        expect(t.widget<AnimatedOpacity>(alpha).opacity, 0);
        await mouse.removePointer();
      }
      expect(find.ancestor(of: chapter, matching: find.byType(VelaFocusableButton)), findsOneWidget);
      final node = Focus.of(t.element(chapter));
      await tabTo(node);
      for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
        final before = requests.length;
        await t.sendKeyDownEvent(key);
        await t.sendKeyRepeatEvent(key);
        await t.sendKeyUpEvent(key);
        await t.pumpAndSettle();
        expect(requests, hasLength(before + 1));
      }
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus!.context!.findAncestorWidgetOfExactType<IconButton>()?.key,
          t.widget<IconButton>(more).key);
      if (grid) {
        expect(t.widget<AnimatedOpacity>(alpha).opacity, 1);
      }
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(_key('work-detail-source-dialog'), findsOneWidget);
      final disabled = _key('work-detail-source-option-c');
      expect(t.widget<InkWell>(disabled).onTap, isNull);
      expect(Focus.of(t.element(disabled)).canRequestFocus, isFalse);
      final source = _key('work-detail-source-option-b');
      final second = Focus.of(t.element(source));
      await tabTo(second);
      await t.sendKeyEvent(LogicalKeyboardKey.space);
      await t.pumpAndSettle();
      expect(requests, hasLength(2));
      final selected = find.ancestor(of: source, matching: find.byType(VelaFocusableButton));
      expect(t.widget<VelaFocusableButton>(selected).selected, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(_key('work-detail-source-dialog'), findsNothing);
      expect(FocusManager.instance.primaryFocus!.context!.findAncestorWidgetOfExactType<IconButton>()?.key,
          t.widget<IconButton>(more).key);
      await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await t.pumpAndSettle();
      expect(node.hasPrimaryFocus, isTrue);
      expect(requests, hasLength(2));
      await t.pumpWidget(const SizedBox());
      expect(t.takeException(), isNull);
    });
  }
}
