import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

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
  String gpuLabel = 'NVIDIA GeForce RTX 4070 SUPER',
  String? lastError,
}) {
  final effective =
      activation == EnhancementActivation.active ? requested : EnhancementPreset.s0Passthrough;
  return EnhancementStatus(
    enabled: enabled && activation != EnhancementActivation.disabled,
    requestedPreset: requested,
    effectivePreset: effective,
    activation: activation,
    gpuTier: tier,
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
    testWidgets('renders five rail sections and switches panes', (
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

      for (final section in ControlCenterSection.values) {
        expect(
          find.byKey(ValueKey<String>('control-center-nav-${section.name}')),
          findsOneWidget,
          reason: 'rail must expose ${section.name}',
        );
      }
      expect(
        find.byKey(const ValueKey<String>('control-center-enhancement-pane')),
        findsOneWidget,
      );
      expect(find.text('NVIDIA AI 增强（AJI 原生加速）'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-playback')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-playback-pane')),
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
        find.byKey(const ValueKey<String>('control-center-nav-general')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-general-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-diagnostics')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('control-center-diagnostics-pane')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-close')),
      );
      await tester.pump();
      expect(closed, 1);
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
              initialSection: ControlCenterSection.diagnostics,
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
          'S1 超分 + RIFE 4.26 已启用',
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
      // Bypassed is never active: the effective slot must read S0 even though
      // the requested preset's slot was resolved.
      expect(
        find.text('当前生效 S0 原画直通 · 槽位 S0'),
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
        findsOneWidget,
      );
      expect(
        find.textContaining('官方验证基线 RTX 40（sm89）'),
        findsWidgets,
      );
    });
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
        ),
      );

      String? copied;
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
              snapshotLoader: () async => const StartupEnvironmentSnapshot(
                status: StartupStatus.ready,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('n/a'), findsWidgets);
      expect(
        find.text('AJI Native CUDA + TensorRT Runtime'),
        findsOneWidget,
      );
      expect(find.textContaining('SHA-256'), findsNothing);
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
      expect(copied, contains('=== Vela 启动诊断摘要 ==='));
      expect(copied, contains('--- 增强状态'));
      expect(copied, contains('AJI Native CUDA + TensorRT Runtime'));
      expect(copied, isNot(contains('redaction-sentinel-user')));
      expect(copied, isNot(contains(r'C:\Users')));
      expect(copied, isNot(contains('BYOR-runtime')));
      expect(
        find.byKey(const ValueKey<String>('diagnostics-copy-status')),
        findsOneWidget,
      );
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

      expect(find.text('播放与字幕'), findsOneWidget);
      expect(find.textContaining('S0 · 直通'), findsOneWidget);
      expect(controller.autoNextEnabled, isTrue);

      await tester.tap(
        find.byKey(const ValueKey<String>('playback-auto-next-switch')),
      );
      await tester.pump();
      expect(controller.autoNextEnabled, isFalse);

      await tester.tap(
        find.byKey(const ValueKey<String>('playback-allow-speed-switch')),
      );
      await tester.pump();
      expect(controller.allowSpeedWithEnhancement, isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('DanmakuSettingsPane (standalone)', () {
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

      expect(find.text('弹幕设置'), findsOneWidget);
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

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GeneralUpdatePane(
              checker: checker,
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
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('发现新版本 0.8.0'), findsOneWidget);
      expect(
        find.textContaining(
          'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.8.0',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('offline check degrades to a silent "no update" row', (
      WidgetTester tester,
    ) async {
      final checker = ReleaseUpdateChecker(
        client: MockClient((request) async => http.Response('', 500)),
        currentVersion: '0.7.2',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: GeneralUpdatePane(checker: checker)),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey<String>('general-check-update')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.byKey(const ValueKey<String>('general-update-none')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}

/// ---------------------------------------------------------------------------
/// Shared fake harness (public so the other two UI test files can import it).
/// ---------------------------------------------------------------------------

VelaPlayerController createControlCenterTestController({
  QualityProfileEngine? qualityEngine,
}) {
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: ControlCenterFakePlayerBackend(),
    qualityEngine: qualityEngine ?? ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: ControlCenterFakeMediaProvider(),
    identityResolver: ControlCenterFakeMediaProvider(),
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

class ControlCenterFakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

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