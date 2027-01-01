import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart' show LocalWatchHistoryStore;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources/source_status.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources_view.dart';

import '../../control_center_ui_test.dart';
import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

const _darkPrefs = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.chromaticDark,
  homeLayoutMode: HomeLayoutMode.cinemaFocus,
);

const _lightPrefs = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.chromaticLight,
  homeLayoutMode: HomeLayoutMode.cinemaFocus,
);

const _oledPrefs = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.oledBlack,
  homeLayoutMode: HomeLayoutMode.cinemaFocus,
);

Widget _wrap(Widget child, AppearancePreferences prefs) {
  final tokens = VelaVisualTokens.fromPreferences(prefs);
  return MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Scaffold(
        backgroundColor: tokens.canvasColor,
        body: child,
      ),
    ),
  );
}

StreamDiscoveryPageResult _page(List<BangumiSubjectCandidate> items) =>
    StreamDiscoveryPageResult(
      status: StreamDiscoveryPageStatus.complete,
      items: items,
    );

List<BangumiSubjectCandidate> _sampleSubjects(int count) => List.generate(
  count,
  (i) => BangumiSubjectCandidate(
    id: i + 1,
    name: 'Sample Show ${i + 1}',
    nameCn: '测试新番 ${i + 1}',
  ),
);

WorkspaceSourceEndpointModel _embyEndpoint({
  required ConnectionReport report,
  WorkspaceSourceScanProgress? scanProgress,
}) {
  return WorkspaceSourceEndpointModel(
    endpoint: MediaSourceEndpoint(
      endpointId: 'emby-test',
      kind: MediaSourceKind.privateCloud,
      protocol: MediaSourceProtocol.emby,
      displayName: 'Emby 客厅媒体库',
      baseUri: Uri.parse('https://emby.example.com:8920'),
      credentialRef: 'cred-test',
      lastScannedAt: DateTime.utc(2026, 12, 20, 8, 15),
    ),
    availability: report.ok
        ? SourceItemAvailability.available
        : SourceItemAvailability.offline,
    connectionReport: report,
    seriesCount: 42,
    episodeCount: 512,
    scanProgress: scanProgress,
  );
}

class _ScanLibrary extends WorkspaceLibraryCoordinator {
  _ScanLibrary({super.catalogRepository, super.dataDir}) : super(remoteAdapterFactory: (_, _) => null);
  Completer<void>? nextRead;
  final cancellations = <String>[];
  @override
  Future<LibraryCatalogRepository?> ensureRepository() async {
    final held = nextRead;
    nextRead = null;
    if (held != null) await held.future;
    return super.ensureRepository();
  }
  @override
  Future<ConnectionReport> testEndpointConnection(MediaSourceEndpoint endpoint) async =>
      ConnectionReport(status: ConnectionStatus.ok);
  @override
  Future<WorkspaceScanSummary> scanEndpoint(String id) => id == 'other'
      ? Future.value(const WorkspaceScanSummary(endpointId: 'other', succeeded: true, relinked: 1))
      : super.scanEndpoint(id);
  @override
  Future<void> cancelEndpointScan(String endpointId) {
    cancellations.add(endpointId);
    return super.cancelEndpointScan(endpointId);
  }
}

class _ScanPlayer extends VelaPlayerController {
  _ScanPlayer(this.workspaceLibrary, VelaDataDir data) : super(
    runtimeConfig: kTestRuntimeConfig, playerBackend: ControlCenterFakePlayerBackend(),
    qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: ControlCenterFakeMediaProvider(),
    historyStore: LocalWatchHistoryStore(persistToDisk: false), dataDir: data,
  );
  @override
  final _ScanLibrary workspaceLibrary;
}

