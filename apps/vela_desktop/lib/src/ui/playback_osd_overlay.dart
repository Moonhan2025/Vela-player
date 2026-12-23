import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../playback/thumbnail_preview_service.dart';
import 'appearance_tokens_ext.dart';
import 'enhancement_status_capsule.dart';
import 'slot_labels.dart';
import 'vela_micro_widgets.dart';

part 'osd/osd_bottom_controls.dart';
part 'osd/osd_danmaku_quick_bar.dart';
part 'osd/osd_quality_popover.dart';
part 'osd/osd_seek_chapter_bar.dart';
part 'osd/osd_tracks_speed_popover.dart';
part 'osd/osd_widgets.dart';

/// Fixed 16:9 card dimensions for the seekbar hover thumbnail preview.
const Size kSeekbarThumbnailPreviewSize = Size(168, 94);

enum _OsdPopover {
  none,
  quality,
  tracks,
  speed,
  aspect,
  danmaku,
  volume,
  sendStyle,
}

/// Shell-facing handle for the currently open OSD popover (S-01).
///
/// The overlay's [_PlaybackOsdOverlayState._openPopover] field stays the single
/// source of truth; this object only mirrors "a popover is open" for the shell
/// (Escape ordering, title-bar / drawer dismissal) and forwards close requests
/// back to the overlay. It deliberately has no listeners, so opening or closing
/// a popover never rebuilds the shell stage tree or the danmaku painter.
class OsdPopoverController {
  VoidCallback? _closeHandler;
  bool _open = false;

  /// Whether any popover (quality / tracks & speed / danmaku settings / send
  /// style / volume card) is currently visible.
  bool get isOpen => _open;

  /// Closes the open popover through the overlay's own state. Returns whether a
  /// popover was open; safe to call when none is.
  bool close() {
    if (!_open) return false;
    _closeHandler?.call();
    return true;
  }

  void _attach(VoidCallback handler) => _closeHandler = handler;

  void _detach(VoidCallback handler) {
    if (identical(_closeHandler, handler)) {
      _closeHandler = null;
      _open = false;
    }
  }

  void _syncOpen(bool open) => _open = open;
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
    this.onOpenEpisodeQueue,
    this.queueDrawerOpen = false,
    this.onOpenSettings,
    this.settingsDrawerOpen = false,
    this.onOpenEnhancementCenter,
    this.thumbnailService,
    this.popoverController,
    this.onOcclusionChanged,
  });

  final VelaPlayerController controller;
  final bool visible;
  final FocusNode danmakuFocusNode;
  final VoidCallback onUserInteraction;
  final ValueChanged<bool> onLockAutoHideChanged;

  /// Opens the shell-owned episode drawer; hidden when the shell has no queue
  /// UI mounted.
  final VoidCallback? onOpenEpisodeQueue;
  final bool queueDrawerOpen;

  /// Opens the player settings drawer (separate from diagnostics).
  final VoidCallback? onOpenSettings;
  final bool settingsDrawerOpen;

  /// Opens the control center directly to the enhancement section.
  final VoidCallback? onOpenEnhancementCenter;

  /// Optional seekbar hover thumbnail preview service (fail-open when null).
  final ThumbnailPreviewService? thumbnailService;

  /// Optional shell handshake: mirrors the open/closed popover state and lets
  /// the shell dismiss the popover (Escape, title-bar click, drawer opening)
  /// without listening to or rebuilding the overlay.
  final OsdPopoverController? popoverController;

  /// Reports the real expanded/collapsed bottom-control bar state and its
  /// logical occlusion height for safe subtitle avoidance.
  final void Function(bool visible, int occludedHeightPx)? onOcclusionChanged;

  @override
  State<PlaybackOsdOverlay> createState() => _PlaybackOsdOverlayState();
}

