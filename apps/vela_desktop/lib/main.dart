import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'src/app/app_settings_store.dart';
import 'src/app/appearance_store.dart';
import 'src/app/shortcut_coordinator.dart';
import 'src/app/vela_player_controller.dart';
import 'src/config/vela_data_dir.dart';
import 'src/config/vela_runtime_config.dart';
import 'src/danmaku/danmu_api_sidecar_client.dart';
import 'src/danmaku/vela_danmaku_pipeline.dart';
import 'src/media/recent_thumb_cache.dart';
import 'src/media/stream_cover_cache.dart';
import 'src/quality/network_settings.dart';
import 'src/startup/local_startup_service.dart';
import 'src/startup/single_instance_ipc.dart';
import 'src/startup/startup_env_cache_store.dart';
import 'src/startup/startup_gate.dart';
import 'src/startup/startup_timing.dart';
import 'src/testing/vela_test_bridge.dart';
import 'src/ui/appearance_tokens_ext.dart';
import 'src/ui/vela_shell_page.dart';

void main(List<String> args) {
  StartupTimingRecorder.instance.startMain();
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 200 * 1024 * 1024;
  VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore();
  unawaited(VelaNetworkSettingsStore.instance.load());
  StreamCoverCache.instance = StreamCoverCache();
  final runtimeConfig = VelaRuntimeConfig.load();
  final session = SingleInstanceIpc.nativeSession;
  final settings = AppSettingsStore();
  // Do not dispatch optional requests before the stored opt-out is loaded.
  RecentThumbCache.alternatePostersEnabled = false;
  void syncPosterPolicy() {
    RecentThumbCache.alternatePostersEnabled =
        settings.runtimePreferences.alternatePosters;
  }
  settings.runtimePreferencesListenable.addListener(syncPosterPolicy);
  final appearance = AppearanceStore();
  final shortcuts = ShortcutCoordinator();
  final cacheStore = StartupEnvCacheStore();
  final controller = createDesktopVelaController(
    runtimeConfig,
    settingsStore: settings,
    scheduleStartupBatch: session == null ? null : Timer.new,
  );
  if (kVelaTestBridgeEnabled) {
    unawaited(VelaTestBridge(controller, appearanceStore: appearance).start());
  }
  // Kick off independent store reads concurrently while the boot gate checks
  // the environment; each store's load() is idempotent and shares its Future.
  unawaited(settings.load().then((_) => syncPosterPolicy()));
  unawaited(
    settings.load().then((_) async {
      final pipeline = controller.danmakuPipeline;
      if (pipeline is VelaDanmakuPipeline) {
        final lifecycle = pipeline.sidecarLifecycle;
        if (lifecycle is DanmuApiSidecarClient) {
          await lifecycle.applyOutboundProxy(settings.danmakuOutboundProxy);
        }
      }
    }),
  );
  unawaited(appearance.load());
  unawaited(shortcuts.load());
  if (Platform.isWindows) {
    unawaited(
      settings.load().then(
        (_) => LocalStartupService.syncAllowMultiInstanceMarker(
          settings.allowMultiInstance,
        ),
      ),
    );
  }
  if (session != null) {
    unawaited(
      SingleInstanceIpc.tryStart(
        directory: Directory(VelaDataDir.current().rootPath),
        session: session,
        onLaunch: (payload) {
          controller.dispatchForwardedLaunch(payload);
          Timer.run(SingleInstanceIpc.activateMainWindow);
        },
      ),
    );
  }
  // The gate runs the Vulkan/libmpv pre-flight before the shell (and therefore
  // `controller.initialize()`) is ever constructed. A failed machine gets an
  // opaque Chinese diagnosis page; the desktop app is built only on success.
  runApp(
    StartupGate(
      controller: controller,
      cacheStore: cacheStore,
      disposeController: true,
      theme: velaDesktopTheme(),
      readyBuilder: (context) => VelaDesktopApp(
        controller: controller,
        startupArgs: args,
        shortcutCoordinator: shortcuts,
        appearanceStore: appearance,
        recentThumbCache: controller.workspaceLibrary.thumbCache,
        disposeController: false,
      ),
    ),
  );
}

