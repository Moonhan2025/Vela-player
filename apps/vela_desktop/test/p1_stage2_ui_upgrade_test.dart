import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        createControlCenterTestController,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

final VelaVisualTokens _tokens = VelaVisualTokens.fromPreferences(
  AppearancePreferences.defaults,
);

MockClient _fakeBangumiClient() => MockClient((request) async {
  final path = request.url.path;
  if (path.endsWith('/v0/search/subjects')) {
    return http.Response(
      '{"total":1,"limit":20,"offset":0,"data":[{"id":101,"name":"Frieren","name_cn":"葬送的芙莉莲","eps":28,"type":2,"images":{"large":""}}]}',
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    );
  }
  if (path.endsWith('/v0/subjects/101')) {
    return http.Response(
      '{"id":101,"name":"Frieren","name_cn":"葬送的芙莉莲","summary":"旅途故事","eps":28,"type":2,"images":{"large":""}}',
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    );
  }
  if (path.endsWith('/v0/episodes')) {
    return http.Response(
      '{"total":1,"limit":100,"offset":0,"data":[{"id":1001,"type":0,"sort":1,"ep":1,"name":"冒险的终点","name_cn":"冒险的终点"}]}',
      200,
      headers: const <String, String>{'content-type': 'application/json'},
    );
  }
  return http.Response('{"total":0,"limit":20,"offset":0,"data":[]}', 200);
});

