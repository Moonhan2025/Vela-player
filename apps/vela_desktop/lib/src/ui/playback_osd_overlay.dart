import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import 'vela_micro_widgets.dart';

enum _OsdPopover {
  none,
  quality,
  tracksAndSpeed,
  danmaku,
}

/// Bilibili-accented frosted floating playback OSD with 120-segment heatmap
/// seekbar, AnimeJaNai slot switcher, track/speed menus, and native IME
/// danmaku send capsule.
class PlaybackOsdOverlay extends StatefulWidget {
  const PlaybackOsdOverlay({
    super.key,
    required this.controller,
    required this.visible,
    required this.danmakuFocusNode,
    required this.onUserInteraction,
    required this.onLockAutoHideChanged,
  });

  final VelaPlayerController controller;
  final bool visible;
  final FocusNode danmakuFocusNode;
  final VoidCallback onUserInteraction;
  final ValueChanged<bool> onLockAutoHideChanged;

  @override
  State<PlaybackOsdOverlay> createState() => _PlaybackOsdOverlayState();
}

class _PlaybackOsdOverlayState extends State<PlaybackOsdOverlay> {
  final TextEditingController _danmakuInput = TextEditingController();
  _OsdPopover _openPopover = _OsdPopover.none;
  int _selectedColorArgb = 0xFFFFFFFF;
  bool _hoveredOsd = false;
  final Map<_OsdPopover, GlobalKey> _anchorKeys = <_OsdPopover, GlobalKey>{
    _OsdPopover.danmaku: GlobalKey(),
    _OsdPopover.quality: GlobalKey(),
    _OsdPopover.tracksAndSpeed: GlobalKey(),
  };
  double _popoverDx = 0;

  static const List<int> _danmakuPalette = <int>[
    0xFFFFFFFF,
    0xFFFB7299,
    0xFF00AEEC,
    0xFFFFD54F,
    0xFF69F0AE,
  ];

  @override
  void initState() {
    super.initState();
    widget.danmakuFocusNode.addListener(_syncAutoHideLock);
  }

