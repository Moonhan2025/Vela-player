import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import 'custom_title_bar.dart';
import 'danmaku_canvas_overlay.dart';
import 'danmaku_search_dialog.dart';
import 'diagnostics_drawer.dart';
import 'empty_stage_home.dart';
import 'playback_osd_overlay.dart';
import 'vela_toast.dart';

/// Main Stage 1 v0.5 desktop player shell hosting the Plan B transparent stage,
/// opaque `#0D0D0D` empty home, 120Hz+ danmaku canvas, frosted OSD, and
/// collapsible diagnostics drawer.
class VelaShellPage extends StatefulWidget {
  const VelaShellPage({
    super.key,
    required this.controller,
    this.startupArgs = const <String>[],
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;

  @override
  State<VelaShellPage> createState() => _VelaShellPageState();
}

class _VelaShellPageState extends State<VelaShellPage>
    with TickerProviderStateMixin {
  final GlobalKey _stageKey = GlobalKey();
  final FocusNode _shellFocusNode = FocusNode();
  final FocusNode _danmakuFocusNode = FocusNode();

  final ValueNotifier<double> _uiFps = ValueNotifier<double>(0.0);
  final ValueNotifier<int> _frameClock = ValueNotifier<int>(0);

  late final Ticker _ticker;
  Duration _lastTick = Duration.zero;
  double _fpsWindow = 0.0;
  int _fpsFrames = 0;

  Timer? _osdHideTimer;
  bool _osdVisible = true;
  bool _autoHideLocked = false;
  bool _lastMediaVisible = false;
  bool _lastIsPlaying = false;
  int _handledSearchPromptVersion = 0;
  int _handledGeometryRevision = 0;
  bool _searchDialogOpen = false;
  bool _speedBoosting = false;
  double _preBoostRate = 1.0;
  DateTime? _arrowRightDownAt;
  Rect? _lastScheduledRect;
  double? _lastScheduledDpr;
  bool? _lastScheduledVisible;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    widget.controller.addListener(_onControllerChanged);
    unawaited(widget.controller.initialize(startupArgs: widget.startupArgs));
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _osdHideTimer?.cancel();
    _ticker.dispose();
    _uiFps.dispose();
    _frameClock.dispose();
    _shellFocusNode.dispose();
    _danmakuFocusNode.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    final mediaVisible = widget.controller.mediaVisible;
    final isPlaying = widget.controller.playbackState.isPlaying;
    if (!mediaVisible && _speedBoosting) {
      _arrowRightDownAt = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _endSpeedBoost();
      });
    }
    if (mediaVisible != _lastMediaVisible || isPlaying != _lastIsPlaying) {
      _lastMediaVisible = mediaVisible;
      _lastIsPlaying = isPlaying;
      if (mediaVisible && isPlaying) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bumpOsdVisibility();
        });
      }
    }

    final promptVersion = widget.controller.danmakuSearchPromptVersion;
    if (promptVersion != _handledSearchPromptVersion) {
      _handledSearchPromptVersion = promptVersion;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_openDanmakuSearchDialog());
        }
      });
    }

    final geometryRevision = widget.controller.windowGeometryRevision;
    if (geometryRevision != _handledGeometryRevision) {
      _handledGeometryRevision = geometryRevision;
      _lastScheduledRect = null;
      _scheduleStageSync();
    }
  }

  Future<void> _openDanmakuSearchDialog() async {
    if (!mounted || _searchDialogOpen || !widget.controller.mediaVisible) return;
    _searchDialogOpen = true;
    _autoHideLocked = true;
    _osdHideTimer?.cancel();
    if (!_osdVisible) {
      setState(() => _osdVisible = true);
    }
    try {
      await showDialog<bool>(
        context: context,
        // Keep the scrim very light: a stuck modal barrier used to black out
        // the whole window (title bar included) if its transition froze.
        barrierColor: const Color(0x26000000),
        builder: (ctx) => DanmakuSearchDialog(
          controller: widget.controller,
          initialKeyword: widget.controller.suggestedSearchKeyword,
          guessedEpisodeNumber: widget.controller.currentIdentity?.episodeIndex,
          triggeredAutomatically: widget.controller.lastSearchPromptAuto,
        ),
      );
    } finally {
      _searchDialogOpen = false;
      _autoHideLocked = false;
      if (mounted) {
        _bumpOsdVisibility();
        _shellFocusNode.requestFocus();
      }
    }
  }

  void _onTick(Duration elapsed) {
    final delta = (elapsed - _lastTick).inMicroseconds / 1000000.0;
    _lastTick = elapsed;
    if (delta <= 0) return;

    if (widget.controller.mediaVisible) {
      _frameClock.value = _frameClock.value + 1;
    }

    _fpsWindow += delta;
    _fpsFrames++;
    if (_fpsWindow >= 0.5) {
      _uiFps.value = _fpsFrames / _fpsWindow;
      _fpsWindow = 0.0;
      _fpsFrames = 0;
    }
  }

  void _bumpOsdVisibility() {
    if (!_osdVisible) {
      setState(() => _osdVisible = true);
    }
    _osdHideTimer?.cancel();
    if (_autoHideLocked || !widget.controller.mediaVisible) {
      return;
    }
    _osdHideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _autoHideLocked) {
        return;
      }
      setState(() => _osdVisible = false);
    });
  }

  void _startSpeedBoost() {
    if (_speedBoosting) return;
    _preBoostRate = widget.controller.playbackState.rate;
    if (_preBoostRate < 1.99) {
      unawaited(widget.controller.setRate(2.0));
    }
    setState(() => _speedBoosting = true);
  }

  void _endSpeedBoost() {
    if (!_speedBoosting) return;
    unawaited(widget.controller.setRate(_preBoostRate));
    setState(() => _speedBoosting = false);
  }

  void _scheduleStageSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _stageKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      final topLeft = box.localToGlobal(Offset.zero);
      final rect = topLeft & box.size;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final visible = widget.controller.mediaVisible;
      if (_lastScheduledRect == rect &&
          _lastScheduledDpr == dpr &&
          _lastScheduledVisible == visible) {
        return;
      }
      _lastScheduledRect = rect;
      _lastScheduledDpr = dpr;
      _lastScheduledVisible = visible;
      unawaited(widget.controller.syncStageBounds(rect, dpr));
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final ctrl = widget.controller;
    if (event is KeyUpEvent) {
      if (event.logicalKey == LogicalKeyboardKey.arrowRight &&
          _arrowRightDownAt != null) {
        final held = DateTime.now().difference(_arrowRightDownAt!);
        _arrowRightDownAt = null;
        _endSpeedBoost();
        if (held < const Duration(milliseconds: 250) && ctrl.mediaVisible) {
          unawaited(ctrl.seekBy(const Duration(seconds: 5)));
          _bumpOsdVisibility();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (_danmakuFocusNode.hasFocus) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _danmakuFocusNode.unfocus();
        _shellFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.togglePlayPause());
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.seekBy(const Duration(seconds: -5)));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.arrowRight) {
      if (ctrl.mediaVisible) {
        // Hold right arrow for 2x fast-forward; a short tap still seeks +5s.
        if (_arrowRightDownAt == null) {
          _arrowRightDownAt = DateTime.now();
          _startSpeedBoost();
        }
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.arrowUp) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.setVolume(ctrl.playbackState.volume + 5));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.arrowDown) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.setVolume(ctrl.playbackState.volume - 5));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.f11 || key == LogicalKeyboardKey.keyF) {
      unawaited(ctrl.toggleFullscreen());
      _bumpOsdVisibility();
      return KeyEventResult.handled;
    } else if (key == LogicalKeyboardKey.escape) {
      if (ctrl.windowState.isFullscreen) {
        unawaited(ctrl.toggleFullscreen());
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.keyD) {
      if (ctrl.mediaVisible) {
        if (HardwareKeyboard.instance.isControlPressed) {
          ctrl.openManualDanmakuSearch();
        } else {
          ctrl.toggleDanmakuVisible();
          _bumpOsdVisibility();
        }
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.digit1) {
      unawaited(ctrl.switchQualitySlot(0));
      return KeyEventResult.handled;
    } else if (key == LogicalKeyboardKey.digit2) {
      unawaited(ctrl.switchQualitySlot(1));
      return KeyEventResult.handled;
    } else if (key == LogicalKeyboardKey.digit3) {
      unawaited(ctrl.switchQualitySlot(2));
      return KeyEventResult.handled;
    } else if (key == LogicalKeyboardKey.digit4) {
      unawaited(ctrl.switchQualitySlot(3));
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        _scheduleStageSync();
        final isFullscreen = ctrl.windowState.isFullscreen;
        final showTitleBar = !isFullscreen;

        return Focus(
          focusNode: _shellFocusNode,
          autofocus: true,
          onKeyEvent: _handleKeyEvent,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Column(
              children: <Widget>[
                AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: showTitleBar
                      ? CustomTitleBar(
                          controller: ctrl,
                          uiFpsListenable: _uiFps,
                        )
                      : const SizedBox(width: double.infinity),
                ),
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: _buildStage(ctrl),
                      ),
                      if (ctrl.diagnosticsOpen)
                        DiagnosticsDrawer(
                          controller: ctrl,
                          uiFpsListenable: _uiFps,
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildStage(VelaPlayerController ctrl) {
    return LayoutBuilder(
      key: _stageKey,
      builder: (context, constraints) {
        _scheduleStageSync();
        if (!ctrl.mediaVisible) {
          return EmptyStageHome(controller: ctrl);
        }

        return MouseRegion(
          onHover: (_) => _bumpOsdVisibility(),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // Pure alpha=0 cutout revealing Plan B Win32 Vulkan VideoHostWindow.
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () {
                    if (_danmakuFocusNode.hasFocus) {
                      _danmakuFocusNode.unfocus();
                      _shellFocusNode.requestFocus();
                      return;
                    }
                    _shellFocusNode.requestFocus();
                    unawaited(ctrl.togglePlayPause());
                    _bumpOsdVisibility();
                  },
                  onDoubleTap: () {
                    unawaited(ctrl.toggleFullscreen());
                    _bumpOsdVisibility();
                  },
                  onLongPressStart: (_) {
                    if (_danmakuFocusNode.hasFocus) return;
                    _shellFocusNode.requestFocus();
                    _startSpeedBoost();
                    _bumpOsdVisibility();
                  },
                  onLongPressEnd: (_) => _endSpeedBoost(),
                  onLongPressCancel: _endSpeedBoost,
                  child: const ColoredBox(color: Color(0x01000000)),
                ),
              ),
              IgnorePointer(
                child: DanmakuCanvasOverlay(
                  repaintListenable: _frameClock,
                  pipeline: ctrl.danmakuPipeline,
                  positionProvider: () => ctrl.interpolatedPosition,
                  visible: ctrl.danmakuVisible && !ctrl.usesMpvDanmaku,
                  opacity: ctrl.danmakuOpacity,
                  displayAreaFraction: ctrl.danmakuDisplayArea,
                  fontScale: ctrl.danmakuFontScale,
                  scrollSpeed: ctrl.danmakuScrollSpeed,
                  scaleWithScreen: ctrl.danmakuScaleWithScreen,
                  avoidSubtitles: ctrl.danmakuAvoidSubtitles,
                  maxVisibleLanes: ctrl.danmakuPipeline is VelaDanmakuPipeline
                      ? (ctrl.danmakuPipeline as VelaDanmakuPipeline)
                          .filterConfig
                          .maxVisibleLanes
                      : 12,
                ),
              ),
              if (ctrl.busy)
                const IgnorePointer(
                  child: Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Color(0x9912141A),
                        borderRadius: BorderRadius.all(Radius.circular(12)),
                      ),
                      child: Padding(
                        padding: EdgeInsets.all(14),
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Color(0xFFFB7299),
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                top: 16,
                left: 18,
                child: VelaLeftSlideToast(toast: ctrl.activeToast),
              ),
              if (_speedBoosting)
                const Positioned(
                  top: 18,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(child: Center(child: _SpeedBoostBadge())),
                ),
              if (ctrl.mediaVisible &&
                  !ctrl.playbackState.isPlaying &&
                  !_osdVisible)
                Positioned(
                  right: 16,
                  bottom: 14,
                  child: _PausedBadge(
                    onTap: () {
                      _bumpOsdVisibility();
                      unawaited(ctrl.togglePlayPause());
                    },
                  ),
                ),
              Align(
                alignment: Alignment.bottomCenter,
                child: PlaybackOsdOverlay(
                  controller: ctrl,
                  visible: _osdVisible,
                  danmakuFocusNode: _danmakuFocusNode,
                  onUserInteraction: _bumpOsdVisibility,
                  onLockAutoHideChanged: (locked) {
                    _autoHideLocked = locked;
                    if (!locked) _bumpOsdVisibility();
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PausedBadge extends StatelessWidget {
  const _PausedBadge({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.85 + 0.15 * t, child: child),
        );
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xB3000000),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0x22FFFFFF)),
          ),
          child: const Stack(
            alignment: Alignment.center,
            children: <Widget>[
              Icon(Icons.tv_rounded, size: 30, color: Colors.white),
              Positioned(
                right: 1,
                bottom: 1,
                child: Icon(
                  Icons.pause_rounded,
                  size: 14,
                  color: Colors.white,
                  shadows: <Shadow>[
                    Shadow(color: Colors.black54, blurRadius: 2),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SpeedBoostBadge extends StatelessWidget {
  const _SpeedBoostBadge();

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.9 + 0.1 * t, child: child),
        );
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xCC101218),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x33FFFFFF)),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.keyboard_double_arrow_right_rounded,
              size: 16,
              color: Color(0xFF00AEEC),
            ),
            SizedBox(width: 4),
            Text(
              '2x 快进中',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
