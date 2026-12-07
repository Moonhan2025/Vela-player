// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

void main() {
  group('v0.10.5 W2C control center polish', () {
    testWidgets(
      'Corner case 1: ManagedRuntimeCard storage location moves to right of install row, aligns horizontally at 900px, and wraps cleanly at 420px with long custom path',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const longPath =
            r'D:\VeryLongCustomDirectoryName\NestedFolderOne\NestedFolderTwo\NestedFolderThree\vela_enhancement_runtime';

        Widget buildCard({required ManagedRuntimeSnapshot managed}) =>
            MaterialApp(
              home: Scaffold(
                body: EnhancementCenterPane(
                  status: testEnhancementStatus(
                    activation: EnhancementActivation.notConfigured,
                    runtimeRoot: '<自定义目录>',
                  ),
                  onImportRuntime: () async {},
                  onRemoveRuntime: () async {},
                  onSetEnabled: (_) async {},
                  onSelectPreset: (_) async {},
                  onRefreshPreflight: () async {},
                  managedRuntime: managed,
                  onStartManagedInstall: ({required bool includeRife}) async {},
                  onChangeManagedRoot: () async {},
                  onResetManagedRoot: () async {},
                ),
              ),
            );

        // Wide viewport: storage location is below license notice and to the right of install button.
        await tester.binding.setSurfaceSize(const Size(900, 900));
        await tester.pumpWidget(
          buildCard(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.notInstalled,
              isCustomLocation: false,
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final installBtn = find.byKey(
          const ValueKey<String>('managed-install-button'),
        );
        final storageRow = find.byKey(
          const ValueKey<String>('managed-storage-location-row'),
        );
        final changeBtn = find.byKey(
          const ValueKey<String>('managed-change-location'),
        );
        final licenseNotice = find.byKey(
          const ValueKey<String>('managed-license-notice'),
        );

        expect(installBtn, findsOneWidget);
        expect(storageRow, findsOneWidget);
        expect(changeBtn, findsOneWidget);

        // Moved out of card top (now below license notice) and aligned to the right of install button.
        expect(
          tester.getTopLeft(storageRow).dy,
          greaterThan(tester.getBottomLeft(licenseNotice).dy - 4),
        );
        expect(
          tester.getTopLeft(storageRow).dx,
          greaterThanOrEqualTo(tester.getTopRight(installBtn).dx),
        );
        expect(
          (tester.getCenter(changeBtn).dy - tester.getCenter(installBtn).dy)
              .abs(),
          lessThanOrEqualTo(2.0),
        );

        // Narrow 420px viewport with long custom path + reset button: zero overflow.
        await tester.binding.setSurfaceSize(const Size(420, 900));
        await tester.pumpWidget(
          buildCard(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.notInstalled,
              isCustomLocation: true,
              managedRootDisplay: longPath,
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('保存位置'), findsOneWidget);
        expect(find.text(longPath), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('managed-reset-location')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Corner case 2: Installed ManagedRuntimeCard places storage location to right of clear-cache/uninstall row, handles 420px long path, and disables during download',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        const longPath =
            r'E:\AnimeUpscaleStorage\ExtraLongFolderName\AnotherSubdirectory\vela_enhancement_runtime';

        Widget buildInstalled({
          required ManagedRuntimeSnapshot managed,
          EnhancementDownloadTaskState download =
              EnhancementDownloadTaskState.idle,
        }) =>
            MaterialApp(
              home: Scaffold(
                body: EnhancementCenterPane(
                  status: testEnhancementStatus(
                    activation: EnhancementActivation.active,
                    requested: EnhancementPreset.s2AjiBalanced,
                    resolvedSlot: 2,
                    runtimeSource: EnhancementRuntimeSource.managed,
                    runtimeRoot: '<自定义目录>',
                  ),
                  onImportRuntime: () async {},
                  onRemoveRuntime: () async {},
                  onSetEnabled: (_) async {},
                  onSelectPreset: (_) async {},
                  onRefreshPreflight: () async {},
                  managedRuntime: managed,
                  downloadState: download,
                  onClearDownloadCache: () async {},
                  onUninstallManagedRuntime: () async {},
                  onChangeManagedRoot: () async {},
                  onResetManagedRoot: () async {},
                ),
              ),
            );

        // Wide installed state: storage row is to the right of clear-cache / uninstall row.
        await tester.binding.setSurfaceSize(const Size(960, 900));
        await tester.pumpWidget(
          buildInstalled(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.installedFull,
              activeSource: EnhancementRuntimeSource.managed,
              installedBundleVersion: '3.12.5',
              targetBundleVersion: '3.12.5',
              hasBase: true,
              hasRife: true,
              isCustomLocation: false,
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        expect(
          find.byKey(const ValueKey<String>('managed-install-button')),
          findsNothing,
        );
        final clearCacheBtn = find.byKey(
          const ValueKey<String>('managed-clear-cache'),
        );
        final uninstallBtn = find.byKey(
          const ValueKey<String>('managed-uninstall-button'),
        );
        final storageRow = find.byKey(
          const ValueKey<String>('managed-storage-location-row'),
        );
        final changeBtn = find.byKey(
          const ValueKey<String>('managed-change-location'),
        );

        expect(clearCacheBtn, findsOneWidget);
        expect(uninstallBtn, findsOneWidget);
        expect(storageRow, findsOneWidget);
        expect(
          tester.getTopLeft(storageRow).dx,
          greaterThanOrEqualTo(tester.getTopRight(uninstallBtn).dx),
        );
        expect(
          (tester.getCenter(changeBtn).dy -
                  tester.getCenter(clearCacheBtn).dy)
              .abs(),
          lessThanOrEqualTo(2.0),
        );

        // Narrow 420px + long custom path + reset button in installed state: zero overflow.
        await tester.binding.setSurfaceSize(const Size(420, 900));
        await tester.pumpWidget(
          buildInstalled(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.installedFull,
              activeSource: EnhancementRuntimeSource.managed,
              installedBundleVersion: '3.12.5',
              targetBundleVersion: '3.12.5',
              hasBase: true,
              hasRife: true,
              isCustomLocation: true,
              managedRootDisplay: longPath,
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey<String>('managed-reset-location')),
          findsOneWidget,
        );

        // Downloading state disables storage location buttons as well as cache/uninstall buttons.
        await tester.pumpWidget(
          buildInstalled(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.installedFull,
              activeSource: EnhancementRuntimeSource.managed,
              installedBundleVersion: '3.12.5',
              targetBundleVersion: '3.12.5',
              hasBase: true,
              hasRife: true,
              isCustomLocation: true,
              managedRootDisplay: longPath,
            ),
            download: const EnhancementDownloadTaskState(
              phase: EnhancementDownloadPhase.downloading,
              profile: EnhancementInstallProfile.fullWithRife,
            ),
          ),
        );
        await tester.pump();
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey<String>('managed-change-location')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const ValueKey<String>('managed-reset-location')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester.widget<OutlinedButton>(clearCacheBtn).onPressed,
          isNull,
        );
        expect(
          tester.widget<OutlinedButton>(uninstallBtn).onPressed,
          isNull,
        );
      },
    );

    testWidgets(
      'Corner case 3: GeneralUpdatePane unifies three-row typography at body size, simplifies labels, and renders without squeeze or overflow at 360px/760px',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));

        double? renderedFontSize(String label) {
          final finder = find.text(label);
          expect(finder, findsOneWidget);
          final rich = tester.firstWidget<RichText>(
            find
                .descendant(of: finder, matching: find.byType(RichText))
                .first,
          );
          return rich.text.style?.fontSize;
        }

        for (final width in const <double>[760, 420, 360]) {
          await tester.binding.setSurfaceSize(Size(width, 720));
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: GeneralUpdatePane(
                  currentVersion: '0.10.5',
                  channel: 'stable',
                  onExportProfile: () async => null,
                  onImportProfile: () async => null,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          // Simplified labels
          expect(find.text('接收实验性版本'), findsOneWidget);
          expect(find.text('配置备份'), findsOneWidget);
          expect(find.text('配置文件'), findsOneWidget);
          expect(find.text('导入本地安装包'), findsOneWidget);

          // Old verbose labels removed
          expect(find.text('接收实验性版本（Pre-release / RC / Beta）'), findsNothing);
          expect(find.text('配置漫游备份（.vela-profile）'), findsNothing);
          expect(find.text('脱敏配置文件'), findsNothing);
          expect(find.text('导入本地 .exe / .zip'), findsNothing);

          // Uniform body font size across all 3 rows + values
          expect(renderedFontSize('当前版本'), VelaTypographyTokens.body);
          expect(renderedFontSize('发布渠道'), VelaTypographyTokens.body);
          expect(renderedFontSize('接收实验性版本'), VelaTypographyTokens.body);
          expect(renderedFontSize('0.10.5'), VelaTypographyTokens.body);
          expect(renderedFontSize('stable'), VelaTypographyTokens.body);

          // Left labels align vertically
          final versionX = tester.getTopLeft(find.text('当前版本')).dx;
          final channelX = tester.getTopLeft(find.text('发布渠道')).dx;
          final preX = tester.getTopLeft(find.text('接收实验性版本')).dx;
          expect((versionX - channelX).abs(), lessThanOrEqualTo(1.0));
          expect((versionX - preX).abs(), lessThanOrEqualTo(1.0));
        }
      },
    );

    testWidgets(
      'PlaybackSettingsPane wraps system default apps row in standard ControlCenterCard',
      (WidgetTester tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaybackSettingsPane(
                controller: controller,
                detectInstallMode: () async => UpdateInstallMode.installer,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final defaultAppsBtn = find.byKey(
          const ValueKey<String>('playback-system-default-apps'),
        );
        expect(defaultAppsBtn, findsOneWidget);

        final cardAncestor = find.ancestor(
          of: defaultAppsBtn,
          matching: find.byType(ControlCenterCard),
        );
        expect(cardAncestor, findsOneWidget);

        final lowMemoryCard = find.ancestor(
          of: find.byKey(const ValueKey<String>('playback-low-memory-mode')),
          matching: find.byType(ControlCenterCard),
        );
        final hwdecCard = find.ancestor(
          of: find.byKey(const ValueKey<String>('playback-hwdec-switch')),
          matching: find.byType(ControlCenterCard),
        );

        BoxDecoration cardDecoration(Finder cardFinder) {
          final container = tester.widget<Container>(
            find
                .descendant(
                  of: cardFinder,
                  matching: find.byType(Container),
                )
                .first,
          );
          return container.decoration! as BoxDecoration;
        }

        final defaultDeco = cardDecoration(cardAncestor);
        final lowMemDeco = cardDecoration(lowMemoryCard);
        final hwdecDeco = cardDecoration(hwdecCard);
        expect(defaultDeco.color, lowMemDeco.color);
        expect(defaultDeco.color, hwdecDeco.color);
        expect(defaultDeco.borderRadius, lowMemDeco.borderRadius);
        expect(defaultDeco.borderRadius, hwdecDeco.borderRadius);
        expect(defaultDeco.border, lowMemDeco.border);
        expect(defaultDeco.border, hwdecDeco.border);
      },
    );

    testWidgets(
      'All control center panes remove redundant English parenthetical copy while preserving license compliance and diagnostics summary',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final settings = AppSettingsStore(persistToDisk: false);
        addTearDown(settings.dispose);
        final controller = createControlCenterTestController(
          settingsStore: settings,
        );
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.setLowMemoryMode(true));

        final status = ValueNotifier<EnhancementStatus>(
          testEnhancementStatus(
            activation: EnhancementActivation.active,
            tier: EnhancementGpuTier.officialSm89,
          ),
        );
        addTearDown(status.dispose);

        const forbiddenStrings = <String>[
          '减弱动画（Reduce Motion）',
          '自动连播跳过非正片（OP / ED / PV / SP）',
          '允许双开（多实例）',
          '源码直通（S/PDIF Bitstream）',
          '复读爆发合并（×N）',
          'NVIDIA AI 增强（AJI 原生加速）',
          '官方验证基线 RTX 40（sm89）',
          'RTX 20/30（sm75–sm86）试运行',
          '接收实验性版本（Pre-release / RC / Beta）',
          '配置漫游备份（.vela-profile）',
          '脱敏配置文件',
          '导入本地 .exe / .zip',
        ];

        void assertNoForbiddenStrings() {
          for (final text in forbiddenStrings) {
            expect(find.textContaining(text), findsNothing, reason: text);
          }
        }

        // 1. PlaybackSettingsPane
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaybackSettingsPane(
                controller: controller,
                detectInstallMode: () async => UpdateInstallMode.installer,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        assertNoForbiddenStrings();
        expect(find.text('减弱动画'), findsOneWidget);
        expect(find.text('自动连播跳过非正片'), findsOneWidget);
        expect(find.text('允许双开'), findsOneWidget);

        // 2. AudioSettingsPane
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AudioSettingsPane(coordinator: controller.audioCoordinator),
            ),
          ),
        );
        await tester.pump();
        assertNoForbiddenStrings();
        expect(find.text('源码直通'), findsOneWidget);
        expect(
          controller.audioCoordinator.preferencesNotifier.value
              .wasapiExclusiveEnabled,
          isFalse,
        );

        // 3. DanmakuSettingsPane
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DanmakuSettingsPane(controller: controller)),
          ),
        );
        await tester.pump();
        assertNoForbiddenStrings();
        expect(find.text('复读爆发合并'), findsOneWidget);

        // 4. EnhancementCenterPane (uninstalled for license check + sm89/sm75 labels)
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnhancementCenterPane(
                status: status.value,
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnabled: (_) async {},
                onSelectPreset: (_) async {},
                onRefreshPreflight: () async {},
              ),
            ),
          ),
        );
        await tester.pump();
        assertNoForbiddenStrings();
        expect(find.text('NVIDIA AI 增强'), findsOneWidget);
        expect(find.text('推荐配置 RTX 40 系列'), findsOneWidget);
        final licenseWidget = tester.widget<Text>(
          find.byKey(const ValueKey<String>('managed-license-notice')),
        );
        expect(licenseWidget.data, contains('GPL-2.0'));
        expect(licenseWidget.data, contains('unresolved'));

        // Also check tryRunSm75To86 label
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnhancementCenterPane(
                status: testEnhancementStatus(
                  activation: EnhancementActivation.active,
                  tier: EnhancementGpuTier.tryRunSm75To86,
                ),
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnabled: (_) async {},
                onSelectPreset: (_) async {},
                onRefreshPreflight: () async {},
              ),
            ),
          ),
        );
        await tester.pump();
        assertNoForbiddenStrings();
        expect(find.text('RTX 20/30 系列（试运行）'), findsOneWidget);

        // 5. DiagnosticsPane (UI title simplified, copied plain text retains technical marker)
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              copied =
                  (call.arguments as Map<Object?, Object?>)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DiagnosticsPane(
                controller: controller,
                enhancementStatus: status,
                snapshotLoader: () async =>
                    const StartupEnvironmentSnapshot(status: StartupStatus.ready),
              ),
            ),
          ),
        );
        await tester.pump();
        assertNoForbiddenStrings();
        expect(find.text('NVIDIA AI 增强'), findsOneWidget);

        final copyBtn = find.byKey(
          const ValueKey<String>('diagnostics-copy-summary'),
        );
        await tester.ensureVisible(copyBtn);
        await tester.tap(copyBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(copied, contains('--- 增强状态（NVIDIA AI 增强 · AJI 原生加速）---'));
      },
    );
  });
}