  @override
  void didUpdateWidget(covariant PlaybackOsdOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.danmakuFocusNode != widget.danmakuFocusNode) {
      oldWidget.danmakuFocusNode.removeListener(_syncAutoHideLock);
      widget.danmakuFocusNode.addListener(_syncAutoHideLock);
    }
    if (!widget.visible && _openPopover != _OsdPopover.none && !_hoveredOsd) {
      _openPopover = _OsdPopover.none;
    }
  }

  @override
  void dispose() {
    widget.danmakuFocusNode.removeListener(_syncAutoHideLock);
    _danmakuInput.dispose();
    super.dispose();
  }

  void _syncAutoHideLock() {
    final locked = _hoveredOsd ||
        _openPopover != _OsdPopover.none ||
        widget.danmakuFocusNode.hasFocus;
    widget.onLockAutoHideChanged(locked);
  }

  void _togglePopover(_OsdPopover target) {
    widget.onUserInteraction();
    final next = _openPopover == target ? _OsdPopover.none : target;
    setState(() => _openPopover = next);
    if (next != _OsdPopover.none) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _recomputePopoverAnchor(next);
      });
    }
    _syncAutoHideLock();
  }

  /// Centers the card above the button that opened it (Bilibili style) and
  /// clamps it so the 340px card never leaves the window edges.
  void _recomputePopoverAnchor(_OsdPopover target) {
    final anchorBox =
        _anchorKeys[target]?.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox = context.findRenderObject() as RenderBox?;
    if (anchorBox == null || overlayBox == null) return;
    if (!anchorBox.hasSize || !overlayBox.hasSize) return;
    final center = overlayBox.globalToLocal(
      anchorBox.localToGlobal(anchorBox.size.center(Offset.zero)),
    );
    final half = overlayBox.size.width / 2;
    const halfCard = 170.0;
    final maxDx = math.max(0.0, half - halfCard - 8);
    final dx = (center.dx - half).clamp(-maxDx, maxDx);
    if ((dx - _popoverDx).abs() > 0.5) {
      setState(() => _popoverDx = dx);
    }
  }

  void _submitDanmaku() {
    final text = _danmakuInput.text.trim();
    if (text.isEmpty) return;
    unawaited(
      widget.controller.sendDanmaku(
        text: text,
        colorArgb: _selectedColorArgb,
      ),
    );
    _danmakuInput.clear();
    widget.onUserInteraction();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final state = ctrl.playbackState;
    final showControls = widget.visible ||
        _openPopover != _OsdPopover.none ||
        widget.danmakuFocusNode.hasFocus;

    return IgnorePointer(
      ignoring: !showControls,
      child: AnimatedSlide(
        offset: showControls ? Offset.zero : const Offset(0, 0.12),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        child: AnimatedOpacity(
          opacity: showControls ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) {
                  return FadeTransition(
                    opacity: animation,
                    child: ScaleTransition(
                      scale: Tween<double>(begin: 0.94, end: 1.0)
                          .animate(animation),
                      alignment: Alignment.bottomRight,
                      child: child,
                    ),
                  );
                },
                child: _openPopover == _OsdPopover.none
                    ? const SizedBox.shrink(
                        key: ValueKey<String>('popover-none'),
                      )
                    : Align(
                        key: ValueKey<String>('popover-${_openPopover.name}'),
                        alignment: Alignment.bottomCenter,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Transform.translate(
                            offset: Offset(_popoverDx, 0),
                            child: MouseRegion(
                              onEnter: (_) {
                                _hoveredOsd = true;
                                _syncAutoHideLock();
                              },
                              onExit: (_) {
                                _hoveredOsd = false;
                                _syncAutoHideLock();
                              },
                              child: _buildPopoverCard(ctrl),
                            ),
                          ),
                        ),
                      ),
              ),
              MouseRegion(
                onEnter: (_) {
                  _hoveredOsd = true;
                  _syncAutoHideLock();
                },
                onExit: (_) {
                  _hoveredOsd = false;
                  _syncAutoHideLock();
                },
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        Color(0x00000000),
                        Color(0x99000000),
                        Color(0xE0000000),
                      ],
                      stops: <double>[0.0, 0.45, 1.0],
                    ),
                  ),
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      _HeatmapSeekBar(
                        position: state.position,
                        duration: state.duration,
                        buffered: state.buffered,
                        buckets: ctrl.densityBuckets,
                        onSeek: (target) {
                          widget.onUserInteraction();
                          unawaited(ctrl.seekTo(target));
                        },
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: <Widget>[
                          _OsdIconButton(
                            tooltip: state.isPlaying ? '暂停 (Space)' : '播放 (Space)',
                            icon: state.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            iconSize: 26,
                            onTap: () {
                              widget.onUserInteraction();
                              unawaited(ctrl.togglePlayPause());
                            },
                          ),
                          const SizedBox(width: 2),
                          Text(
                            '${_fmt(state.position)} / ${_fmt(state.duration)}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          _OsdIconButton(
                            tooltip:
                                ctrl.danmakuVisible ? '关闭弹幕 (D)' : '显示弹幕 (D)',
                            icon: ctrl.danmakuVisible
                                ? Icons.subtitles_rounded
                                : Icons.subtitles_off_rounded,
                            active: ctrl.danmakuVisible,
                            onTap: () {
                              widget.onUserInteraction();
                              ctrl.toggleDanmakuVisible();
                            },
                          ),
                          KeyedSubtree(
                            key: _anchorKeys[_OsdPopover.danmaku],
                            child: _OsdIconButton(
                              tooltip: '弹幕设置',
                              icon: Icons.tune_rounded,
                              active: _openPopover == _OsdPopover.danmaku,
                              onTap: () =>
                                  _togglePopover(_OsdPopover.danmaku),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _DanmakuSendCapsule(
                              focusNode: widget.danmakuFocusNode,
                              textController: _danmakuInput,
                              danmakuEnabled: ctrl.danmakuVisible,
                              selectedColorArgb: _selectedColorArgb,
                              onCycleColor: () {
                                widget.onUserInteraction();
                                final idx = _danmakuPalette
                                    .indexOf(_selectedColorArgb);
                                setState(() {
                                  _selectedColorArgb = _danmakuPalette[
                                      (idx + 1) % _danmakuPalette.length];
                                });
                              },
                              onToggleDanmaku: () {
                                widget.onUserInteraction();
                                ctrl.toggleDanmakuVisible();
                              },
                              onSubmit: _submitDanmaku,
                            ),
                          ),
                          const SizedBox(width: 10),
                          KeyedSubtree(
                            key: _anchorKeys[_OsdPopover.quality],
                            child: _OsdPillButton(
                              label: _slotChipText(ctrl.activeSlotSpec),
                              active: _openPopover == _OsdPopover.quality ||
                                  ctrl.activeSlot > 0,
                              accent: const Color(0xFFFB7299),
                              tooltip: '画质增强与 RIFE 补帧设置',
                              leadingIcon: Icons.settings_rounded,
                              rotateIconOnHoverDegrees: -45.0,
                              onTap: () => _togglePopover(_OsdPopover.quality),
                            ),
                          ),
                          const SizedBox(width: 4),
                          KeyedSubtree(
                            key: _anchorKeys[_OsdPopover.tracksAndSpeed],
                            child: _OsdPillButton(
                              label:
                                  '${state.rate.toStringAsFixed(state.rate == state.rate.roundToDouble() ? 1 : 2)}x',
                              active: _openPopover == _OsdPopover.tracksAndSpeed,
                              accent: const Color(0xFF00AEEC),
                              onTap: () =>
                                  _togglePopover(_OsdPopover.tracksAndSpeed),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _VolumeControl(
                            controller: ctrl,
                            onInteraction: widget.onUserInteraction,
                          ),
                          const SizedBox(width: 4),
                          _OsdIconButton(
                            tooltip: '设置与实时诊断',
                            icon: Icons.settings_rounded,
                            rotateOnHoverDegrees: -45.0,
                            active: ctrl.diagnosticsOpen,
                            onTap: () {
                              widget.onUserInteraction();
                              ctrl.toggleDiagnosticsDrawer();
                            },
                          ),
                          if (!ctrl.windowState.isFullscreen)
                            _OsdIconButton(
                              tooltip: '返回主页',
                              icon: Icons.home_outlined,
                              onTap: () {
                                widget.onUserInteraction();
                                unawaited(ctrl.closeCurrentMedia());
                              },
                            ),
                          _OsdIconButton(
                            tooltip: ctrl.windowState.isFullscreen
                                ? '退出全屏 (F11)'
                                : '全屏 (F11)',
                            icon: ctrl.windowState.isFullscreen
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                            onTap: () {
                              widget.onUserInteraction();
                              unawaited(ctrl.toggleFullscreen());
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPopoverCard(VelaPlayerController ctrl) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: 340,
          constraints: const BoxConstraints(maxHeight: 340),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xD6151821),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0x26FFFFFF)),
          ),
          child: switch (_openPopover) {
            _OsdPopover.quality => _QualitySlotPopover(controller: ctrl),
            _OsdPopover.tracksAndSpeed =>
              _TracksAndSpeedPopover(controller: ctrl),
            _OsdPopover.danmaku => _DanmakuSettingsPopover(controller: ctrl),
            _OsdPopover.none => const SizedBox.shrink(),
          },
        ),
      ),
    );
  }

  static String _slotChipText(QualitySlotSpec spec) {
    if (spec.slotIndex == 0) return '原画直通';
    return spec.usesRife ? 'S${spec.slotIndex} 超分+RIFE' : 'S${spec.slotIndex} 超分';
  }

  static String _fmt(Duration d) {
    if (d <= Duration.zero) return '00:00';
    final s = d.inSeconds;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }
}