class _PlaybackOsdOverlayState extends State<PlaybackOsdOverlay> {
  final TextEditingController _danmakuInput = TextEditingController();
  _OsdPopover _openPopover = _OsdPopover.none;
  int _selectedColorArgb = 0xFFFFFFFF;
  bool _hoveredBottomBar = false;
  bool _hoveredPopover = false;
  bool _lastReportedAutoHideLocked = false;
  bool _lockPending = false;
  int _popoverGeneration = 0;
  late int _geometryRevision;
  final Map<_OsdPopover, GlobalKey> _anchorKeys = <_OsdPopover, GlobalKey>{
    _OsdPopover.danmaku: GlobalKey(),
    _OsdPopover.quality: GlobalKey(),
    _OsdPopover.tracks: GlobalKey(),
    _OsdPopover.speed: GlobalKey(),
    _OsdPopover.aspect: GlobalKey(),
    _OsdPopover.volume: GlobalKey(),
    _OsdPopover.sendStyle: GlobalKey(),
  };
  double _popoverDx = 0;
  Size? _lastOverlaySize;
  bool _scrubbing = false;
  bool _volumeHovered = false;
  bool _lastIsPip = false;
  bool _lastIsFullscreen = false;
  bool _lastIsMaximized = false;
  bool _anchorRecomputeScheduled = false;
  Timer? _volumeCloseTimer;
  DanmakuMode _sendMode = DanmakuMode.scrollRtl;
  double _sendFontSize = 25.0;
  final GlobalKey _controlsKey = GlobalKey();
  bool _occlusionReportScheduled = false;
  bool _pendingControlsVisible = false;
  bool _lastReportedOcclusionVisible = false;
  int _lastReportedOcclusionHeight = 0;

  /// Stable tear-off handed to [OsdPopoverController] so attach/detach always
  /// compare the same callable.
  late final VoidCallback _closePopoverHandler = _requestClosePopover;

  // Distance from the overlay bottom to the floating cards' bottom edge;
  // keeps them just above the control row instead of above the seekbar band.
  static const double _popoverBottomInset = 54;

  void _syncLastWindowState(WindowStateSnapshot windowState) {
    _geometryRevision = widget.controller.windowGeometryRevision;
    _lastIsPip = windowState.isPip;
    _lastIsFullscreen = windowState.isFullscreen;
    _lastIsMaximized = windowState.isMaximized;
  }

  bool _consumeWindowBoundsChanged(WindowStateSnapshot windowState) {
    final changed =
        windowState.isFullscreen != _lastIsFullscreen ||
        windowState.isMaximized != _lastIsMaximized ||
        _geometryRevision != widget.controller.windowGeometryRevision;
    _geometryRevision = widget.controller.windowGeometryRevision;
    if (changed) {
      _hoveredBottomBar = false;
      _hoveredPopover = false;
      _volumeHovered = false;
      if (_openPopover == _OsdPopover.volume) _scheduleVolumeClose();
      _syncAutoHideLock();
    }
    _lastIsFullscreen = windowState.isFullscreen;
    _lastIsMaximized = windowState.isMaximized;
    return changed;
  }

  @override
  void initState() {
    super.initState();
    _syncLastWindowState(widget.controller.windowState);
    widget.controller.addListener(_handleControllerChanged);
    widget.danmakuFocusNode.addListener(_syncAutoHideLock);
    widget.popoverController?._attach(_closePopoverHandler);
  }