void main() {
  testWidgets('source cancellation is visible until the suspended scan settles', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('source-cancel-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    final fixture = emptyShellFixture(dir).controller;
    addTearDown(fixture.dispose);
    final repo = fixture.workspaceLibrary.currentRepository!;
    final endpoint = _embyEndpoint(report: ConnectionReport(status: ConnectionStatus.ok)).endpoint;
    final id = endpoint.endpointId;
    await repo.catalogTransaction((tx) async {
      await tx.putEndpoint(endpoint);
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'other', kind: MediaSourceKind.privateCloud,
          protocol: MediaSourceProtocol.jellyfin, displayName: 'Other', baseUri: Uri.parse('https://other.invalid')));
    });
    final library = _ScanLibrary(catalogRepository: repo, dataDir: data);
    addTearDown(library.dispose);
    final player = _ScanPlayer(library, data);
    addTearDown(player.dispose);
    final appearance = AppearanceStore(directory: dir);
    addTearDown(appearance.dispose);
    final shell = WorkspaceShellCoordinator(controller: player, appearanceStore: appearance,
        allowRemoteCoverFetch: false, allowFrameExtraction: false);
    addTearDown(shell.dispose);
    await shell.refresh();
    await shell.testEndpointConnection(id);
    shell.selectEndpoint(id);
    late Future<void> pending;
    await tester.pumpWidget(_wrap(ListenableBuilder(listenable: shell, builder: (_, _) => WorkspaceSourcesView(
      endpoints: shell.endpointModels, selectedEndpointId: shell.selectedEndpointId,
      onSelectEndpoint: shell.selectEndpoint, onScanEndpoint: (key) { pending = shell.scanEndpoint(key); },
      onCancelScan: (key) => unawaited(shell.cancelEndpointScan(key)),
    )), _darkPrefs));
    final scan = find.byKey(const ValueKey('workspace-sources-scan'));
    final cancel = find.byKey(const ValueKey('workspace-sources-cancel-scan'));
    final held = library.nextRead = Completer<void>();
    await tester.tap(scan);
    try {
      await tester.pump();
      expect(find.text('正在扫描片源…'), findsOneWidget);
      await tester.tap(cancel);
      expect(shell.endpointModels.singleWhere((e) => e.scanProgress != null).scanProgress?.statusLabel, '正在取消扫描…');
      await shell.cancelEndpointScan(id);
      await tester.pump();
      expect(find.text('正在取消扫描…'), findsOneWidget);
      expect(find.text('已连接 · 取消中'), findsOneWidget);
      expect(tester.widget<OutlinedButton>(cancel).onPressed, isNull);
      expect(library.cancellations, [id]);
      await tester.tap(find.byKey(const ValueKey('workspace-source-item-other')));
      await tester.pump();
      expect(scan, findsOneWidget);
      await shell.scanEndpoint('other');
      expect(player.activeToast?.title, '扫描完成，已恢复 1 个文件的关联');
      shell.selectEndpoint(id);
      await tester.pump();
      expect(tester.widget<OutlinedButton>(cancel).onPressed, isNull);
      expect(shell.isScanning, isTrue);
      // Hold the subsequent catalog refresh. Settling a scan must remove
      // its disabled cancel action even when the next read cannot finish.
      final refresh = library.nextRead = Completer<void>();
      held.complete();
      try {
        await tester.pump();
        expect(library.nextRead, isNull);
        expect(shell.isScanning, isFalse);
        expect(scan, findsOneWidget);
        expect(cancel, findsNothing);
        expect(find.text('已连接 · 取消中'), findsNothing);
      } finally {
        refresh.complete();
      }
    } finally {
      if (!held.isCompleted) held.complete();
      await pending;
    }
    await tester.pump();
    expect(player.activeToast?.title, '已取消扫描');
    expect(player.activeToast?.subtitle, isNull);
    expect(shell.isScanning, isFalse);
    expect(scan, findsOneWidget);
    await shell.scanEndpoint(id);
    expect(player.activeToast?.title, '扫描失败');
    expect(player.activeToast?.subtitle, isNotEmpty);
    expect(shell.endpointModels.every((e) => e.scanProgress == null), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    shell.dispose();
    await shell.cancelEndpointScan(id);
    expect(library.cancellations, [id]);
  });

  for (final size in const <Size>[Size(1280, 720), Size(1920, 1080)]) {
    testWidgets(
      'discovery removes redundant headings while retaining navigation and actions at ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final favorites = <int>{1};
        await tester.pumpWidget(
          _wrap(
            StreamDiscoveryView(
              hasConfiguredSources: true,
              favoriteIds: favorites,
              onOpenSubject: (_) {},
              onManageSources: () {},
              onToggleFavorite: (_) {},
              loadCurrentSeason: (_) async => _page(_sampleSubjects(12)),
              loadPopular: (_) async => _page(_sampleSubjects(6)),
              loadFavorites: (_) async => _page(_sampleSubjects(2)),
            ),
            _darkPrefs,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('发现'), findsOneWidget);
        for (final label in const <String>[
          '季度新番',
          '放送日历',
          '热门排行',
          '我的追番',
          '番剧索引',
        ]) {
          expect(find.text(label), findsOneWidget);
        }
        expect(
          find.byKey(const ValueKey('stream-discovery-refresh-currentSeason')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('stream-discovery-favorite-currentSeason-1')),
          findsOneWidget,
        );

        // Redundant subtitle and section toolbar titles are gone.
        expect(find.text('按需浏览当季、日历与热门，搜索并收藏作品'), findsNothing);
        expect(find.text('本季新番'), findsNothing);

        // Inline refresh aligns horizontally with the pill bar row on desktop.
        final tabCenterY = tester
            .getCenter(find.byKey(const ValueKey('stream-discovery-tab-currentSeason')))
            .dy;
        final refreshCenterY = tester
            .getCenter(find.byKey(const ValueKey('stream-discovery-refresh-currentSeason')))
            .dy;
        expect((tabCenterY - refreshCenterY).abs(), lessThan(8));

        // Switch to popular and favorites tabs — still no redundant headings.
        await tester.tap(find.byKey(const ValueKey('stream-discovery-tab-popular')));
        await tester.pumpAndSettle();
        expect(find.text('热门作品'), findsNothing);
        expect(
          find.byKey(const ValueKey('stream-discovery-refresh-popular')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('stream-discovery-tab-favorites')));
        await tester.pumpAndSettle();
        expect(find.text('追番与收藏'), findsNothing);
        expect(
          find.byKey(const ValueKey('stream-discovery-refresh-favorites')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'sources view quiets routine success and stats while elevating active scanning',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final okEndpoint = _embyEndpoint(
        report: ConnectionReport(
          status: ConnectionStatus.ok,
          serverName: 'Emby',
          serverVersion: '4.8.10.0',
          latencyMs: 14,
        ),
        scanProgress: const WorkspaceSourceScanProgress(
          statusLabel: '正在扫描新番目录',
          processedCount: 18,
          totalCount: 42,
          fraction: 0.43,
        ),
      );

      await tester.pumpWidget(
        _wrap(
          WorkspaceSourcesView(
            endpoints: [okEndpoint],
            selectedEndpointId: okEndpoint.endpoint.endpointId,
            onSelectEndpoint: (_) {},
            onTestConnection: (_) {},
            onCancelScan: (_) {},
          ),
          _darkPrefs,
        ),
      );
      await tester.pumpAndSettle();

      // Routine OK keeps key + text but drops loud ConnectionReportBanner box.
      expect(
        find.byKey(const ValueKey('workspace-sources-connection-report')),
        findsOneWidget,
      );
      expect(find.byType(ConnectionReportBanner), findsNothing);
      expect(
        find.textContaining('连接成功 · Emby · 4.8.10.0 · 14 ms'),
        findsOneWidget,
      );

      // Active scan card is elevated with crisp 6px progress bar + % readout.
      expect(
        find.byKey(const ValueKey('workspace-sources-active-scan-card')),
        findsOneWidget,
      );
      expect(find.text('正在扫描新番目录'), findsOneWidget);
      expect(find.text('18 / 42 · 43%'), findsOneWidget);
      final progress = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(progress.minHeight, 6);

      // Stats use a flat strip instead of triple StatCard boxes.
      expect(
        find.byKey(const ValueKey('workspace-sources-stats-strip')),
        findsOneWidget,
      );
      expect(find.byType(StatCard), findsNothing);
      expect(find.text('已索引'), findsOneWidget);
      expect(find.text('42 部 / 512 集'), findsOneWidget);
      expect(find.text('凭据保护'), findsOneWidget);
      expect(find.text('上次扫描'), findsOneWidget);
    },
  );

  testWidgets('sources view keeps connection errors prominent', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final failEndpoint = _embyEndpoint(
      report: ConnectionReport(status: ConnectionStatus.unreachable),
    );
    await tester.pumpWidget(
      _wrap(
        WorkspaceSourcesView(
          endpoints: [failEndpoint],
          selectedEndpointId: failEndpoint.endpoint.endpointId,
          onSelectEndpoint: (_) {},
          onTestConnection: (_) {},
        ),
        _lightPrefs,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ConnectionReportBanner), findsOneWidget);
    expect(
      find.byKey(const ValueKey('workspace-sources-connection-report')),
      findsOneWidget,
    );
    expect(find.byType(StatCard), findsNothing);
  });

  testWidgets(
    'home matrix keeps reduced film grain in dark cinemaFocus and hides it in light and OLED',
    (tester) async {
      final grain = find.byKey(const ValueKey('cinema-film-grain'));
      final tint = ValueNotifier<int?>(0xff3355dd);
      addTearDown(tint.dispose);

      Widget host(AppearancePreferences prefs) => _wrap(
        HomeMatrixBackground(
          cinemaHeroEdge: 320,
          ambientTintArgb: tint,
          child: const SizedBox.expand(),
        ),
        prefs,
      );

      await tester.pumpWidget(host(_darkPrefs));
      await tester.pump();
      expect(grain, findsOneWidget);
      final raw = tester.widget<RawImage>(
        find.descendant(of: grain, matching: find.byType(RawImage)),
      );
      final tile = raw.image!;
      final data = await tester.runAsync(
        () => tile.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      expect(data, isNotNull);
      var nonZeroAlpha = 0;
      var totalAlpha = 0;
      for (var i = 3; i < data!.lengthInBytes; i += 4) {
        final a = data.getUint8(i);
        if (a > 0) {
          nonZeroAlpha++;
          totalAlpha += a;
        }
      }
      final totalPixels = tile.width * tile.height;
      // Reduced density (~10% points per pass over two passes, well under old 50%+).
      expect(nonZeroAlpha / totalPixels, lessThan(0.25));
      // Reduced mean alpha (~1.1/255 vs old ~22/255, >20x quieter grain energy).
      expect(totalAlpha / totalPixels, lessThan(2.5));

      await tester.pumpWidget(host(_lightPrefs));
      await tester.pump();
      expect(grain, findsNothing);

      await tester.pumpWidget(host(_oledPrefs));
      await tester.pump();
      expect(grain, findsNothing);
    },
  );
}
