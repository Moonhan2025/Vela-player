import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/update/index.dart';

const VelaRuntimeConfig kTestRuntimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

/// Builds an immutable status snapshot for tests (never persisted anywhere).
EnhancementStatus testEnhancementStatus({
  EnhancementActivation activation = EnhancementActivation.active,
  bool enabled = true,
  EnhancementPreset requested = EnhancementPreset.s1UpscaleRife,
  EnhancementGpuTier tier = EnhancementGpuTier.officialSm89,
  List<EnhancementMissingItem> items = const <EnhancementMissingItem>[],
  int? resolvedSlot = 1,
  String runtimeRoot = '<BYOR>',
  EnhancementRuntimeSource? runtimeSource,
  String gpuLabel = 'NVIDIA GeForce RTX 4070 SUPER',
  String? lastError,
}) {
  final effective =
      activation == EnhancementActivation.active ? requested : EnhancementPreset.s0Passthrough;
  final inferredSource = runtimeSource ??
      (runtimeRoot.contains('managed')
          ? EnhancementRuntimeSource.managed
          : (runtimeRoot.contains('BYOR')
              ? EnhancementRuntimeSource.byor
              : EnhancementRuntimeSource.none));
  return EnhancementStatus(
    enabled: enabled && activation != EnhancementActivation.disabled,
    requestedPreset: requested,
    effectivePreset: effective,
    activation: activation,
    gpuTier: tier,
    runtimeSource: inferredSource,
    gpuLabel: gpuLabel,
    runtimeRootDisplay: runtimeRoot,
    resolvedSlot: resolvedSlot,
    preflight: EnhancementPreflightResult(gpuTier: tier, items: items),
    bypassReason: activation == EnhancementActivation.bypassed
        ? EnhancementBypassReason.sourceOutOfRange
        : null,
    lastError: lastError,
  );
}

const EnhancementMissingItem kNvinferMissing = EnhancementMissingItem(
  id: EnhancementCheckId.nvinferMissing,
  label: '缺少 nvinfer_11.dll',
  hint: '需要 TensorRT 11.4 运行时；请导入完整的自备运行时目录。',
  blocking: true,
);

const EnhancementMissingItem kByorNotVerified = EnhancementMissingItem(
  id: EnhancementCheckId.byorNotVerified,
  label: '运行时代码未校验',
  hint: '尚未完成 BYOR 校验，增强可能不可用。',
  blocking: false,
);

