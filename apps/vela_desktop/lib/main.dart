// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'src/app/vela_player_controller.dart';
import 'src/config/vela_runtime_config.dart';
import 'src/ui/vela_shell_page.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  final runtimeConfig = VelaRuntimeConfig.load();
  final controller = createDesktopVelaController(runtimeConfig);
  runApp(VelaDesktopApp(controller: controller, startupArgs: args));
}

/// Root Flutter widget for Vela Desktop (Stage 1 M2 Plan B shell).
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
    return MaterialApp(
      title: 'Vela',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.transparent,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFFB7299),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: VelaShellPage(
        controller: widget.controller,
        startupArgs: widget.startupArgs,
      ),
    );
  }
}