void main() {
  testWidgets(
    'WorkspaceTopBar displays 4 tabs in order without overflow at 1280x720 and 1920x1080',
    (tester) async {
      for (final size in const <Size>[Size(1280, 720), Size(1920, 1080)]) {
        await tester.binding.setSurfaceSize(size);
        WorkspaceTab selected = WorkspaceTab.home;
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: _tokens,
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) => WorkspaceTopBar(
                    activeTab: selected,
                    onTabSelected: (tab) => setState(() => selected = tab),
                    onSearchTap: () {},
                    onImportTap: () {},
                    onOpenSettings: () {},
                    onMinimizeWindow: () {},
                    onToggleMaximize: () {},
                    onCloseWindow: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('首页'), findsOneWidget);
        expect(find.text('发现'), findsOneWidget);
        expect(find.text('番剧库'), findsOneWidget);
        expect(find.text('片源'), findsOneWidget);

        await tester.tap(find.text('发现'));
        await tester.pumpAndSettle();
        expect(selected, WorkspaceTab.discovery);
      }
      await tester.binding.setSurfaceSize(null);
    },
  );

  testWidgets(
    'Online Hero fallback shows seasonal anime when local catalog is empty, opens WorkDetailView on CTA, and keeps discovery alive across tabs & Esc',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_p1_stage2_');
      final dataDir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': tempDir.path,
      });
      Directory(dataDir.rootPath).createSync(recursive: true);
      final timing = StartupTimingRecorder()..startMain();
      timing.markAppFirstFrame();
      final library = DesktopLibrary(
        dataDir,
        recorder: timing,
        endOfFrame: () async {},
      );
      await tester.runAsync(() => library.ready());
      final backend = MultiSourceTestBackend();
      final appearance = AppearanceStore(directory: tempDir);
      final shortcuts = ShortcutCoordinator(directory: tempDir);
      final controller = VelaPlayerController(
        playerBackend: backend,
        runtimeConfig: kTestRuntimeConfig,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        settingsStore: AppSettingsStore(persistToDisk: false),
        catalogRepository: library.repository,
        library: library,
        credentialStore: MemoryCredentialStore(),
        dataDir: dataDir,
        enableLocalFontProbe: false,
      );
      addTearDown(() async {
        controller.dispose();
        await backend.dispose().timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        appearance.dispose();
        shortcuts.dispose();
        await library.close().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        try {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        } catch (_) {}
      });

      const subject = BangumiSubjectCandidate(
        id: 101,
        name: 'Frieren',
        nameCn: '葬送的芙莉莲',
        episodeCount: 28,
        type: 2,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: VelaShellPage(
            controller: controller,
            startupArgs: const <String>['skip'],
            appearanceStore: appearance,
            shortcutCoordinator: shortcuts,
            streamStoreFactory: () => BangumiDiscoveryStore(
              client: HttpBangumiSearchClient(client: _fakeBangumiClient()),
            ),
            onlineDiscoveryHeroLoader: () async =>
                const <BangumiSubjectCandidate>[subject],
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      for (var i = 0;
          i < 40 && find.byType(WorkspaceCinemaHero).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }

      // No floating StreamHomeEntry pill or hint banner.
      expect(
        find.byKey(const ValueKey<String>('home-stream-discovery-entry')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('home-stream-sources-entry')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('home-stream-hint')),
        findsNothing,
      );

      // Cinema Hero fallback renders the online seasonal anime with unified 选集 button.
      expect(find.byType(WorkspaceCinemaHero), findsOneWidget);
      expect(find.text('葬送的芙莉莲'), findsOneWidget);
      expect(find.text('查看与播放'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('workspace-hero-drawer-button')),
        findsOneWidget,
      );

      bool focusedWithin(String key) {
        final primary = FocusManager.instance.primaryFocus?.context;
        return find.descendant(
          of: find.byKey(ValueKey<String>(key)),
          matching: find.byElementPredicate((element) => element == primary),
        ).evaluate().isNotEmpty;
      }

      // Tab through the window controls before mixing keyboard and mouse.
      const drawer = 'workspace-hero-drawer-button';
      for (var i = 0; i < 20 && !focusedWithin(drawer); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(focusedWithin(drawer), isTrue);

      // Clicking 查看与播放 switches to 发现 tab and opens WorkDetailView directly.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-hero-primary-cta')),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        final detail = find.byType(WorkDetailView);
        if (detail.evaluate().isNotEmpty &&
            !tester.widget<WorkDetailView>(detail).model.isLoading) {
          break;
        }
      }
      await tester.pump();
      expect(find.byType(WorkDetailView), findsOneWidget);

      // Clicking ← 返回 immediately after opening from 首页 restores 首页 (not 发现).
      expect(focusedWithin('workspace-window-close'), isFalse);
      await tester.tap(
        find.byKey(const ValueKey<String>('stream-workspace-back-work')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(WorkDetailView), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('workspace-hero-primary-cta')),
        findsOneWidget,
      );

      expect(focusedWithin(drawer), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focusedWithin('workspace-window-close'), isFalse);
      final primary = FocusManager.instance.primaryFocus?.context;
      expect(primary, isNotNull);
      primary!.visitAncestorElements((element) {
        final widget = element.widget;
        if (widget is Offstage) expect(widget.offstage, isFalse);
        return true;
      });

      // Re-open WorkDetailView from 首页, then verify manual sidebar tab switch clears return tab.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-hero-primary-cta')),
      );
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        final detail = find.byType(WorkDetailView);
        if (detail.evaluate().isNotEmpty &&
            !tester.widget<WorkDetailView>(detail).model.isLoading) {
          break;
        }
      }
      await tester.pump();
      expect(find.byType(WorkDetailView), findsOneWidget);

      // Switching away to 番剧库 keeps 发现 mounted offstage with TickerMode disabled.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sidebar-tab-library')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(WorkDetailView), findsNothing);
      final offstageHost = tester.widget<Offstage>(
        find.byKey(
          const ValueKey<String>('stream-workspace-host'),
          skipOffstage: false,
        ),
      );
      expect(offstageHost.offstage, isTrue);
      final tickerMode = tester.widget<TickerMode>(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('stream-workspace-host'),
            skipOffstage: false,
          ),
          matching: find.byType(TickerMode, skipOffstage: false),
          skipOffstage: false,
        ).first,
      );
      expect(tickerMode.enabled, isFalse);

      // Returning to 发现 restores the exact WorkDetailView state.
      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sidebar-tab-discovery')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(WorkDetailView), findsOneWidget);

      // Pressing Esc returns from WorkDetailView to StreamDiscoveryView (no top-level back button).
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(WorkDetailView), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-discovery')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('stream-discovery-back')),
        findsNothing,
      );

      // Pressing Esc at StreamDiscoveryView root keeps the user on 发现 tab.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-discovery')),
        findsOneWidget,
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    },
  );

  testWidgets(
    'Unified 片源 tab defaults to 在线片源 when no local endpoints exist and switches cleanly to 本地与媒体库',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('vela_p1_sources_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final appearance = AppearanceStore(directory: tempDir);
      addTearDown(appearance.dispose);
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final ws = WorkspaceShellCoordinator(
        controller: controller,
        appearanceStore: appearance,
        allowRemoteCoverFetch: false,
        allowFrameExtraction: false,
      );
      addTearDown(ws.dispose);
      ws.selectTab(WorkspaceTab.sources);

      final thumbnails = ValueNotifier<Map<String, File>>(const {});
      addTearDown(thumbnails.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: _tokens,
            child: Scaffold(
              body: HomeLandingSlot(
                controller: controller,
                appearance: appearance.preferencesListenable,
                thumbnails: thumbnails,
                brandMarkKey: GlobalKey(),
                hideBrandMark: false,
                onOpenControlCenter: () {},
                workspaceCoordinator: ws,
                onlineSourcesBuilder: (_) => const SizedBox(
                  key: ValueKey<String>('fake-online-sources-pane'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(ws.activeSourcesSegment, WorkspaceSourcesSegment.online);
      expect(
        find.byKey(const ValueKey<String>('fake-online-sources-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('workspace-sources-segment-local')),
      );
      await tester.pumpAndSettle();
      expect(ws.activeSourcesSegment, WorkspaceSourcesSegment.local);
      expect(find.byType(WorkspaceSourcesView), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('fake-online-sources-pane')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'StreamWorkspace embedded rules mode hides redundant back header',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: _tokens,
            child: const Scaffold(
              body: StreamWorkspace(
                initialDestination: StreamWorkspaceDestination.rules,
                embedded: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('stream-workspace-back-rules')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('stream-workspace-rules')),
        findsOneWidget,
      );
    },
  );
}