void main() {
  group('ControlCenterOverlay', () {
    testWidgets('renders eight ordered rail sections and closes from the header', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      var closed = 0;
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              onClose: () => closed++,
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pump();

      const expectedOrder = [
        'playback', 'startup', 'appearance', 'video', 'enhancement', 'audio',
        'subtitles', 'danmaku', 'shortcuts', 'library', 'network',
        'updatesAndDiagnostics', 'about',
      ];
      expect(ControlCenterSection.values.map((section) => section.name), expectedOrder);
      final navigation = expectedOrder.map((name) =>
        find.byKey(ValueKey<String>('control-center-nav-$name')),
      );
      final rows = navigation.map((row) => tester.getTopLeft(row).dy).toList();
      expect(rows, [...rows]..sort());
      expect(
        find.byKey(const ValueKey<String>('control-center-playback-pane')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-enhancement-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-danmaku')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-danmaku-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-updatesAndDiagnostics')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-general-pane')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-about')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-about-pane')),
        findsOneWidget,
      );

      expect(find.text('关闭 (Esc)'), findsNothing);
      expect(find.text('版本 0.9.4 · 渠道 m5'), findsNothing);
      expect(find.byKey(const ValueKey<String>('control-center-close')), findsNothing);
      expect(find.byTooltip('关闭 (Esc)'), findsNothing);
      final closeBtn = find.byWidgetPredicate(
        (w) => w is Icon && w.semanticLabel == '关闭',
      );
      expect(closeBtn, findsOneWidget);
      await tester.tap(closeBtn);
      await tester.pump();
      expect(closed, 1);
      await _drainSelfUpdateLoad(tester, controller);
    });

    testWidgets('initial diagnostics section mounts directly', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              initialSection: ControlCenterSection.updatesAndDiagnostics,
              initialShowDiagnostics: true,
              onClose: () {},
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsOneWidget,
      );
      await _drainSelfUpdateLoad(tester, controller);
    });

    testWidgets('Escape and Ctrl+Shift+D route to onClose', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
      var closed = 0;

      Widget build() => MaterialApp(
        home: Scaffold(
          body: ControlCenterOverlay(
            controller: controller,
            enhancementStatus: status,
            initialSection: ControlCenterSection.enhancement,
            onClose: () => closed++,
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnhancementEnabled: (_) async {},
            onSelectEnhancementPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      );

      await tester.pumpWidget(build());
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, 1);

      await tester.pumpWidget(build());
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(closed, 2);
    });

    testWidgets('KeyRepeatEvent is ignored; KeyDownEvent still closes', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
      var closed = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              initialSection: ControlCenterSection.enhancement,
              onClose: () => closed++,
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pump();

      // OS key-repeat of Escape must not close the centre.
      await simulateKeyRepeatEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, 0);

      // OS key-repeat of a held Ctrl+Shift+D must not re-toggle.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await simulateKeyRepeatEvent(LogicalKeyboardKey.keyD);
      await tester.pump();
      expect(closed, 0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

      // A real key-down still closes exactly once.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, 1);
    });

    testWidgets('900x600 and narrower windows render every pane without overflow', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(900, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(
        testEnhancementStatus(
          activation: EnhancementActivation.blocked,
          items: const <EnhancementMissingItem>[
            kNvinferMissing,
            kByorNotVerified,
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              initialSection: ControlCenterSection.enhancement,
              onClose: () {},
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Narrower still: rail collapses, every pane must stay overflow-free.
      await tester.binding.setSurfaceSize(const Size(640, 480));
      for (final section in ControlCenterSection.values) {
        await tester.ensureVisible(find.byKey(ValueKey('control-center-nav-${section.name}')));
        await tester.tap(
          find.byKey(ValueKey<String>('control-center-nav-${section.name}')),
        );
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: '${section.name} must not overflow at 640x480',
        );
      }
      await _drainSelfUpdateLoad(tester, controller);
    });
  });

  group('EnhancementCenterPane', () {
    Future<void> pumpPane(
      WidgetTester tester,
      EnhancementStatus status, {
      Future<void> Function()? onImport,
      Future<void> Function()? onRemove,
      Future<void> Function(bool)? onEnabled,
      Future<void> Function(EnhancementPreset)? onPreset,
      Future<void> Function()? onRefresh,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EnhancementCenterPane(
              status: status,
              onImportRuntime: onImport ?? () async {},
              onRemoveRuntime: onRemove ?? () async {},
              onSetEnabled: onEnabled ?? (_) async {},
              onSelectPreset: onPreset ?? (_) async {},
              onRefreshPreflight: onRefresh ?? () async {},
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('reflects disabled / notConfigured / blocked / active / bypassed', (
      WidgetTester tester,
    ) async {
      final cases = <(EnhancementStatus, String)>[
        (
          testEnhancementStatus(activation: EnhancementActivation.disabled),
          '增强已关闭',
        ),
        (
          testEnhancementStatus(
            activation: EnhancementActivation.notConfigured,
            enabled: true,
          ),
          '未配置增强运行时',
        ),
        (
          testEnhancementStatus(
            activation: EnhancementActivation.blocked,
            items: const <EnhancementMissingItem>[kNvinferMissing],
          ),
          '增强已回退原画直通',
        ),
        (
          testEnhancementStatus(activation: EnhancementActivation.active),
          '双擎 已启用',
        ),
        (
          testEnhancementStatus(activation: EnhancementActivation.bypassed),
          EnhancementStatus.sourceOutOfRangeMessage,
        ),
      ];
      for (final (status, headline) in cases) {
        await pumpPane(tester, status);
        expect(
          find.text(headline),
          findsWidgets,
          reason: 'headline for ${status.activation.name}',
        );
        expect(tester.takeException(), isNull);
      }

      await pumpPane(
        tester,
        testEnhancementStatus(activation: EnhancementActivation.bypassed),
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-bypass-banner')),
        findsOneWidget,
      );
      expect(
        find.text(EnhancementStatus.sourceOutOfRangeMessage),
        findsWidgets,
      );
      // A bypassed preset displays the effective passthrough tier.
      expect(
        find.text('当前生效 原画'),
        findsOneWidget,
      );
    });

    testWidgets('lists blocking and warning findings distinctly', (
      WidgetTester tester,
    ) async {
      await pumpPane(
        tester,
        testEnhancementStatus(
          activation: EnhancementActivation.blocked,
          items: const <EnhancementMissingItem>[
            kNvinferMissing,
            kByorNotVerified,
          ],
        ),
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-check-nvinferMissing')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-check-byorNotVerified')),
        findsOneWidget,
      );
      expect(find.text('缺少 nvinfer_11.dll'), findsOneWidget);
      expect(find.text('阻断'), findsOneWidget);
      expect(find.text('提示'), findsOneWidget);
      expect(find.text('可试运行（存在提示）'), findsNothing);
    });

    testWidgets('preset, BYOR and enable callbacks are injected', (
      WidgetTester tester,
    ) async {
      EnhancementPreset? preset;
      bool? enabled;
      var imports = 0;
      var removes = 0;
      var refreshes = 0;
      await pumpPane(
        tester,
        testEnhancementStatus(activation: EnhancementActivation.active),
        onPreset: (value) async => preset = value,
        onEnabled: (value) async => enabled = value,
        onImport: () async => imports++,
        onRemove: () async => removes++,
        onRefresh: () async => refreshes++,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('enhancement-preset-s2')),
      );
      await tester.pump();
      expect(preset, EnhancementPreset.s2AjiBalanced);

      for (final (key, expected) in <(String, EnhancementPreset)>[
        ('enhancement-preset-s0', EnhancementPreset.s0Passthrough),
        ('enhancement-preset-s1', EnhancementPreset.s1UpscaleRife),
        ('enhancement-preset-s3', EnhancementPreset.s3RifeOnly),
      ]) {
        final tile = find.byKey(ValueKey<String>(key));
        await tester.ensureVisible(tile);
        await tester.tap(tile);
        await tester.pump();
        expect(preset, expected);
      }

      final enableSwitch =
          find.byKey(const ValueKey<String>('enhancement-enabled-switch'));
      await tester.ensureVisible(enableSwitch);
      await tester.tap(enableSwitch);
      await tester.pump();
      expect(enabled, isFalse);

      for (final key in <String>[
        'enhancement-import',
        'enhancement-remove',
        'enhancement-refresh',
      ]) {
        final button = find.byKey(ValueKey<String>(key));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump();
      }
      expect(imports, 1);
      expect(removes, 1);
      expect(refreshes, 1);
    });

    testWidgets('shows manifest 3/3 verified, licenses and three upstream links', (
      WidgetTester tester,
    ) async {
      await pumpPane(
        tester,
        testEnhancementStatus(activation: EnhancementActivation.active),
      );
      expect(find.textContaining('SHA-256 3/3 已验证'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('enhancement-link-animejanai_overlay')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-link-trt_runtime_windows_x64')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-link-component_rife')),
        findsOneWidget,
      );
      expect(find.textContaining('unresolved'), findsWidgets);
      expect(
        find.textContaining('backend=TensorRT · native=on · '
            'backend_auto_fallback=no'),
        findsNothing,
      );
      expect(find.text('AJI Native CUDA + TensorRT Runtime'), findsNothing);
      expect(find.textContaining('推荐配置 RTX 40 系列'), findsWidgets);
    });

    testWidgets(
      'uninstalled managed state: base mandatory, RIFE toggle, unresolved license notice & extractor warning',
      (WidgetTester tester) async {
        final calls = <bool>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnhancementCenterPane(
                status: testEnhancementStatus(
                  activation: EnhancementActivation.notConfigured,
                ),
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnabled: (_) async {},
                onSelectPreset: (_) async {},
                onRefreshPreflight: () async {},
                managedRuntime: ManagedRuntimeSnapshot.initial,
                onStartManagedInstall: ({required bool includeRife}) async {
                  calls.add(includeRife);
                },
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.textContaining('基础超分包（必选，'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('managed-license-notice')),
          findsOneWidget,
        );
        expect(find.textContaining('trt_runtime_windows_x64'), findsWidgets);
        expect(find.textContaining('component_rife'), findsWidgets);
        expect(find.textContaining('unresolved'), findsWidgets);

        final installBtn = find.byKey(
          const ValueKey<String>('managed-install-button'),
        );
        await tester.ensureVisible(installBtn);
        await tester.tap(installBtn);
        await tester.pump();
        expect(calls, <bool>[false]);

        final rifeCheckbox = find.byKey(
          const ValueKey<String>('managed-include-rife-checkbox'),
        );
        await tester.ensureVisible(rifeCheckbox);
        await tester.tap(rifeCheckbox);
        await tester.pump();

        await tester.ensureVisible(installBtn);
        await tester.tap(installBtn);
        await tester.pump();
        expect(calls, <bool>[false, true]);

        // When 7zr.exe is missing, show warning and disable install button.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnhancementCenterPane(
                status: testEnhancementStatus(
                  activation: EnhancementActivation.notConfigured,
                ),
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnabled: (_) async {},
                onSelectPreset: (_) async {},
                onRefreshPreflight: () async {},
                managedRuntime: const ManagedRuntimeSnapshot(
                  kind: ManagedRuntimeStateKind.notInstalled,
                  extractorAvailable: false,
                  extractorLabel: '7zr.exe 未找到',
                ),
                onStartManagedInstall: ({required bool includeRife}) async {
                  calls.add(includeRife);
                },
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('managed-extractor-missing-warning')),
          findsOneWidget,
        );
        expect(find.textContaining('BYOR'), findsWidgets);
        final disabledBtn = tester.widget<ButtonStyleButton>(installBtn);
        expect(disabledBtn.onPressed, isNull);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'download progress card renders downloading / paused / verifying / extracting / failed / cancelled & actions',
      (WidgetTester tester) async {
        var pauses = 0;
        var resumes = 0;
        var cancels = 0;
        var rifeRetries = 0;
        final installRetries = <bool>[];

        Future<void> pumpDownload(EnhancementDownloadTaskState state) async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: EnhancementCenterPane(
                  status: testEnhancementStatus(
                    activation: EnhancementActivation.notConfigured,
                  ),
                  onImportRuntime: () async {},
                  onRemoveRuntime: () async {},
                  onSetEnabled: (_) async {},
                  onSelectPreset: (_) async {},
                  onRefreshPreflight: () async {},
                  downloadState: state,
                  onStartManagedInstall: ({required bool includeRife}) async {
                    installRetries.add(includeRife);
                  },
                  onInstallRifeAddon: () async => rifeRetries++,
                  onPauseManagedDownload: () async => pauses++,
                  onResumeManagedDownload: () async => resumes++,
                  onCancelManagedDownload: () async => cancels++,
                ),
              ),
            ),
          );
          await tester.pump();
        }

        // Downloading
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.downloading,
            profile: EnhancementInstallProfile.fullWithRife,
            activeComponentId: EnhancementComponentIds.trtRuntime,
            receivedBytes: 50 * 1024 * 1024,
            totalBytes: 250 * 1024 * 1024,
            speedBytesPerSec: 12 * 1024 * 1024,
            proxyDisplay: '系统代理',
            components: <EnhancementComponentProgress>[
              EnhancementComponentProgress(
                componentId: EnhancementComponentIds.trtRuntime,
                fileName: 'trt-runtime-windows-x64.7z',
                phase: EnhancementDownloadPhase.downloading,
                receivedBytes: 50 * 1024 * 1024,
                totalBytes: 160 * 1024 * 1024,
                resumed: true,
              ),
            ],
          ),
        );
        expect(find.text('下载中'), findsOneWidget);
        expect(find.textContaining('trt-runtime-windows-x64.7z'), findsWidgets);
        expect(find.textContaining('12.0 MiB/s'), findsOneWidget);
        expect(find.textContaining('系统代理'), findsWidgets);
        expect(find.textContaining('断点续传'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-pause')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-pause')),
        );
        await tester.pump();
        expect(pauses, 1);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-cancel')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-cancel')),
        );
        await tester.pump();
        expect(cancels, 1);

        // Paused
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.paused,
            profile: EnhancementInstallProfile.baseOnly,
            activeComponentId: EnhancementComponentIds.overlay,
            receivedBytes: 20 * 1024 * 1024,
            totalBytes: 90 * 1024 * 1024,
          ),
        );
        expect(find.text('已暂停'), findsOneWidget);
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-resume')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-resume')),
        );
        await tester.pump();
        expect(resumes, 1);
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-cancel')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-cancel')),
        );
        await tester.pump();
        expect(cancels, 2);

        // Verifying
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.verifying,
            profile: EnhancementInstallProfile.baseOnly,
            activeComponentId: EnhancementComponentIds.overlay,
          ),
        );
        expect(find.text('校验 SHA-256'), findsOneWidget);

        // Extracting
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.extracting,
            profile: EnhancementInstallProfile.baseOnly,
            activeComponentId: EnhancementComponentIds.trtRuntime,
            extractFraction: 0.64,
          ),
        );
        expect(find.text('7z 解压中'), findsOneWidget);
        expect(find.textContaining('64%'), findsOneWidget);

        // Failed (insufficientDiskSpace) with fullWithRife -> retry with includeRife: true
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.failed,
            profile: EnhancementInstallProfile.fullWithRife,
            errorCode: EnhancementDownloadErrorCode.insufficientDiskSpace,
            errorMessage: '目标盘可用空间不足',
            requiredDiskBytes: 2 * 1024 * 1024 * 1024,
            availableDiskBytes: 512 * 1024 * 1024,
          ),
        );
        expect(
          find.byKey(const ValueKey<String>('managed-download-error-banner')),
          findsOneWidget,
        );
        expect(find.textContaining('磁盘空间不足'), findsOneWidget);
        expect(find.textContaining('2.0 GiB'), findsOneWidget);
        expect(find.textContaining('512 MiB'), findsOneWidget);

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-retry')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-retry')),
        );
        await tester.pump();
        expect(installRetries, <bool>[true]);

        // Cancelled with rifeAddonOnly -> retry invokes onInstallRifeAddon
        await pumpDownload(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.cancelled,
            profile: EnhancementInstallProfile.rifeAddonOnly,
          ),
        );
        expect(find.text('已取消'), findsOneWidget);
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-download-retry')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-download-retry')),
        );
        await tester.pump();
        expect(rifeRetries, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'installed base-only RIFE addon CTA, update prompt, source switcher, cache clear, two-step uninstall, and proxy override',
      (WidgetTester tester) async {
        var rifeAddons = 0;
        var uninstalls = 0;
        var cacheClears = 0;
        final switchedSources = <EnhancementRuntimeSource>[];
        final proxyChanges = <String>[];
        final updateCalls = <bool>[];

        Widget buildPane(ManagedRuntimeSnapshot snapshot) => MaterialApp(
          home: Scaffold(
            body: EnhancementCenterPane(
              status: testEnhancementStatus(
                activation: EnhancementActivation.active,
                requested: EnhancementPreset.s2AjiBalanced,
                resolvedSlot: 2,
                runtimeRoot: '<VelaDataDir>/enhancement/managed',
              ),
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnabled: (_) async {},
              onSelectPreset: (_) async {},
              onRefreshPreflight: () async {},
              managedRuntime: snapshot,
              onStartManagedInstall: ({required bool includeRife}) async {
                updateCalls.add(includeRife);
              },
              onInstallRifeAddon: () async => rifeAddons++,
              onSwitchRuntimeSource: (source) async =>
                  switchedSources.add(source),
              onUninstallManagedRuntime: () async => uninstalls++,
              onClearDownloadCache: () async => cacheClears++,
              onSetProxyOverride: (proxy) async => proxyChanges.add(proxy),
            ),
          ),
        );

        await tester.pumpWidget(
          buildPane(
            const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.installedBaseOnly,
              activeSource: EnhancementRuntimeSource.managed,
              installedBundleVersion: '3.12.5',
              targetBundleVersion: '3.12.5',
              hasBase: true,
              hasRife: false,
              byorBound: true,
              managedRootDisplay: '<VelaDataDir>/enhancement/managed',
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('enhancement-source-both-note')),
          findsOneWidget,
        );
        expect(
          find.textContaining('已安装超分包。双擎和补帧的默认链需要 RIFE 4.26。'),
          findsOneWidget,
        );

        final rifeAddonBtn = find.byKey(
          const ValueKey<String>('managed-install-rife-addon'),
        );
        await tester.ensureVisible(rifeAddonBtn);
        await tester.tap(rifeAddonBtn);
        await tester.pump();
        expect(rifeAddons, 1);

        // Source switcher managed <-> byor
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('enhancement-source-byor')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('enhancement-source-byor')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('enhancement-source-managed')),
        );
        await tester.pump();
        expect(switchedSources, <EnhancementRuntimeSource>[
          EnhancementRuntimeSource.byor,
          EnhancementRuntimeSource.managed,
        ]);

        // Clear cache
        final clearCacheBtn = find.byKey(
          const ValueKey<String>('managed-clear-cache'),
        );
        await tester.ensureVisible(clearCacheBtn);
        await tester.tap(clearCacheBtn);
        await tester.pump();
        expect(cacheClears, 1);

        // Two-step uninstall confirmation: first click shows confirm bar only
        final uninstallBtn = find.byKey(
          const ValueKey<String>('managed-uninstall-button'),
        );
        await tester.ensureVisible(uninstallBtn);
        await tester.tap(uninstallBtn);
        await tester.pump();
        expect(uninstalls, 0);
        expect(
          find.byKey(const ValueKey<String>('managed-uninstall-confirm-bar')),
          findsOneWidget,
        );

        // Cancel hides bar without uninstalling
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-uninstall-cancel')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-uninstall-cancel')),
        );
        await tester.pump();
        expect(uninstalls, 0);
        expect(
          find.byKey(const ValueKey<String>('managed-uninstall-confirm-bar')),
          findsNothing,
        );

        // Re-open and confirm uninstall
        await tester.ensureVisible(uninstallBtn);
        await tester.tap(uninstallBtn);
        await tester.pump();
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('managed-uninstall-confirm')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('managed-uninstall-confirm')),
        );
        await tester.pump();
        expect(uninstalls, 1);

        // Proxy override apply & clear (placeholder must never hardcode a port)
        expect(
          find.text('留空跟随系统代理 / 直连，例如 http://127.0.0.1:端口'),
          findsOneWidget,
        );
        final proxyInput = find.byKey(
          const ValueKey<String>('managed-proxy-input'),
        );
        await tester.ensureVisible(proxyInput);
        await tester.enterText(proxyInput, 'http://proxy.example.invalid:3128');
        await tester.pump();
        final applyBtn = find.byKey(
          const ValueKey<String>('managed-proxy-apply'),
        );
        await tester.ensureVisible(applyBtn);
        await tester.tap(applyBtn);
        await tester.pump();
        expect(proxyChanges, <String>['http://proxy.example.invalid:3128']);

        final clearBtn = find.byKey(
          const ValueKey<String>('managed-proxy-clear'),
        );
        await tester.ensureVisible(clearBtn);
        await tester.tap(clearBtn);
        await tester.pump();
        expect(proxyChanges, <String>['http://proxy.example.invalid:3128', '']);

        // Update available card
        await tester.pumpWidget(
          buildPane(
            const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.updateAvailable,
              activeSource: EnhancementRuntimeSource.managed,
              installedBundleVersion: '3.12.4',
              targetBundleVersion: '3.12.5',
              hasBase: true,
              hasRife: true,
            ),
          ),
        );
        await tester.pump();
        final updateBtn = find.byKey(
          const ValueKey<String>('managed-update-button'),
        );
        await tester.ensureVisible(updateBtn);
        await tester.tap(updateBtn);
        await tester.pump();
        expect(updateCalls, <bool>[true]);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Escape unfocuses proxy TextField first without closing ControlCenterOverlay, second Escape closes',
      (WidgetTester tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        final managed = ValueNotifier<ManagedRuntimeSnapshot>(
          ManagedRuntimeSnapshot.initial,
        );
        final download = ValueNotifier<EnhancementDownloadTaskState>(
          EnhancementDownloadTaskState.idle,
        );
        addTearDown(() {
          status.dispose();
          managed.dispose();
          download.dispose();
        });
        var closed = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ControlCenterOverlay(
                controller: controller,
                enhancementStatus: status,
                initialSection: ControlCenterSection.enhancement,
                onClose: () => closed++,
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnhancementEnabled: (_) async {},
                onSelectEnhancementPreset: (_) async {},
                onRefreshPreflight: () async {},
                managedRuntimeState: managed,
                enhancementDownloadState: download,
              ),
            ),
          ),
        );
        await tester.pump();

        final proxyInput = find.byKey(
          const ValueKey<String>('managed-proxy-input'),
        );
        await tester.ensureVisible(proxyInput);
        await tester.tap(proxyInput);
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, isNotNull);

        // First Escape unfocuses input and does NOT close overlay.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 0);

        // Second Escape closes the overlay.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 1);
      },
    );

    testWidgets(
      'responsive overflow check at 900x600 and 600x600 across downloading / installed / uninstall confirm states',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(
          testEnhancementStatus(
            activation: EnhancementActivation.active,
            runtimeRoot: '<VelaDataDir>/enhancement/managed',
          ),
        );
        final managed = ValueNotifier<ManagedRuntimeSnapshot>(
          const ManagedRuntimeSnapshot(
            kind: ManagedRuntimeStateKind.installedBaseOnly,
            activeSource: EnhancementRuntimeSource.managed,
            installedBundleVersion: '3.12.5',
            targetBundleVersion: '3.12.5',
            hasBase: true,
            hasRife: false,
            byorBound: true,
            managedRootDisplay: '<VelaDataDir>/enhancement/managed',
            extractorAvailable: false,
          ),
        );
        final download = ValueNotifier<EnhancementDownloadTaskState>(
          const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.downloading,
            profile: EnhancementInstallProfile.fullWithRife,
            activeComponentId: EnhancementComponentIds.rife,
            receivedBytes: 128 * 1024 * 1024,
            totalBytes: 441 * 1024 * 1024,
            speedBytesPerSec: 8 * 1024 * 1024,
            proxyDisplay: '系统代理',
            components: <EnhancementComponentProgress>[
              EnhancementComponentProgress(
                componentId: EnhancementComponentIds.rife,
                fileName: 'component-rife.7z',
                phase: EnhancementDownloadPhase.downloading,
                resumed: true,
              ),
            ],
          ),
        );
        addTearDown(() {
          status.dispose();
          managed.dispose();
          download.dispose();
        });

        for (final size in const <Size>[Size(900, 600), Size(600, 600)]) {
          await tester.binding.setSurfaceSize(size);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ControlCenterOverlay(
                  controller: controller,
                  enhancementStatus: status,
                  initialSection: ControlCenterSection.enhancement,
                  onClose: () {},
                  onImportRuntime: () async {},
                  onRemoveRuntime: () async {},
                  onSetEnhancementEnabled: (_) async {},
                  onSelectEnhancementPreset: (_) async {},
                  onRefreshPreflight: () async {},
                  managedRuntimeState: managed,
                  enhancementDownloadState: download,
                  onUninstallManagedRuntime: () async {},
                ),
              ),
            ),
          );
          await tester.pump();
          expect(
            tester.takeException(),
            isNull,
            reason: 'must render without overflow at ${size.width}x${size.height}',
          );

          // Open two-step uninstall confirm bar at this viewport too.
          final uninstallBtn = find.byKey(
            const ValueKey<String>('managed-uninstall-button'),
          );
          await tester.ensureVisible(uninstallBtn);
          await tester.tap(uninstallBtn);
          await tester.pump();
          expect(
            tester.takeException(),
            isNull,
            reason:
                'uninstall confirm bar must not overflow at ${size.width}x${size.height}',
          );
        }
      },
    );

    testWidgets(
      'proxy input syncs from managedRuntime when unfocused and preserves text when focused',
      (WidgetTester tester) async {
        Widget buildPane(String proxy) => MaterialApp(
          home: Scaffold(
            body: EnhancementCenterPane(
              status: testEnhancementStatus(),
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnabled: (_) async {},
              onSelectPreset: (_) async {},
              onRefreshPreflight: () async {},
              managedRuntime: ManagedRuntimeSnapshot(proxyOverride: proxy),
            ),
          ),
        );

        await tester.pumpWidget(buildPane('http://first.example.invalid:3128'));
        await tester.pump();
        final inputFinder = find.byKey(
          const ValueKey<String>('managed-proxy-input'),
        );
        expect(
          tester.widget<TextField>(inputFinder).controller?.text,
          'http://first.example.invalid:3128',
        );

        // Update while unfocused -> text syncs.
        await tester.pumpWidget(buildPane('http://second.example.invalid:3128'));
        await tester.pump();
        expect(
          tester.widget<TextField>(inputFinder).controller?.text,
          'http://second.example.invalid:3128',
        );

        // Focus and type -> external update while focused must not clobber.
        await tester.ensureVisible(inputFinder);
        await tester.tap(inputFinder);
        await tester.enterText(inputFinder, 'http://typing.example.invalid:3128');
        await tester.pump();
        await tester.pumpWidget(buildPane('http://external.example.invalid:3128'));
        await tester.pump();
        expect(
          tester.widget<TextField>(inputFinder).controller?.text,
          'http://typing.example.invalid:3128',
        );
      },
    );
  });

  group('DiagnosticsPane', () {
    testWidgets('shows n/a for missing UI FPS and redacts copied summary', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(
        testEnhancementStatus(
          activation: EnhancementActivation.active,
          runtimeRoot: r'C:\Users\redaction-sentinel-user\BYOR-runtime',
          runtimeSource: EnhancementRuntimeSource.byor,
        ),
      );

      String? copied;
      final startupSnapshot = Completer<StartupEnvironmentSnapshot>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                as String?;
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
              snapshotLoader: () => startupSnapshot.future,
            ),
          ),
        ),
      );
      expect(find.text('正在计算…'), findsOneWidget);
      startupSnapshot.complete(const StartupEnvironmentSnapshot(
        status: StartupStatus.ready,
      ));
      await tester.pump();

      expect(find.text('n/a'), findsWidgets);
      expect(find.text('本地自备目录'), findsOneWidget);
      expect(find.text('弹幕服务'), findsOneWidget);
      expect(
        find.text('AJI Native CUDA + TensorRT Runtime'),
        findsOneWidget,
      );
      expect(find.text('libmpv SHA-256'), findsOneWidget);
      expect(find.text('不可用'), findsOneWidget);
      // License unresolved is a license-level fact (TRT + RIFE), not a digest
      // count: both must be reported even though all 3 digests are verified.
      expect(find.textContaining('2 项 unresolved'), findsOneWidget);
      expect(find.textContaining('0 项 unresolved'), findsNothing);

      final copy = find.byKey(
        const ValueKey<String>('diagnostics-copy-summary'),
      );
      expect(copy, findsOneWidget);
      await tester.ensureVisible(copy);
      await tester.tap(copy);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(copied, isNotNull);
      final manifest = EnhancementManifest.official;
      final expectedVerified =
          manifest.components.where((c) => c.isVerified).length;
      final expectedUnresolved =
          manifest.components.where((c) => c.license == 'unresolved').length;
      expect(copied, contains('=== Vela 启动诊断摘要 ==='));
      expect(copied, contains('display = unavailable'));
      expect(copied, contains('--- 增强状态'));
      expect(copied, contains('弹幕服务: 未配置'));
      expect(copied, contains('运行时来源: 本地自备目录'));
      expect(copied, contains('AJI Native CUDA + TensorRT Runtime'));
      expect(
        copied,
        contains('$expectedVerified/${manifest.components.length} verified'),
      );
      expect(copied, contains('$expectedUnresolved 项 unresolved'));
      expect(copied, isNot(contains('<DATA_DIR>')));
      expect(copied, isNot(contains('redaction-sentinel-user')));
      expect(copied, isNot(contains(r'C:\Users')));
      expect(copied, isNot(contains('BYOR-runtime')));
      expect(
        find.byKey(const ValueKey<String>('diagnostics-copy-status')),
        findsOneWidget,
      );
      expect(
        find.text('已复制诊断摘要（本机路径与用户名已隐藏）'),
        findsOneWidget,
      );
    });

    testWidgets('shows managed runtime source label in DiagnosticsPane', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(
        testEnhancementStatus(
          activation: EnhancementActivation.active,
          runtimeRoot: '<VelaDataDir>/enhancement/managed',
        ),
      );
      addTearDown(status.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticsPane(
              controller: controller,
              enhancementStatus: status,
              snapshotLoader: () async => const StartupEnvironmentSnapshot(
                status: StartupStatus.ready,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('官方内置组件'), findsOneWidget);
      expect(find.text('<VelaDataDir>/enhancement/managed'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
group('PlaybackSettingsPane (standalone)', () {
    testWidgets('toggles auto-next / allow-speed through existing setters', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PlaybackSettingsPane(controller: controller)),
        ),
      );
      await tester.pump();

      expect(find.text('续播与连播'), findsOneWidget);
      expect(find.text('自动暂停'), findsOneWidget);
      // Plain-language quality labels only: never `S0 · 直通` / tier enums.
      expect(find.text('原画'), findsOneWidget);
      expect(find.text('原画直通'), findsOneWidget);
      expect(find.textContaining('S0 ·'), findsNothing);
      expect(find.textContaining('passthrough'), findsNothing);
      expect(controller.autoNextEnabled, isTrue);

      await tester.tap(
        find.byKey(const ValueKey<String>('playback-auto-next-switch')),
      );
      await tester.pump();
      expect(controller.autoNextEnabled, isFalse);

      final speed = find.byKey(const ValueKey<String>('playback-allow-speed-switch'));
      await tester.ensureVisible(speed);
      await tester.tap(speed);
      await tester.pump();
      expect(controller.allowSpeedWithEnhancement, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('DanmakuSettingsPane (standalone)', () {
    testWidgets('600px supports script, independent modes, advanced styles and reset',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(600, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController(
        danmakuPipeline: VelaDanmakuPipeline(),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: DanmakuSettingsPane(controller: controller)),
      ));
      var wholeStageNotifications = 0;
      controller.addListener(() => wholeStageNotifications++);

      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      Future<void> tapKey(String key) => tap(find.byKey(ValueKey<String>(key)));
      Future<void> slide(String key, double value) async {
        final finder = find.byKey(ValueKey<String>(key));
        await tester.ensureVisible(finder);
        tester.widget<Slider>(finder).onChanged!(value);
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      await tap(find.text('保持原文'));
      expect(controller.danmakuFilterConfig.scriptMode, DanmakuScriptMode.original);
      await tap(find.text('转为简体'));
      expect(controller.danmakuFilterConfig.scriptMode, DanmakuScriptMode.toSimplified);
      await tap(find.text('转为繁体'));
      await tapKey('danmaku-auto-align-switch');
      await tapKey('danmaku-burst-switch');
      await slide('danmaku-display-area-slider', 0.2);
      await slide('danmaku-duration-slider', 12);
      await slide('danmaku-line-height-slider', 1.75);
      await tapKey('danmaku-follow-speed-switch');
      await tapKey('danmaku-filter-top');
      expect(controller.danmakuFilterConfig.showBottom, isTrue);
      await tapKey('danmaku-filter-bottom');
      await tapKey('danmaku-filter-scroll');
      expect(controller.danmakuFilterConfig.showScroll, isFalse);
      await slide('danmaku-opacity-slider', 0.3);
      await slide('danmaku-font-scale-slider', 1.5);
      await slide('danmaku-stroke-width-slider', 3.5);
      await tapKey('danmaku-stroke-enabled-switch');
      expect(find.byKey(const ValueKey<String>('danmaku-stroke-width-slider')), findsNothing);
      await tapKey('danmaku-monochrome-switch');
      await tapKey('danmaku-font-weight-1');

      final expected = DanmakuFilterConfig.defaults.copyWith(
        scriptMode: DanmakuScriptMode.toTraditional,
        autoAlignEnabled: false,
        burstClusterEnabled: false,
        displayArea: 0.2,
        durationSeconds: 12,
        lineHeightScale: 1.75,
        followPlaybackSpeed: false,
        showScroll: false,
        showTop: false,
        showBottom: false,
        opacity: 0.3,
        fontScale: 1.5,
        strokeWidth: 3.5,
        strokeEnabled: false,
        monochromeWhite: true,
        fontWeightIndex: 1,
      );
      expect(controller.danmakuFilterConfig.toJson(), expected.toJson());
      expect(wholeStageNotifications, 0);
      await tapKey('danmaku-reset-defaults');
      expect(controller.danmakuFilterConfig.toJson(), DanmakuFilterConfig.defaults.toJson());
      expect(wholeStageNotifications, 0);
    });

    test('legacy JSON upgrades and advanced preferences survive a controller restart', () async {
      final directory = await Directory.systemTemp.createTemp('vela_danmaku_prefs_');
      addTearDown(() => directory.delete(recursive: true));
      final path = p.join(directory.path, 'bindings.json');
      VelaPlayerController create() {
        final controller = createControlCenterTestController(
          danmakuPipeline: VelaDanmakuPipeline(),
          danmakuBindingCache: DiskDanmakuBindingStore(filePath: path),
        );
        addTearDown(controller.dispose);
        return controller;
      }

      await File(path).writeAsString(jsonEncode({
        'version': 1,
        'danmakuPreferences': {'bold': false, 'showScrolling': false, 'fontScale': 1.25},
      }));
      final controller = create();
      await controller.loadPlaybackUiSettings();
      expect(controller.danmakuFilterConfig.fontWeightIndex, 0);
      expect(controller.danmakuFilterConfig.showScroll, isFalse);
      expect(controller.danmakuFontScale, 1.25);
      expect(controller.danmakuFilterConfig.durationSeconds, 12);

      final expected = DanmakuFilterConfig.defaults.copyWith(
        scriptMode: DanmakuScriptMode.toTraditional,
        autoAlignEnabled: false,
        burstClusterEnabled: false,
        displayArea: 0.2,
        durationSeconds: 12,
        lineHeightScale: 1.75,
        followPlaybackSpeed: false,
        showScroll: false,
        showTop: false,
        showBottom: false,
        opacity: 0.3,
        fontScale: 1.5,
        strokeWidth: 3.5,
        strokeEnabled: false,
        monochromeWhite: true,
        fontWeightIndex: 1,
      );
      await Future.wait([
        controller.updateDanmakuFilter((config) => config.copyWith(opacity: 0.9)),
        controller.updateDanmakuFilter((_) => expected),
      ]);
      expect(await File('$path.tmp').exists(), isFalse);
      final restarted = create();
      await restarted.loadPlaybackUiSettings();
      expect(restarted.danmakuFilterConfig.toJson(), expected.toJson());
    });

    testWidgets('reuses controller setters and reset defaults', (
      WidgetTester tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DanmakuSettingsPane(controller: controller)),
        ),
      );
      await tester.pump();

      expect(find.byType(ControlCenterPaneHeader), findsNothing);
      expect(find.text('弹幕设置'), findsNothing);
      for (final key in <String>[
        'danmaku-display-area-slider',
        'danmaku-opacity-slider',
        'danmaku-font-scale-slider',
        'danmaku-scroll-speed-slider',
        'danmaku-font-dropdown',
      ]) {
        expect(find.byKey(ValueKey<String>(key)), findsOneWidget);
      }

      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-visible-switch')),
      );
      await tester.pump();
      expect(controller.danmakuVisible, isFalse);

      final reset =
          find.byKey(const ValueKey<String>('danmaku-reset-defaults'));
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await tester.pump();
      expect(controller.danmakuOpacity, closeTo(0.38, 0.001));
      expect(controller.danmakuFontScale, 1.0);
      expect(tester.takeException(), isNull);
    });
  });

  group('GeneralUpdatePane (standalone)', () {
    testWidgets('shows version/channel and a newer release from a fake checker', (
      WidgetTester tester,
    ) async {
      final checker = ReleaseUpdateChecker(
        client: MockClient((request) async {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(<Object?>[
                <String, Object?>{
                  'draft': false,
                  'tag_name': 'v0.8.0',
                  'html_url':
                      'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.8.0',
                },
              ]),
            ),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }),
        currentVersion: '0.7.2',
      );

      final tempDir = Directory.systemTemp.createTempSync('vela_cc_update_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final selfUpdate = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: checker,
        windows: WindowsUpdateHandoff(dataRoot: tempDir.path),
        currentVersion: '0.7.2',
      );
      addTearDown(selfUpdate.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GeneralUpdatePane(
              controller: selfUpdate,
              currentVersion: '0.7.2',
              channel: 'm5',
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('0.7.2'), findsOneWidget);
      expect(find.text('m5'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('general-check-update')),
      );
      for (var i = 0;
          i < 200 &&
              find.textContaining('发现新版本 0.8.0').evaluate().isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.textContaining('发现新版本 0.8.0'), findsOneWidget);
      expect(
        find.textContaining(
          'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.8.0',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('an explicit offline check reports a retryable error', (
      WidgetTester tester,
    ) async {
      final checker = ReleaseUpdateChecker(
        client: MockClient((request) async => http.Response('', 500)),
        currentVersion: '0.7.2',
      );
      final tempDir = Directory.systemTemp.createTempSync('vela_cc_update_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final selfUpdate = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: checker,
        windows: WindowsUpdateHandoff(dataRoot: tempDir.path),
        currentVersion: '0.7.2',
      );
      addTearDown(selfUpdate.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: GeneralUpdatePane(controller: selfUpdate)),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('general-check-update')),
      );
      for (var i = 0;
          i < 200 &&
              find
                  .byKey(const ValueKey<String>('general-update-error'))
                  .evaluate()
                  .isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(
        find.byKey(const ValueKey<String>('general-update-error')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

/// ---------------------------------------------------------------------------
/// Shared fake harness (public so the other two UI test files can import it).
/// ---------------------------------------------------------------------------

/// Waits for `controller.selfUpdate.load()` to finish inside the current
/// test's `FakeAsync` zone. Otherwise an in-flight `VersionedFileStore.read()`
/// on host `installer_attempt.json` / `installer_failure.json` leaves an
/// orphaned future in the static `_pendingWrite` queue that deadlocks later
/// tests in the same isolate.
Future<void> _drainSelfUpdateLoad(
  WidgetTester tester,
  VelaPlayerController controller,
) async {
  var settled = false;
  unawaited(controller.selfUpdate.load().whenComplete(() => settled = true));
  for (var i = 0; i < 200 && !settled; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  expect(
    settled,
    isTrue,
    reason: 'selfUpdate.load() must settle before test teardown',
  );
}

VelaPlayerController createControlCenterTestController({
  QualityProfileEngine? qualityEngine,
  DanmakuPipeline? danmakuPipeline,
  DanmakuBindingCacheStore? danmakuBindingCache,
  AppSettingsStore? settingsStore,
}) {
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: ControlCenterFakePlayerBackend(),
    qualityEngine: qualityEngine ?? ControlCenterFakeQualityEngine(),
    danmakuPipeline: danmakuPipeline ?? ControlCenterFakeDanmakuPipeline(),
    danmakuBindingCache: danmakuBindingCache,
    mediaProvider: ControlCenterFakeMediaProvider(),
    identityResolver: ControlCenterFakeMediaProvider(),
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: settingsStore,
  );
}

class ControlCenterFakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  void emitWindowState(WindowStateSnapshot state) {
    _state = state;
    _controller.add(state);
  }

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 4222;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async => false;

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

// Revision tests control the exact save and filesystem observation point.
// Deliver two video samples without starting an automatic save between them.
void publishLocalVideo(VelaPlayerController player, PlaybackState state) {
  final video = state.copyWith(tracks: const [
    TrackInfo(id: '1', type: TrackType.video, isSelected: true),
  ]);
  if (state.isPlaying) {
    final queue = player.playbackQueueCoordinator;
    final before = video.copyWith(position: video.position - const Duration(milliseconds: 40));
    expect(queue.admitDirectSample(before, video: true, interrupted: false), isTrue);
    expect(queue.admitDirectSample(video, video: true, interrupted: false), isTrue);
  }
  player.streamPlaybackSession.events.publish(video);
}

class ControlCenterFakePlayerBackend implements PlayerBackend {
  ControlCenterFakePlayerBackend() : surfaceHost = ControlCenterFakeSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => '';

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class ControlCenterFakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'AnimeJaNai V3.1 Balanced',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
  ];

  @override
  int get activeSlot => _slot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 40,
    );
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class ControlCenterFakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) => const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    return DanmakuSendResult(
      comment: DanmakuComment(
        id: 'self',
        sourceId: 'user_local',
        timestamp: request.timestamp,
        text: request.text,
        mode: request.mode,
        colorArgb: request.colorArgb,
        isSelf: true,
      ),
      persistedLocally: true,
      syncedUpstream: false,
    );
  }

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class ControlCenterFakeMediaProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => false;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
