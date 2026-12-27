import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources/source_status.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources_view.dart';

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

void main() {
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
