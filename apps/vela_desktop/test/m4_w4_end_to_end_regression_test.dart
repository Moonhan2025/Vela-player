import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/issue_feedback_helper.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;
import 'm2_shell_integration_w6_test.dart' show emptyShellFixture;

void main() {
  testWidgets('sources and drawer open unified detail for bound series', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('vela_detail_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fixture = emptyShellFixture(dir);
    final controller = fixture.controller;
    addTearDown(controller.dispose);
    await fixture.seed();
    final repo = (await controller.workspaceLibrary.ensureRepository())!;
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(LibrarySeriesRecord(
        canonicalId: 's-watching', displayTitle: '狼与香辛料',
        externalIds: const {'bangumi': '282'}, createdAt: now, updatedAt: now,
      ));
      for (final season in [1, 2]) {
        await tx.putEpisode(LibraryEpisodeRecord(
          seriesCanonicalId: 's-watching', episodeKey: 's0${season}e02',
          episodeNumber: 2, seasonNumber: season, title: 'E2', updatedAt: now,
        ));
      }
    });
    final appearance = AppearanceStore(directory: dir);
    addTearDown(appearance.dispose);
    final ws = WorkspaceShellCoordinator(controller: controller,
        appearanceStore: appearance, allowRemoteCoverFetch: false,
        allowFrameExtraction: false);
    addTearDown(ws.dispose);
    final thumbs = ValueNotifier(<String, File>{});
    addTearDown(thumbs.dispose);
    final opened = <int>[];
    await ws.refresh();
    ws.selectTab(WorkspaceTab.sources);
    ws.selectSourcesSegment(WorkspaceSourcesSegment.local);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Stack(children: [
      HomeLandingSlot(controller: controller,
        appearance: appearance.preferencesListenable, thumbnails: thumbs,
        brandMarkKey: GlobalKey(), hideBrandMark: false,
        onOpenControlCenter: () {}, workspaceCoordinator: ws,
        onOpenDiscoverySubject: (s) => opened.add(s.id)),
      ListenableBuilder(listenable: ws, builder: (_, _) => WorkspaceSeriesDrawer(
        isOpen: ws.isDrawerOpen, model: ws.drawerModel,
        onClose: ws.closeDrawer, onPrimaryPlay: (_) {}, onPlayEpisode: (_) {},
      )),
    ]))));
    await tester.pumpAndSettle();
    final preview = tester.widget<WorkspaceSourcesView>(find.byType(WorkspaceSourcesView));
    final card = preview.endpoints.expand((e) => e.previewSeries)
        .firstWhere((s) => s.canonicalId == 's-watching');
    expect(card.seasonCount, 2);
    preview.onOpenPreviewDrawer!(card);
    expect(opened, [282]);
    expect(ws.isDrawerOpen, isFalse);
    await repo.catalogTransaction((tx) => tx.setManualBangumiBinding(
      'series:s-watching', ManualBangumiSeriesBinding(
        seriesScopeKey: 'series:s-watching', bangumiSubjectId: 1512,
        bangumiChineseTitle: '狼与香辛料 第二季', bangumiOriginalTitle: '狼と香辛料Ⅱ',
        updatedAtUtcIso: now.toIso8601String(),
      )));
    await ws.refresh();
    await ws.openSeriesDrawer('s-watching');
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();
    expect(opened, [282, 1512]);
    expect(ws.isDrawerOpen, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('fresh shell routes orbit actions and retires it after import', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('vela_w4_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fixture = emptyShellFixture(dir);
    addTearDown(fixture.controller.dispose);
    final appearance = AppearanceStore(directory: dir);
    final shortcuts = ShortcutCoordinator(file: File(p.join(dir.path, 'shortcuts.json')));
    addTearDown(appearance.dispose);
    addTearDown(shortcuts.dispose);
    await tester.runAsync(() async {
      await appearance.load();
      await shortcuts.load();
    });
    await tester.pumpWidget(VelaDesktopApp(
      controller: fixture.controller,
      startupArgs: const ['skip'],
      appearanceStore: appearance,
      shortcutCoordinator: shortcuts,
    ));
    await tester.pumpAndSettle();
    final orbit = find.byType(WorkspaceStarOrbitEmptyState);
    expect(orbit, findsOneWidget);
    expect(find.byType(WorkspaceSidebar), findsOneWidget);
    final slot = tester.widget<HomeLandingSlot>(find.byType(HomeLandingSlot));
    expect(slot.brandMarkKey.currentContext, isNotNull);
    expect(tester.widget<WorkspaceStarOrbitEmptyState>(orbit).brandMarkKey, slot.brandMarkKey);
    for (final text in [
      '拖入本地视频，即刻开始播放',
      '拖放视频、字幕或弹幕均可开始 · 支持本地目录 / WebDAV / Emby / Jellyfin',
      '打开本地视频', '添加本地番剧目录', '连接 NAS / 媒体库',
    ]) {
      expect(find.descendant(of: orbit, matching: find.text(text)), findsOneWidget);
    }
    await tester.pump(const Duration(seconds: 3));
    expect(tester.binding.hasScheduledFrame, isFalse);
    for (final keyboard in [false, true]) {
      if (keyboard) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      } else {
        await tester.tap(find.descendant(of: orbit, matching: find.text('Ctrl+K')));
      }
      await tester.pumpAndSettle();
      expect(find.byType(CommandPaletteOverlay), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    final ws = slot.workspaceCoordinator!;
    await tester.tap(find.text('连接 NAS / 媒体库'));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceSourcesView), findsOneWidget);
    await ws.saveEndpointDraft(WorkspaceSourceDraft(
      displayName: 'Local',
      protocol: MediaSourceProtocol.localDirectory,
      location: dir.path,
    ));
    ws.selectTab(WorkspaceTab.home);
    await tester.pumpAndSettle();
    expect(orbit, findsNothing);
    expect(find.byType(WorkspaceLibraryView), findsOneWidget);
    await fixture.seed();
    await ws.refresh();
    await tester.pumpAndSettle();
    expect(orbit, findsNothing);
    expect(find.byType(WorkspaceHomeView), findsOneWidget);
    expect(find.byKey(const ValueKey('workspace-continue-card-s-watching')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('recent shelf survives until cleared, then local actions work', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('vela_w4_local_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = emptyShellFixture(dir).controller;
    addTearDown(controller.dispose);
    final appearance = AppearanceStore(directory: dir);
    addTearDown(appearance.dispose);
    final ws = WorkspaceShellCoordinator(
      controller: controller,
      appearanceStore: appearance,
      localDirectoryPicker: () async => dir.path,
    );
    addTearDown(ws.dispose);
    final thumbs = ValueNotifier(<String, File>{});
    addTearDown(thumbs.dispose);
    final locator = p.join(dir.path, 'recent.mkv');
    await controller.historyStore.upsert(RecentWatchEntry(
      locator: locator, displayTitle: 'Recent', episodeKey: 'ep_1',
      lastPosition: Duration.zero, duration: const Duration(minutes: 20),
      lastOpenedAt: DateTime.now(),
    ));
    var imports = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: HomeLandingSlot(
      controller: controller,
      appearance: appearance.preferencesListenable,
      thumbnails: thumbs,
      brandMarkKey: GlobalKey(),
      hideBrandMark: false,
      onOpenControlCenter: () {},
      workspaceCoordinator: ws,
      onImportTap: () => imports++,
    ))));
    expect(find.byType(EmptyStageHome), findsOneWidget);
    expect(find.byType(WorkspaceStarOrbitEmptyState), findsNothing);
    await controller.historyStore.remove(locator);
    await ws.refresh();
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开本地视频'));
    expect(imports, 1);
    await tester.tap(find.text('添加本地番剧目录'));
    await tester.pumpAndSettle();
    expect(ws.activeTab, WorkspaceTab.sources);
    expect(ws.endpointModels.single.endpoint.baseUri, Uri.directory(dir.path));
    expect(ws.endpointModels.single.endpoint.displayName, p.basename(dir.path));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final about in [true, false]) {
    testWidgets('overlay feedback copies before opening from ${about ? "about" : "diagnostics"}', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      final status = ValueNotifier(testEnhancementStatus());
      addTearDown(controller.dispose);
      addTearDown(status.dispose);
      final drive = String.fromCharCode(90);
      final secret = '$drive:/Users/privateUser https://proxyUser:pw@proxy.invalid token=privateToken';
      final snapshot = StartupEnvironmentSnapshot(
        status: StartupStatus.ready,
        os: StartupOsInfo(productName: secret, major: 10, build: 26100),
        nativeError: secret,
      );
      expect(StartupDiagnosticsSummary.compose(snapshot: snapshot), contains('privateUser'));
      final events = <Object>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') events.add(call.arguments['text'] as String);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: ControlCenterOverlay(
        initialSection: about ? ControlCenterSection.about : ControlCenterSection.updatesAndDiagnostics,
        controller: controller,
        enhancementStatus: status,
        snapshotLoader: () async => snapshot,
        onOpenProjectLink: (uri) async => events.add(uri),
        onClose: () {},
        onImportRuntime: () async {},
        onRemoveRuntime: () async {},
        onSetEnhancementEnabled: (_) async {},
        onSelectEnhancementPreset: (_) async {},
        onRefreshPreflight: () async {},
      ))));
      await tester.pumpAndSettle();
      final button = find.byKey(ValueKey(about ? 'about-report-issue' : 'diagnostics-report-issue'));
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(events, hasLength(2));
      final text = events.first as String;
      final uri = events.last as Uri;
      expect(text, await IssueFeedbackHelper.buildRedactedIssueSummary(snapshot));
      expect(text, contains('系统版本: 10.0.26100'));
      expect(uri.origin, 'https://github.com');
      expect(uri.path, '/Moonhan2025/Vela-player/issues/new');
      expect(uri.queryParameters, {
        'template': 'bug_report.yml', 'version': kAppVersion, 'environment': text,
      });
      expect(uri.toString().length, lessThanOrEqualTo(2000));
      for (final marker in ['$drive:', 'privateUser', 'proxyUser', 'proxy.invalid', 'privateToken']) {
        expect('$text ${Uri.decodeComponent(uri.toString())}', isNot(contains(marker)));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  test('community forms match feedback fields and README links resolve', () {
    final root = p.normalize(p.absolute('..', '..'));
    String read(String path) => File(p.join(root, path)).readAsStringSync();
    const forms = '.github/ISSUE_TEMPLATE';
    final query = IssueFeedbackHelper.buildGitHubIssueUri(
      appVersion: kAppVersion, environmentSummary: '检测结果: ready',
    ).queryParameters;
    final bug = read('$forms/${query["template"]}');
    final ids = RegExp(r'^    id: (\w+)\s*$', multiLine: true)
        .allMatches(bug).map((m) => m[1]).toList();
    expect(ids, containsAll(query.keys.where((key) => key != 'template')));
    expect(ids, containsAll(['version', 'environment', 'steps', 'expected', 'actual', 'compliance']));
    expect(bug, contains('type: checkboxes'));
    expect(read('$forms/feature_request.yml'), contains('id: dependencies'));
    expect(read('$forms/config.yml'), contains('blank_issues_enabled: true'));
    expect(read('CONTRIBUTING.md'), contains('arch_guard.mjs'));
    final readme = read('README.md');
    expect(readme, isNot(contains('feat/stage1-v0107')));
    final links = RegExp(r'\]\(([^)]+)\)|(?:srcset|src|href)="([^"]+)"');
    final checked = <String>{};
    for (final match in links.allMatches(readme)) {
      final uri = Uri.parse(match[1] ?? match[2]!);
      if (uri.hasScheme || uri.path.isEmpty) continue;
      final target = Uri.decodeComponent(uri.path);
      final path = p.normalize(p.join(root, target));
      expect(p.isWithin(root, path), isTrue, reason: target);
      expect(FileSystemEntity.typeSync(path), isNot(FileSystemEntityType.notFound), reason: target);
      checked.add(target);
    }
    expect(checked, containsAll(['CHANGELOG.md', 'LICENSES', 'AGENTS.md', 'UPSTREAM.md']));
  });
}