/// Shared dark theme for the desktop shell and the boot gate screens.
ThemeData velaDesktopTheme([
  AppFontConfig font = AppFontConfig.defaults,
  VelaAccentPalette accent = VelaAccentPalette.sakuraPink,
]) {
  return ThemeData(
    brightness: Brightness.dark,
    scaffoldBackgroundColor: Colors.transparent,
    fontFamily: font.effectivePrimaryFamily,
    fontFamilyFallback: font.fallbackChain,
    colorScheme: ColorScheme.fromSeed(
      seedColor: Color(accent.primaryArgb),
      brightness: Brightness.dark,
    ),
    useMaterial3: true,
  );
}

/// Root Flutter widget for Vela Desktop (Stage 1 M3 Plan B shell).
class VelaDesktopApp extends StatefulWidget {
  const VelaDesktopApp({
    super.key,
    required this.controller,
    this.startupArgs = const <String>[],
    this.shortcutCoordinator,
    this.appearanceStore,
    this.recentThumbCache,
    this.disposeController = true,
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;
  final ShortcutCoordinator? shortcutCoordinator;
  final AppearanceStore? appearanceStore;
  final RecentThumbCache? recentThumbCache;
  final bool disposeController;

  @override
  State<VelaDesktopApp> createState() => _VelaDesktopAppState();
}

class _VelaDesktopAppState extends State<VelaDesktopApp> {
  ShortcutCoordinator? _ownedShortcuts;
  AppearanceStore? _ownedAppearance;

  ShortcutCoordinator get _shortcuts =>
      widget.shortcutCoordinator ?? (_ownedShortcuts ??= ShortcutCoordinator());
  AppearanceStore get _appearance =>
      widget.appearanceStore ?? (_ownedAppearance ??= AppearanceStore());

  @override
  void initState() {
    super.initState();
    unawaited(_shortcuts.load());
    unawaited(_appearance.load());
  }

  @override
  void didUpdateWidget(covariant VelaDesktopApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.shortcutCoordinator != widget.shortcutCoordinator) {
      unawaited(_shortcuts.load());
    }
    if (oldWidget.appearanceStore != widget.appearanceStore) {
      unawaited(_appearance.load());
    }
  }

  @override
  void dispose() {
    _ownedShortcuts?.dispose();
    _ownedAppearance?.dispose();
    if (widget.disposeController) {
      widget.controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlaybackPreferences>(
      valueListenable: widget.controller.playbackPreferencesNotifier,
      child: VelaShellPage(
        controller: widget.controller,
        startupArgs: widget.startupArgs,
        shortcutCoordinator: _shortcuts,
        appearanceStore: _appearance,
        recentThumbCache: widget.recentThumbCache,
      ),
      builder: (context, playback, shell) {
        return ValueListenableBuilder<AppearancePreferences>(
          valueListenable: _appearance.preferencesListenable,
          child: shell,
          builder: (context, appearance, shell) =>
              ValueListenableBuilder<AppRuntimePreferences>(
                valueListenable: widget.controller.runtimePreferencesListenable,
                child: shell,
                builder: (context, runtime, shell) => VelaAppearanceScope(
                  tokens: VelaVisualTokens.fromPreferences(
                    appearance,
                    runtimePreferences: runtime,
                  ),
                  child: MaterialApp(
                    title: 'Vela',
                    debugShowCheckedModeBanner: false,
                    theme: velaDesktopTheme(
                      playback.fontConfig,
                      appearance.accent,
                    ),
                    themeAnimationDuration: Duration.zero,
                    home: shell,
                  ),
                ),
              ),
        );
      },
    );
  }
}