class _HeatmapSeekBar extends StatefulWidget {
  const _HeatmapSeekBar({
    required this.position,
    required this.duration,
    required this.buffered,
    required this.buckets,
    required this.onSeek,
  });

  final Duration position;
  final Duration duration;
  final Duration buffered;
  final List<DanmakuDensityBucket> buckets;
  final ValueChanged<Duration> onSeek;

  @override
  State<_HeatmapSeekBar> createState() => _HeatmapSeekBarState();
}

class _HeatmapSeekBarState extends State<_HeatmapSeekBar> {
  double? _hoverFraction;
  double? _dragFraction;

  @override
  Widget build(BuildContext context) {
    final totalMs = widget.duration.inMilliseconds;
    final activeFraction = _dragFraction ??
        (totalMs > 0
            ? (widget.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
            : 0.0);
    final bufferedFraction = totalMs > 0
        ? (widget.buffered.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth <= 0 ? 1.0 : constraints.maxWidth;
        return MouseRegion(
          onHover: (event) {
            setState(() {
              _hoverFraction = (event.localPosition.dx / width).clamp(0.0, 1.0);
            });
          },
          onExit: (_) => setState(() => _hoverFraction = null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (details) {
              if (totalMs <= 0) return;
              final f = (details.localPosition.dx / width).clamp(0.0, 1.0);
              widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
            },
            onHorizontalDragStart: (details) {
              setState(() {
                _dragFraction = (details.localPosition.dx / width).clamp(0.0, 1.0);
              });
            },
            onHorizontalDragUpdate: (details) {
              setState(() {
                _dragFraction = (details.localPosition.dx / width).clamp(0.0, 1.0);
              });
            },
            onHorizontalDragEnd: (_) {
              final f = _dragFraction;
              setState(() => _dragFraction = null);
              if (f != null && totalMs > 0) {
                widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
              }
            },
            child: SizedBox(
              height: 30,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _SeekBarPainter(
                        progress: activeFraction,
                        buffered: bufferedFraction,
                        hoverFraction: _hoverFraction,
                        buckets: widget.buckets,
                      ),
                      size: Size(width, 30),
                    ),
                  ),
                  if (_hoverFraction != null && totalMs > 0)
                    Positioned(
                      left: (_hoverFraction! * width - 26)
                          .clamp(0.0, (width - 52).clamp(0.0, double.infinity)),
                      top: -22,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xE814161D),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: const Color(0x36FFFFFF),
                              width: 0.9,
                            ),
                          ),
                          child: Text(
                            _PlaybackOsdOverlayState._fmt(
                              Duration(
                                milliseconds: (totalMs * _hoverFraction!).round(),
                              ),
                            ),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SeekBarPainter extends CustomPainter {
  _SeekBarPainter({
    required this.progress,
    required this.buffered,
    required this.hoverFraction,
    required this.buckets,
  });

  final double progress;
  final double buffered;
  final double? hoverFraction;
  final List<DanmakuDensityBucket> buckets;

  @override
  void paint(Canvas canvas, Size size) {
    final railY = size.height - 6.0;
    final hovered = hoverFraction != null;
    final heatmapHeight = hovered ? 18.0 : 13.0;
    final playedWidth = (size.width * progress).clamp(0.0, size.width);

    if (buckets.isNotEmpty) {
      final path = _buildSmoothHeatmapPath(
        buckets: buckets,
        width: size.width,
        railY: railY,
        heatmapHeight: heatmapHeight,
      );

      // Stage 0 dual-tone clipped heatmap: subtle white base wave on unplayed
      // region, vivid Bilibili Pink gradient over the played region.
      canvas.drawPath(
        path,
        Paint()..color = const Color(0x36FFFFFF),
      );
      if (playedWidth > 1.0) {
        canvas.save();
        canvas.clipRect(
          Rect.fromLTWH(0, railY - heatmapHeight - 2, playedWidth, heatmapHeight + 3),
        );
        canvas.drawPath(
          path,
          Paint()
            ..shader = const LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: <Color>[Color(0x24FB7299), Color(0x9EFB7299)],
            ).createShader(
              Rect.fromLTWH(0, railY - heatmapHeight, size.width, heatmapHeight),
            ),
        );
        canvas.restore();
      }
    }

    final trackThickness = hovered ? 4.2 : 3.0;
    final halfTrack = trackThickness * 0.5;
    final trackRadius = Radius.circular(halfTrack);

    // Track base
    final baseRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, railY - halfTrack, size.width, trackThickness),
      trackRadius,
    );
    canvas.drawRRect(baseRect, Paint()..color = Colors.white24);

    // Buffered bar
    if (buffered > 0) {
      final bufRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, railY - halfTrack, size.width * buffered, trackThickness),
        trackRadius,
      );
      canvas.drawRRect(bufRect, Paint()..color = Colors.white38);
    }