  @override
  void didUpdateWidget(covariant PlaybackOsdOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
      _syncLastWindowState(widget.controller.windowState);
    }
    if (oldWidget.danmakuFocusNode != widget.danmakuFocusNode) {
      oldWidget.danmakuFocusNode.removeListener(_syncAutoHideLock);
      widget.danmakuFocusNode.addListener(_syncAutoHideLock);
      _syncAutoHideLock();
    }
    if (oldWidget.popoverController != widget.popoverController) {
      oldWidget.popoverController?._detach(_closePopoverHandler);
      widget.popoverController?._attach(_closePopoverHandler);
      widget.popoverController?._syncOpen(
        _openPopover != _OsdPopover.none,
      );
    }
    final windowState = widget.controller.windowState;
    final isPip = windowState.isPip;
    final pipChanged = isPip != _lastIsPip;
    _lastIsPip = isPip;
    final windowBoundsChanged = _consumeWindowBoundsChanged(windowState);
    if (!widget.visible || pipChanged || oldWidget.controller != widget.controller) {
      _resetTransientInteractionState(unfocusDanmaku: true);
      _syncAutoHideLock();
    } else if (windowBoundsChanged && _openPopover != _OsdPopover.none) {
      _schedulePopoverAnchorRecompute();
    }
  }

  @override
  void dispose() {
    _volumeCloseTimer?.cancel();
    _emitOcclusion(false, 0);
    widget.controller.removeListener(_handleControllerChanged);
    widget.danmakuFocusNode.removeListener(_syncAutoHideLock);
    widget.popoverController?._detach(_closePopoverHandler);
    _danmakuInput.dispose();
    super.dispose();
  }

  void _scheduleOcclusionReport(bool controlsVisible) {
    _pendingControlsVisible = controlsVisible;
    if (_occlusionReportScheduled) return;
    _occlusionReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _occlusionReportScheduled = false;
      if (!mounted) return;
      final visible = _pendingControlsVisible;
      final box = _controlsKey.currentContext?.findRenderObject() as RenderBox?;
      final height = visible && box != null && box.hasSize
          ? box.size.height.ceil()
          : 0;
      _emitOcclusion(visible && height > 0, height);
    });
  }

  void _emitOcclusion(bool visible, int heightPx) {
    final normalizedHeight = visible && heightPx > 0 ? heightPx : 0;
    final normalizedVisible = normalizedHeight > 0;
    if (_lastReportedOcclusionVisible == normalizedVisible &&
        _lastReportedOcclusionHeight == normalizedHeight) {
      return;
    }
    _lastReportedOcclusionVisible = normalizedVisible;
    _lastReportedOcclusionHeight = normalizedHeight;
    widget.onOcclusionChanged?.call(normalizedVisible, normalizedHeight);
  }

  void _handleControllerChanged() {
    final windowState = widget.controller.windowState;
    final isPip = windowState.isPip;
    final windowBoundsChanged = _consumeWindowBoundsChanged(windowState);

    if (isPip != _lastIsPip) {
      _lastIsPip = isPip;

      final dirty = _resetTransientInteractionState(unfocusDanmaku: true);
      if (!mounted) return;
      if (dirty) {
        setState(() {});
      }
      _syncAutoHideLock();
      return;
    }

    if (windowBoundsChanged && _openPopover != _OsdPopover.none) {
      _schedulePopoverAnchorRecompute();
    }
  }

  bool _resetTransientInteractionState({bool unfocusDanmaku = false}) {
    var autoHideLockDirty = false;
    if (_hoveredBottomBar || _hoveredPopover) {
      _hoveredBottomBar = false;
      _hoveredPopover = false;
      autoHideLockDirty = true;
    }
    if (_scrubbing) {
      _scrubbing = false;
      autoHideLockDirty = true;
    }
    if (_openPopover != _OsdPopover.none) {
      _popoverGeneration++;
      _openPopover = _OsdPopover.none;
      _volumeHovered = false;
      _volumeCloseTimer?.cancel();
      widget.popoverController?._syncOpen(false);
      autoHideLockDirty = true;
    }
    if (unfocusDanmaku && widget.danmakuFocusNode.hasFocus) {
      widget.danmakuFocusNode.unfocus();
      autoHideLockDirty = true;
    }
    return autoHideLockDirty;
  }

  void _syncAutoHideLock() {
    if (_lockPending) return;
    _lockPending = true;
    void report() {
      _lockPending = false;
      if (!mounted) return;
      final locked =
          widget.visible &&
          (_hoveredBottomBar ||
              _hoveredPopover ||
              _scrubbing ||
              _openPopover != _OsdPopover.none ||
              (!widget.controller.windowState.isPip &&
                  widget.danmakuFocusNode.hasFocus));
      if (_lastReportedAutoHideLocked == locked) return;
      _lastReportedAutoHideLocked = locked;
      widget.onLockAutoHideChanged(locked);
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => report());
    } else {
      scheduleMicrotask(report);
    }
  }

  void _togglePopover(_OsdPopover target) {
    widget.onUserInteraction();
    final next = _openPopover == target ? _OsdPopover.none : target;
    _setOpenPopover(next);
    if (next != _OsdPopover.none) {
      _schedulePopoverAnchorRecompute();
    }
  }

  /// Single write path for `_openPopover`: keeps the auto-hide lock and the
  /// shell's [OsdPopoverController] mirror in sync with the state itself.
  void _setOpenPopover(_OsdPopover next) {
    if (_openPopover == next) return;
    _popoverGeneration++;
    _hoveredPopover = false;
    _volumeCloseTimer?.cancel();
    if (next != _OsdPopover.volume) _volumeHovered = false;
    setState(() => _openPopover = next);
    widget.popoverController?._syncOpen(next != _OsdPopover.none);
    _syncAutoHideLock();
  }

  /// Closes the current popover (outside click, Escape, title-bar click, or a
  /// drawer taking over). No-op when none is open.
  void _requestClosePopover() {
    if (_openPopover == _OsdPopover.none) return;
    _setOpenPopover(_OsdPopover.none);
  }

  /// Hovering the speaker opens the vertical volume card (Bilibili style) and
  /// tapping it toggles mute instead of toggling the card.
  void _handleVolumeHover(bool hovering) {
    if (hovering) {
      widget.onUserInteraction();
      _volumeHovered = true;
      _volumeCloseTimer?.cancel();
      if (_openPopover == _OsdPopover.none) {
        _setOpenPopover(_OsdPopover.volume);
        _schedulePopoverAnchorRecompute();
      }
      return;
    }
    _volumeHovered = false;
    if (_openPopover == _OsdPopover.volume) {
      _scheduleVolumeClose();
    }
  }

  void _onVolumeCardHover(bool hovering) {
    if (_openPopover != _OsdPopover.volume) return;
    _volumeHovered = hovering;
    _volumeCloseTimer?.cancel();
    if (!hovering) _scheduleVolumeClose();
  }

  void _scheduleVolumeClose() {
    _volumeCloseTimer?.cancel();
    _volumeCloseTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted || _volumeHovered) return;
      if (_openPopover != _OsdPopover.volume) return;
      _setOpenPopover(_OsdPopover.none);
    });
  }

  double _popoverHalfWidth(_OsdPopover target) =>
      target == _OsdPopover.volume ? 28.0 : 170.0;

  double _clampPopoverDx(
    double dx,
    _OsdPopover target,
    double overlayWidth,
  ) {
    final half = overlayWidth / 2;
    final maxDx = math.max(0.0, half - _popoverHalfWidth(target) - 8);
    return dx.clamp(-maxDx, maxDx);
  }

  void _schedulePopoverAnchorRecompute() {
    if (_openPopover == _OsdPopover.none || _anchorRecomputeScheduled) return;
    _anchorRecomputeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchorRecomputeScheduled = false;
      if (!mounted || _openPopover == _OsdPopover.none) return;
      _recomputePopoverAnchor(_openPopover);
    });
  }

  /// Centers the card above the button that opened it (Bilibili style) and
  /// clamps it so the card never leaves the window edges.
  void _recomputePopoverAnchor(_OsdPopover target) {
    if (!mounted || _openPopover != target) return;
    final anchorBox =
        _anchorKeys[target]?.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox = context.findRenderObject() as RenderBox?;
    if (anchorBox == null || overlayBox == null) return;
    if (!anchorBox.hasSize || !overlayBox.hasSize) return;
    final center = overlayBox.globalToLocal(
      anchorBox.localToGlobal(anchorBox.size.center(Offset.zero)),
    );
    final half = overlayBox.size.width / 2;
    final dx = _clampPopoverDx(center.dx - half, target, overlayBox.size.width);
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
        mode: _sendMode,
        colorArgb: _selectedColorArgb,
        fontSize: _sendFontSize,
      ),
    );
    _danmakuInput.clear();
    widget.onUserInteraction();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final showControls = widget.visible ||
        _openPopover != _OsdPopover.none ||
        (!ctrl.windowState.isPip && widget.danmakuFocusNode.hasFocus);
    _scheduleOcclusionReport(showControls);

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
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (_lastOverlaySize != constraints.biggest) {
                _lastOverlaySize = constraints.biggest;
                if (_openPopover != _OsdPopover.none) {
                  _schedulePopoverAnchorRecompute();
                }
              }
              final generation = _popoverGeneration;
              final clampedDx = _openPopover == _OsdPopover.none
                  ? 0.0
                  : _clampPopoverDx(
                      _popoverDx,
                      _openPopover,
                      constraints.maxWidth,
                    );
              final card = _openPopover == _OsdPopover.none
                  ? null
                  : _buildPopoverCard(ctrl);
              final guardedCard = card == null
                  ? null
                  : (constraints.maxHeight >= 440
                      ? card
                      : ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: math.max(
                              120.0,
                              constraints.maxHeight - _popoverBottomInset - 8,
                            ),
                          ),
                          child: SingleChildScrollView(child: card),
                        ));
              return Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  // Outside-click scrim (S-01): while a popover is open it covers
                  // the whole stage so a click on the picture / any empty stage
                  // area dismisses the card instead of falling through to the
                  // stage's play-pause gesture. It sits below the control bar and
                  // the card itself, which keep pointer priority.
                  if (_openPopover != _OsdPopover.none)
                    Positioned.fill(
                      key: const ValueKey<String>('osd-popover-scrim'),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _requestClosePopover,
                        child: const ColoredBox(color: Color(0x00000000)),
                      ),
                    ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: MouseRegion(
                      onEnter: (_) {
                        _hoveredBottomBar = true;
                        _syncAutoHideLock();
                      },
                      onExit: (_) {
                        _hoveredBottomBar = false;
                        _syncAutoHideLock();
                      },
                      child: KeyedSubtree(
                        key: _controlsKey,
                        child: _OsdBottomControls(
                          controller: ctrl,
                          showControls: showControls,
                          danmakuFocusNode: widget.danmakuFocusNode,
                          danmakuInput: _danmakuInput,
                          openPopover: _openPopover,
                          anchorKeys: _anchorKeys,
                          onTogglePopover: _togglePopover,
                          onVolumeHover: _handleVolumeHover,
                          onScrubbingChanged: (active) {
                            _scrubbing = active;
                            _syncAutoHideLock();
                          },
                          onSubmitDanmaku: _submitDanmaku,
                          onUserInteraction: widget.onUserInteraction,
                          thumbnailService: widget.thumbnailService,
                          onOpenEpisodeQueue: widget.onOpenEpisodeQueue,
                          queueDrawerOpen: widget.queueDrawerOpen,
                          onOpenSettings: widget.onOpenSettings,
                          settingsDrawerOpen: widget.settingsDrawerOpen,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: _popoverBottomInset,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      transitionBuilder: (child, animation) {
                        final slide = Tween<Offset>(
                          begin: const Offset(0, 0.18),
                          end: Offset.zero,
                        ).animate(
                          CurvedAnimation(
                            parent: animation,
                            curve: Curves.easeOutCubic,
                          ),
                        );
                        return FadeTransition(
                          opacity: animation,
                          child: SlideTransition(position: slide, child: child),
                        );
                      },
                      child: _openPopover == _OsdPopover.none
                          ? const SizedBox.shrink(
                              key: ValueKey<String>('popover-none'),
                            )
                          : Align(
                              key: ValueKey<String>('popover-${_openPopover.name}'),
                              alignment: Alignment.bottomCenter,
                              heightFactor: 1.0,
                              child: Transform.translate(
                                offset: Offset(clampedDx, 0),
                                child: MouseRegion(
                                  onEnter: (_) {
                                    if (generation != _popoverGeneration) return;
                                    _hoveredPopover = true;
                                    _onVolumeCardHover(true);
                                    _syncAutoHideLock();
                                  },
                                  onExit: (_) {
                                    if (generation != _popoverGeneration) return;
                                    _hoveredPopover = false;
                                    _onVolumeCardHover(false);
                                    _syncAutoHideLock();
                                  },
                                  child: guardedCard,
                                ),
                              ),
                            ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPopoverCard(VelaPlayerController ctrl) {
    if (_openPopover == _OsdPopover.volume) {
      return _VolumeCard(
        controller: ctrl,
        onInteraction: widget.onUserInteraction,
      );
    }
    if (_openPopover == _OsdPopover.quality) {
      return _QualitySlotPopover(
        controller: ctrl,
        onOpenEnhancementCenter: widget.onOpenEnhancementCenter == null
            ? null
            : () {
                _requestClosePopover();
                widget.onOpenEnhancementCenter!();
              },
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: 340,
        constraints: const BoxConstraints(maxHeight: 340),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: VelaAppearanceScope.of(context).overlaySurfaceColor,
          borderRadius: BorderRadius.circular(14),
          border: VelaAppearanceScope.of(context).overlayBorder,
        ),
        child: switch (_openPopover) {
          _OsdPopover.tracks => _TracksPopover(
            controller: ctrl,
          ),
          _OsdPopover.speed => _SpeedPopover(
            controller: ctrl,
            onOpenSettings: widget.onOpenSettings == null
                ? null
                : () {
                    _setOpenPopover(_OsdPopover.none);
                    widget.onOpenSettings!();
                  },
          ),
          _OsdPopover.danmaku => _DanmakuSettingsPopover(
            controller: ctrl,
            onClosePopover: _requestClosePopover,
          ),
          _OsdPopover.aspect => ValueListenableBuilder<VideoAspectPreset>(
            valueListenable: ctrl.videoAspectPresetNotifier,
            builder: (context, current, _) => SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('画面比例'),
                  for (final preset in VideoAspectPreset.values)
                    _TrackOptionTile(
                      title: preset.displayLabel,
                      selected: preset == current,
                      onTap: () {
                        _requestClosePopover();
                        unawaited(ctrl.setVideoAspectPreset(preset));
                      },
                    ),
                ],
              ),
            ),
          ),
          _OsdPopover.sendStyle => _SendStylePopover(
            fontSize: _sendFontSize,
            mode: _sendMode,
            colorArgb: _selectedColorArgb,
            onFontSize: (value) {
              widget.onUserInteraction();
              setState(() => _sendFontSize = value);
            },
            onMode: (mode) {
              widget.onUserInteraction();
              setState(() => _sendMode = mode);
            },
            onColor: (color) {
              widget.onUserInteraction();
              setState(() => _selectedColorArgb = color);
            },
          ),
          _OsdPopover.quality ||
          _OsdPopover.volume ||
          _OsdPopover.none =>
            const SizedBox.shrink(),
        },
      ),
    );
  }

}
