// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'src/app/vela_player_controller.dart';
import 'src/config/vela_runtime_config.dart';
import 'src/startup/startup_gate.dart';
import 'src/ui/vela_shell_page.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  final runtimeConfig = VelaRuntimeConfig.load();
  final controller = createDesktopVelaController(runtimeConfig);
  // The gate runs the Vulkan/libmpv pre-flight before the shell (and therefore
  // `controller.initialize()`) is ever constructed. A failed machine gets an
  // opaque Chinese diagnosis page; the desktop app is built only on success.
  runApp(
    StartupGate(
      controller: controller,
      theme: velaDesktopTheme(),
      readyBuilder: (context) => VelaDesktopApp(
        controller: controller,
        startupArgs: args,
      ),
    ),
  );
}

/// Shared dark theme for the desktop shell and the boot gate screens.
ThemeData velaDesktopTheme([AppFontConfig font = AppFontConfig.defaults]) {
  return ThemeData(
    brightness: Brightness.dark,
    scaffoldBackgroundColor: Colors.transparent,
    fontFamily: font.effectivePrimaryFamily,
    fontFamilyFallback: font.fallbackChain,
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFFFB7299),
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
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;

  @override
  State<VelaDesktopApp> createState() => _VelaDesktopAppState();
}

class _VelaDesktopAppState extends State<VelaDesktopApp> {
  @override
  void dispose() {
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlaybackPreferences>(
      valueListenable: widget.controller.playbackPreferencesNotifier,
      child: VelaShellPage(
        controller: widget.controller,
        startupArgs: widget.startupArgs,
      ),
      builder: (context, preferences, shell) => MaterialApp(
        title: 'Vela',
        debugShowCheckedModeBanner: false,
        theme: velaDesktopTheme(preferences.fontConfig),
        themeAnimationDuration: Duration.zero,
        home: shell,
      ),
    );
  }
}