    // Played progress bar (#FB7299)
    if (playedWidth > 0) {
      final playedRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, railY - halfTrack, playedWidth, trackThickness),
        trackRadius,
      );
      canvas.drawRRect(playedRect, Paint()..color = const Color(0xFFFB7299));
    }

    // Hover indicator line
    if (hoverFraction != null) {
      final hx = (size.width * hoverFraction!).clamp(0.0, size.width);
      canvas.drawLine(
        Offset(hx, railY - 8),
        Offset(hx, railY + 4),
        Paint()
          ..color = const Color(0xCC00AEEC)
          ..strokeWidth = 1.6,
      );
    }

    // Thumb
    canvas.drawCircle(
      Offset(playedWidth, railY),
      hovered ? 6.2 : 4.8,
      Paint()..color = const Color(0xFFFB7299),
    );
    canvas.drawCircle(
      Offset(playedWidth, railY),
      2.2,
      Paint()..color = Colors.white,
    );
  }

  static Path _buildSmoothHeatmapPath({
    required List<DanmakuDensityBucket> buckets,
    required double width,
    required double railY,
    required double heatmapHeight,
  }) {
    final path = Path()..moveTo(0, railY);
    if (buckets.length == 1) {
      final y = railY - buckets.first.normalizedIntensity * heatmapHeight;
      path
        ..lineTo(0, y)
        ..lineTo(width, y)
        ..lineTo(width, railY)
        ..close();
      return path;
    }

    final step = width / (buckets.length - 1);
    final points = <Offset>[
      for (var i = 0; i < buckets.length; i++)
        Offset(i * step, railY - buckets[i].normalizedIntensity * heatmapHeight),
    ];

    path.lineTo(points.first.dx, points.first.dy);
    for (var i = 0; i < points.length - 1; i++) {
      final p0 = points[i];
      final p1 = points[i + 1];
      final mid = Offset((p0.dx + p1.dx) * 0.5, (p0.dy + p1.dy) * 0.5);
      path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
    }
    path
      ..lineTo(points.last.dx, points.last.dy)
      ..lineTo(width, railY)
      ..close();
    return path;
  }

  @override
  bool shouldRepaint(covariant _SeekBarPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.buffered != buffered ||
        oldDelegate.hoverFraction != hoverFraction ||
        oldDelegate.buckets != buckets;
  }
}

