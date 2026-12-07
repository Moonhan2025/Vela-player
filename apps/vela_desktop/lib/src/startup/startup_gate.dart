import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';
import '../startup/startup_env_probe.dart';
import '../startup/startup_timing.dart';
import '../ui/startup_error_page.dart';

/// Which UI the boot gate is currently showing.
enum StartupGatePhase {
  /// Native pre-flight in progress (opaque waiting cover).
  probing,

  /// Pre-flight failed (opaque, actionable error page).
  blocked,

  /// Pre-flight passed; [StartupGate.readyBuilder] may now mount the shell.
  ready,
}

/// Boot gate that runs the Vulkan/libmpv pre-flight **before** the player shell
/// exists.
///
/// `VelaShellPage.initState()` calls `controller.initialize()`, which loads
/// libmpv and warms up the Plan B Vulkan VO. On unsupported machines that path
/// fails inside media_kit and surfaces a misleading `Cannot find libmpv-2.dll`.
/// This gate therefore keeps the shell unmounted until the environment is
/// verifiably usable, and renders a Chinese diagnosis page otherwise.
///
/// It sits **above** [MaterialApp]: the boot screens get their own opaque
/// `#0D0D0D` app shell, and [readyBuilder] returns the real desktop app
/// (`VelaDesktopApp`), which keeps its own MaterialApp untouched.
class StartupGate extends StatefulWidget {
  const StartupGate({
    super.key,
    required this.controller,
    required this.readyBuilder,
    this.probe = const StartupEnvironmentProbe(),
    this.theme,
  });

  final VelaPlayerController controller;

  /// Builds the real application once the pre-flight passes. Never invoked
  /// before [StartupGatePhase.ready].
  final WidgetBuilder readyBuilder;

  final StartupEnvironmentProbe probe;

  /// Theme used for the boot screens; typically `VelaDesktopApp`'s theme.
  final ThemeData? theme;

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  StartupGatePhase _phase = StartupGatePhase.probing;
  StartupEnvironmentSnapshot? _snapshot;
  bool _probeInFlight = false;

  @override
  void initState() {
    super.initState();
    unawaited(_runProbe());
  }

  Future<void> _runProbe() async {
    if (_probeInFlight) {
      return;
    }
    _probeInFlight = true;
    if (mounted && _phase != StartupGatePhase.probing) {
      setState(() {
        _phase = StartupGatePhase.probing;
        _snapshot = null;
      });
    }
    try {
      final snapshot = await widget.probe.probe(
        runtimeConfig: widget.controller.runtimeConfig,
      );
      if (!mounted) {
        return;
      }
      if (snapshot.ready) {
        StartupTimingRecorder.instance.markGateReady(
          fastPass: false,
          nativeProbeMs: snapshot.vulkan.elapsedMs,
        );
      }
      setState(() {
        _snapshot = snapshot;
        _phase = snapshot.ready
            ? StartupGatePhase.ready
            : StartupGatePhase.blocked;
      });
    } finally {
      _probeInFlight = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_phase == StartupGatePhase.ready) {
      return widget.readyBuilder(context);
    }
    return MaterialApp(
      title: 'Vela',
      debugShowCheckedModeBanner: false,
      theme: widget.theme ?? _fallbackTheme,
      home: _phase == StartupGatePhase.probing
          ? const StartupProbeWaitingPage()
          : StartupErrorPage(
              controller: widget.controller,
              snapshot: _snapshot ?? _fallbackSnapshot,
              onRetry: _runProbe,
            ),
    );
  }

  static final ThemeData _fallbackTheme = ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    fontFamily: 'Microsoft YaHei UI',
    fontFamilyFallback: const <String>[
      'Segoe UI',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
      'sans-serif',
    ],
    colorScheme: ColorScheme.fromSeed(
      seedColor: const Color(0xFFFB7299),
      brightness: Brightness.dark,
    ),
  );

  /// Defensive fallback: `blocked` is only set together with a snapshot, but a
  /// null-safe page beats a red screen during boot.
  static const StartupEnvironmentSnapshot _fallbackSnapshot =
      StartupEnvironmentSnapshot(status: StartupStatus.probeFailed);
}