class _DanmakuSendCapsule extends StatelessWidget {
  const _DanmakuSendCapsule({
    required this.focusNode,
    required this.textController,
    required this.danmakuEnabled,
    required this.selectedColorArgb,
    required this.onCycleColor,
    required this.onToggleDanmaku,
    required this.onSubmit,
  });

  final FocusNode focusNode;
  final TextEditingController textController;
  final bool danmakuEnabled;
  final int selectedColorArgb;
  final VoidCallback onCycleColor;
  final VoidCallback onToggleDanmaku;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 34,
      decoration: BoxDecoration(
        color: const Color(0x660B0D12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: focusNode.hasFocus
              ? const Color(0xAA00AEEC)
              : const Color(0x22FFFFFF),
        ),
      ),
      child: Row(
        children: <Widget>[
          VelaInteractiveIconButton(
            tooltip: danmakuEnabled ? '隐藏弹幕 (D)' : '显示弹幕 (D)',
            icon: danmakuEnabled
                ? Icons.comment_rounded
                : Icons.comments_disabled_outlined,
            iconSize: 16,
            color: danmakuEnabled ? const Color(0xFF00AEEC) : Colors.white38,
            padding: const EdgeInsets.all(8),
            onTap: onToggleDanmaku,
          ),
          VelaTooltip(
            message: '切换弹幕颜色',
            child: GestureDetector(
              onTap: onCycleColor,
              child: Container(
                width: 14,
                height: 14,
                margin: const EdgeInsets.only(right: 6),
                decoration: BoxDecoration(
                  color: Color(selectedColorArgb),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white54, width: 1.2),
                ),
              ),
            ),
          ),
          Expanded(
            child: TextField(
              focusNode: focusNode,
              controller: textController,
              style: const TextStyle(color: Colors.white, fontSize: 12.5),
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => onSubmit(),
              decoration: const InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: '发条弹幕一起吐槽吧（支持中文 IME）…',
                hintStyle: TextStyle(color: Colors.white38, fontSize: 12),
                contentPadding: EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          GestureDetector(
            onTap: onSubmit,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: const BoxDecoration(
                color: Color(0xFF00AEEC),
                borderRadius: BorderRadius.horizontal(
                  right: Radius.circular(999),
                ),
              ),
              alignment: Alignment.center,
              child: const Text(
                '发送',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _QualitySlotPopover extends StatelessWidget {
  const _QualitySlotPopover({required this.controller});

  final VelaPlayerController controller;

  @override
  Widget build(BuildContext context) {
    final rec = controller.recommendation;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                Icons.auto_fix_high_rounded,
                size: 16,
                color: Color(0xFFFB7299),
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'AnimeJaNai 画质与补帧',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (controller.lastSwitchMs != null)
                Text(
                  '${controller.lastSwitchMs} ms',
                  style: const TextStyle(
                    color: Color(0xFF00AEEC),
                    fontSize: 11.5,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          for (final slot in controller.qualitySlots)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: controller.busy
                    ? null
                    : () => unawaited(controller.switchQualitySlot(slot.slotIndex)),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: slot.slotIndex == controller.activeSlot
                        ? const Color(0x28FB7299)
                        : const Color(0x14FFFFFF),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: slot.slotIndex == controller.activeSlot
                          ? const Color(0xAAFB7299)
                          : Colors.transparent,
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        slot.slotIndex == controller.activeSlot
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        size: 15,
                        color: slot.slotIndex == controller.activeSlot
                            ? const Color(0xFFFB7299)
                            : Colors.white54,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              'S${slot.slotIndex} · ${slot.name}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (slot.usesRife || slot.maxResolution != null)
                              Text(
                                '${slot.usesRife ? "RIFE 2x (video-sync=audio)" : "display-resample"}'
                                '${slot.maxResolution != null ? " · ≤${slot.maxResolution}" : ""}',
                                style: const TextStyle(
                                  color: Colors.white54,
                                  fontSize: 10.5,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (rec != null) ...<Widget>[
            const Divider(color: Colors.white12, height: 14),
            Text(
              'Auto-Tuner 建议：槽位 ${rec.recommendedSlot} · ${rec.reason}',
              style: const TextStyle(color: Colors.white60, fontSize: 11),
            ),
          ],
          if (controller.qualityEngine.isFilterFailed) ...<Widget>[
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => unawaited(
                  controller.switchQualitySlot(controller.activeSlot),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 15),
                label: const Text('检测到 @aji 失效 · 立即重建滤镜链'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TracksAndSpeedPopover extends StatelessWidget {
  const _TracksAndSpeedPopover({required this.controller});

  final VelaPlayerController controller;

  static const List<double> _speeds = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  @override
  Widget build(BuildContext context) {
    final state = controller.playbackState;
    final audioTracks =
        state.tracks.where((t) => t.type == TrackType.audio).toList();
    final subTracks =
        state.tracks.where((t) => t.type == TrackType.subtitle).toList();

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text(
            '倍速',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final speed in _speeds)
                ChoiceChip(
                  label: Text('${speed}x'),
                  selected: (state.rate - speed).abs() < 0.02,
                  selectedColor: const Color(0xFF00AEEC),
                  onSelected: (_) => unawaited(controller.setRate(speed)),
                ),
            ],
          ),
          const Divider(color: Colors.white12, height: 18),
          const Text(
            '音轨',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          if (audioTracks.isEmpty)
            const Text('无可选音轨', style: TextStyle(color: Colors.white38, fontSize: 11.5))
          else
            for (final t in audioTracks)
              _TrackOptionTile(
                title: _trackLabel(t),
                selected: t.isSelected,
                onTap: () => unawaited(controller.selectTrack(TrackType.audio, t.id)),
              ),
          const Divider(color: Colors.white12, height: 18),
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  '字幕',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: () async {
                  final picked = await openFile(
                    acceptedTypeGroups: const <XTypeGroup>[
                      XTypeGroup(
                        label: '字幕文件',
                        extensions: <String>['ass', 'ssa', 'srt', 'vtt'],
                      ),
                    ],
                  );
                  if (picked != null) {
                    await controller.selectTrack(
                      TrackType.subtitle,
                      'uri:${picked.path}',
                    );
                  }
                },
                child: const Text('外挂字幕', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
          _TrackOptionTile(
            title: '关闭字幕',
            selected: subTracks.every((t) => !t.isSelected),
            onTap: () => unawaited(controller.selectTrack(TrackType.subtitle, 'no')),
          ),
          for (final t in subTracks)
            _TrackOptionTile(
              title: _trackLabel(t),
              selected: t.isSelected,
              onTap: () =>
                  unawaited(controller.selectTrack(TrackType.subtitle, t.id)),
            ),
        ],
      ),
    );
  }

  static String _trackLabel(TrackInfo t) {
    final parts = <String>[
      if (t.title != null && t.title!.isNotEmpty) t.title!,
      if (t.language != null && t.language!.isNotEmpty) t.language!,
      if (t.codec != null && t.codec!.isNotEmpty) t.codec!,
    ];
    if (parts.isEmpty) return 'Track ${t.id}';
    return parts.join(' · ');
  }
}

class _TrackOptionTile extends StatelessWidget {
  const _TrackOptionTile({
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          children: <Widget>[
            Icon(
              selected ? Icons.check_circle_rounded : Icons.circle_outlined,
              size: 14,
              color: selected ? const Color(0xFF00AEEC) : Colors.white38,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : Colors.white70,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DanmakuSettingsPopover extends StatefulWidget {
  const _DanmakuSettingsPopover({required this.controller});

  final VelaPlayerController controller;

  @override
  State<_DanmakuSettingsPopover> createState() =>
      _DanmakuSettingsPopoverState();
}

class _DanmakuSettingsPopoverState extends State<_DanmakuSettingsPopover> {
  late final TextEditingController _blockedCtrl = TextEditingController(
    text: widget.controller.danmakuFilterConfig.blockedKeywords.join(', '),
  );

  VelaPlayerController get _ctrl => widget.controller;

  @override
  void dispose() {
    _blockedCtrl.dispose();
    super.dispose();
  }

  void _toggleFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) {
    unawaited(_ctrl.updateDanmakuFilter(mutate));
    setState(() {});
  }

  void _applyBlockedKeywords(String raw) {
    final keywords = raw
        .split(RegExp(r'[,，;\s]+'))
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
    _toggleFilter((config) => config.copyWith(blockedKeywords: keywords));
  }

  static String _speedLabel(double speed) {
    if (speed < 0.85) return '慢';
    if (speed > 1.2) return '快';
    return '适中';
  }

  Widget _sliderRow(
    String label,
    double value,
    double min,
    double max,
    String valueText,
    ValueChanged<double> onChanged,
    Color accent,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 11.5),
            ),
            const Spacer(),
            Text(
              valueText,
              style: TextStyle(
                color: accent,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        SizedBox(
          height: 28,
          child: SliderTheme(
            data: SliderThemeData(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: SliderComponentShape.noOverlay,
              activeTrackColor: accent,
              inactiveTrackColor: const Color(0x33FFFFFF),
              thumbColor: Colors.white,
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }

  Widget _switchRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return SizedBox(
      height: 32,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
          Transform.scale(
            scale: 0.72,
            child: Switch(
              value: value,
              activeThumbColor: const Color(0xFF00AEEC),
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final filter = _ctrl.danmakuFilterConfig;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Expanded(
                child: Text(
                  '弹幕样式与过滤',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: _ctrl.openManualDanmakuSearch,
                child: const Text('搜索绑定', style: TextStyle(fontSize: 11.5)),
              ),
              TextButton(
                onPressed: () async {
                  final picked = await openFile(
                    acceptedTypeGroups: const <XTypeGroup>[
                      XTypeGroup(
                        label: '弹幕文件',
                        extensions: <String>['xml', 'json'],
                      ),
                    ],
                  );
                  if (picked != null) {
                    final pipeline = _ctrl.danmakuPipeline;
                    if (pipeline is VelaDanmakuPipeline) {
                      await pipeline.attachLocalDanmakuFile(picked.path);
                    }
                  }
                },
                child:
                    const Text('导入 XML/JSON', style: TextStyle(fontSize: 11.5)),
              ),
            ],
          ),
          const Text(
            '按类型过滤',
            style: TextStyle(color: Colors.white38, fontSize: 11),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              _DanmakuFilterChip(
                icon: Icons.swap_horiz_rounded,
                label: '滚动',
                active: filter.showScroll,
                onTap: () => _toggleFilter(
                  (config) => config.copyWith(showScroll: !config.showScroll),
                ),
              ),
              _DanmakuFilterChip(
                icon: Icons.push_pin_outlined,
                label: '固定',
                active: filter.showTop || filter.showBottom,
                onTap: () {
                  final next = !(filter.showTop || filter.showBottom);
                  _toggleFilter(
                    (config) =>
                        config.copyWith(showTop: next, showBottom: next),
                  );
                },
              ),
              _DanmakuFilterChip(
                icon: Icons.palette_outlined,
                label: '彩色',
                active: filter.showColored,
                onTap: () => _toggleFilter(
                  (config) =>
                      config.copyWith(showColored: !config.showColored),
                ),
              ),
              const _DanmakuFilterChip(
                icon: Icons.auto_awesome_outlined,
                label: '高级',
                active: false,
                enabled: false,
              ),
            ],
          ),
          const SizedBox(height: 4),
          _sliderRow(
            '显示区域',
            _ctrl.danmakuDisplayArea,
            0.25,
            0.85,
            '${(_ctrl.danmakuDisplayArea * 100).round()}%',
            _ctrl.setDanmakuDisplayArea,
            const Color(0xFFFB7299),
          ),
          _sliderRow(
            '不透明度',
            _ctrl.danmakuOpacity,
            0.15,
            1.0,
            '${(_ctrl.danmakuOpacity * 100).round()}%',
            _ctrl.setDanmakuOpacity,
            const Color(0xFF00AEEC),
          ),
          _sliderRow(
            '弹幕字号',
            _ctrl.danmakuFontScale,
            0.3,
            2.0,
            '${(_ctrl.danmakuFontScale * 100).round()}%',
            _ctrl.setDanmakuFontScale,
            const Color(0xFF00AEEC),
          ),
          _sliderRow(
            '弹幕速度',
            _ctrl.danmakuScrollSpeed,
            0.5,
            2.0,
            _speedLabel(_ctrl.danmakuScrollSpeed),
            _ctrl.setDanmakuScrollSpeed,
            const Color(0xFFFB7299),
          ),
          _switchRow(
            '弹幕随屏幕缩放',
            _ctrl.danmakuScaleWithScreen,
            _ctrl.setDanmakuScaleWithScreen,
          ),
          _switchRow(
            '防挡字幕',
            _ctrl.danmakuAvoidSubtitles,
            _ctrl.setDanmakuAvoidSubtitles,
          ),
          const SizedBox(height: 4),
          TextField(
            controller: _blockedCtrl,
            style: const TextStyle(color: Colors.white, fontSize: 12),
            textInputAction: TextInputAction.done,
            onSubmitted: _applyBlockedKeywords,
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: const Color(0xFF0D0F14),
              hintText: '屏蔽词（逗号分隔，回车生效）',
              hintStyle: const TextStyle(color: Colors.white38, fontSize: 11.5),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Color(0xFF00AEEC)),
              ),
            ),
          ),
          const Divider(color: Colors.white12, height: 14),
          const Text(
            '已挂载弹幕源',
            style: TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 6),
          if (_ctrl.danmakuSources.isEmpty)
            const Text(
              '暂无已挂载弹幕（发送或拖拽 .xml/.json 即可叠加）',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            )
          else
            for (final source in _ctrl.danmakuSources)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0x14FFFFFF),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: <Widget>[
                    Checkbox(
                      value: source.enabled,
                      activeColor: const Color(0xFF00AEEC),
                      onChanged: (v) => unawaited(
                        _ctrl.toggleSourceEnabled(
                          source.sourceId,
                          v ?? true,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '${source.providerName} · ${source.label}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white, fontSize: 11.5),
                          ),
                          Text(
                            '${source.commentCount} 条 · 偏移 ${(source.offset.inMilliseconds / 1000).toStringAsFixed(1)}s',
                            style: const TextStyle(color: Colors.white54, fontSize: 10.5),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.remove, size: 14, color: Colors.white70),
                      onPressed: () => unawaited(
                        _ctrl.adjustSourceOffset(
                          source.sourceId,
                          const Duration(milliseconds: -500),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add, size: 14, color: Colors.white70),
                      onPressed: () => unawaited(
                        _ctrl.adjustSourceOffset(
                          source.sourceId,
                          const Duration(milliseconds: 500),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

class _VolumeControl extends StatefulWidget {
  const _VolumeControl({
    required this.controller,
    required this.onInteraction,
  });

  final VelaPlayerController controller;
  final VoidCallback onInteraction;

  @override
  State<_VolumeControl> createState() => _VolumeControlState();
}

/// Bilibili-style volume control: tapping the speaker pops a vertical slider
/// card above the icon with the numeric level on top.
class _VolumeControlState extends State<_VolumeControl> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final state = widget.controller.playbackState;
    return SizedBox(
      width: 40,
      height: 40,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: <Widget>[
          _OsdIconButton(
            tooltip: state.isMuted ? '取消静音' : '音量',
            icon: state.isMuted || state.volume <= 0.1
                ? Icons.volume_off_rounded
                : (state.volume < 50
                    ? Icons.volume_down_rounded
                    : Icons.volume_up_rounded),
            onTap: () {
              widget.onInteraction();
              setState(() => _open = !_open);
            },
          ),
          if (_open)
            Positioned(
              bottom: 44,
              child: MouseRegion(
                onEnter: (_) => widget.onInteraction(),
                child: Container(
                  width: 40,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xE6111319),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0x2EFFFFFF)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '${state.isMuted ? 0 : state.volume.round()}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFeatures: <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: 40,
                        height: 116,
                        child: RotatedBox(
                          quarterTurns: 3,
                          child: SizedBox(
                            width: 116,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3,
                                thumbShape: const RoundSliderThumbShape(
                                  enabledThumbRadius: 6,
                                ),
                                overlayShape:
                                    SliderComponentShape.noOverlay,
                                activeTrackColor: const Color(0xFF00AEEC),
                                inactiveTrackColor: const Color(0x33FFFFFF),
                                thumbColor: const Color(0xFF00AEEC),
                              ),
                              child: Slider(
                                value: state.isMuted
                                    ? 0.0
                                    : state.volume.clamp(0.0, 100.0),
                                max: 100.0,
                                onChanged: (v) {
                                  widget.onInteraction();
                                  if (state.isMuted && v > 0) {
                                    unawaited(
                                      widget.controller.toggleMute(),
                                    );
                                  }
                                  unawaited(widget.controller.setVolume(v));
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _DanmakuFilterChip extends StatelessWidget {
  const _DanmakuFilterChip({
    required this.icon,
    required this.label,
    required this.active,
    this.enabled = true,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final chip = InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        width: 64,
        padding: const EdgeInsets.symmetric(vertical: 7),
        decoration: BoxDecoration(
          color: active ? const Color(0x2EFB7299) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active ? const Color(0xAAFB7299) : const Color(0x18FFFFFF),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 17,
              color: active ? const Color(0xFFFB7299) : Colors.white60,
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                color: active ? Colors.white : Colors.white60,
                fontSize: 10.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
    if (enabled) return chip;
    return Opacity(
      opacity: 0.38,
      child: Tooltip(message: '暂不支持高级弹幕', child: chip),
    );
  }
}

class _OsdIconButton extends StatelessWidget {
  const _OsdIconButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 20,
    this.active = false,
    this.rotateOnHoverDegrees = 0.0,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final bool active;
  final double rotateOnHoverDegrees;

  @override
  Widget build(BuildContext context) {
    return VelaInteractiveIconButton(
      tooltip: tooltip,
      icon: icon,
      onTap: onTap,
      iconSize: iconSize,
      active: active,
      rotateOnHoverDegrees: rotateOnHoverDegrees,
    );
  }
}

class _OsdPillButton extends StatelessWidget {
  const _OsdPillButton({
    required this.label,
    required this.active,
    required this.accent,
    required this.onTap,
    this.tooltip,
    this.leadingIcon,
    this.rotateIconOnHoverDegrees = 0.0,
  });

  final String label;
  final bool active;
  final Color accent;
  final VoidCallback onTap;
  final String? tooltip;
  final IconData? leadingIcon;
  final double rotateIconOnHoverDegrees;

  @override
  Widget build(BuildContext context) {
    return VelaInteractivePillButton(
      label: label,
      active: active,
      accent: accent,
      onTap: onTap,
      tooltip: tooltip,
      leadingIcon: leadingIcon,
      rotateIconOnHoverDegrees: rotateIconOnHoverDegrees,
    );
  }
}
