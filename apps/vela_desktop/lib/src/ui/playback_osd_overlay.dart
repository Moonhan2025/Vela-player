import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../playback/thumbnail_preview_service.dart';
import 'enhancement_status_capsule.dart';
import 'slot_labels.dart';
import 'vela_micro_widgets.dart';

/// Fixed 16:9 card dimensions for the seekbar hover thumbnail preview.
const Size kSeekbarThumbnailPreviewSize = Size(168, 94);

enum _OsdPopover {
  none,
  quality,
  tracksAndSpeed,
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
    if (identical(_closeHandler, handler)) _closeHandler = null;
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
    _OsdPopover.aspect: GlobalKey(),
    _OsdPopover.volume: GlobalKey(),
    _OsdPopover.sendStyle: GlobalKey(),
  };
  double _popoverDx = 0;
  bool _scrubbing = false;
  bool _volumeHovered = false;
  Timer? _volumeCloseTimer;
  DanmakuMode _sendMode = DanmakuMode.scrollRtl;
  double _sendFontSize = 25.0;

  /// Stable tear-off handed to [OsdPopoverController] so attach/detach always
  /// compare the same callable.
  late final VoidCallback _closePopoverHandler = _requestClosePopover;

  // Distance from the overlay bottom to the floating cards' bottom edge;
  // keeps them just above the control row instead of above the seekbar band.
  static const double _popoverBottomInset = 54;

  @override
  void initState() {
    super.initState();
    widget.danmakuFocusNode.addListener(_syncAutoHideLock);
    widget.popoverController?._attach(_closePopoverHandler);
  }

  @override
  void didUpdateWidget(covariant PlaybackOsdOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.danmakuFocusNode != widget.danmakuFocusNode) {
      oldWidget.danmakuFocusNode.removeListener(_syncAutoHideLock);
      widget.danmakuFocusNode.addListener(_syncAutoHideLock);
    }
    if (oldWidget.popoverController != widget.popoverController) {
      oldWidget.popoverController?._detach(_closePopoverHandler);
      widget.popoverController?._attach(_closePopoverHandler);
      widget.popoverController?._syncOpen(
        _openPopover != _OsdPopover.none,
      );
    }
    if (!widget.visible) {
      // The shell hid the whole OSD (auto-hide, queue drawer, control centre or
      // media close). Hover / popover state must not survive invisibly or it
      // would keep the shell's auto-hide lock stuck for the next episode.
      var autoHideLockDirty = false;
      if (_hoveredOsd) {
        _hoveredOsd = false;
        autoHideLockDirty = true;
      }
      if (_scrubbing) {
        _scrubbing = false;
        autoHideLockDirty = true;
      }
      if (_openPopover != _OsdPopover.none) {
        _openPopover = _OsdPopover.none;
        _volumeHovered = false;
        _volumeCloseTimer?.cancel();
        widget.popoverController?._syncOpen(false);
        autoHideLockDirty = true;
      }
      if (autoHideLockDirty) {
        // Deferred: the shell reacts by bumping its own OSD visibility, which
        // must never call setState while this build pass is still running.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncAutoHideLock();
        });
      }
    }
  }

  @override
  void dispose() {
    _volumeCloseTimer?.cancel();
    widget.danmakuFocusNode.removeListener(_syncAutoHideLock);
    widget.popoverController?._detach(_closePopoverHandler);
    // The shell must never believe a popover is open after this state is gone
    // (e.g. the media closed and the whole stage was replaced).
    widget.popoverController?._syncOpen(false);
    _danmakuInput.dispose();
    super.dispose();
  }

  void _syncAutoHideLock() {
    final locked = _hoveredOsd ||
        _scrubbing ||
        _openPopover != _OsdPopover.none ||
        widget.danmakuFocusNode.hasFocus;
    widget.onLockAutoHideChanged(locked);
  }

  void _togglePopover(_OsdPopover target) {
    widget.onUserInteraction();
    final next = _openPopover == target ? _OsdPopover.none : target;
    _setOpenPopover(next);
    if (next != _OsdPopover.none) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _recomputePopoverAnchor(next);
      });
    }
  }

  /// Single write path for `_openPopover`: keeps the auto-hide lock and the
  /// shell's [OsdPopoverController] mirror in sync with the state itself.
  void _setOpenPopover(_OsdPopover next) {
    if (_openPopover == next) return;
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
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _recomputePopoverAnchor(_OsdPopover.volume);
        });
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

  /// Centers the card above the button that opened it (Bilibili style) and
  /// clamps it so the card never leaves the window edges.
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
    final halfCard = target == _OsdPopover.volume ? 28.0 : 170.0;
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
    final state = ctrl.playbackState;
    final showControls = widget.visible ||
        _openPopover != _OsdPopover.none ||
        widget.danmakuFocusNode.hasFocus;

    final controls = IgnorePointer(
      ignoring: !showControls,
      child: AnimatedSlide(
        offset: showControls ? Offset.zero : const Offset(0, 0.12),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        child: AnimatedOpacity(
          opacity: showControls ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          child: Stack(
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
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ListenableBuilder(
                        listenable: Listenable.merge([
                          ctrl.playbackPositionListenable,
                          ctrl.playbackPreferencesNotifier,
                        ]),
                        builder: (context, _) {
                          final posState = ctrl.playbackPositionListenable.value;
                          return _HeatmapSeekBar(
                            position: posState.position,
                            duration: posState.duration,
                            chaptersListenable: ctrl.chaptersListenable,
                            buffered: posState.buffered,
                            buckets: ctrl.densityBuckets,
                            thumbnailService: widget.thumbnailService,
                            previewEnabled: ctrl.playbackPreferencesNotifier
                                .value.seekThumbnailPreviewEnabled,
                            mediaKey: ctrl.currentItem?.locator,
                            osdVisible: showControls,
                            onScrubbingChanged: (active) {
                              _scrubbing = active;
                              _syncAutoHideLock();
                            },
                            onSeek: (target) {
                              widget.onUserInteraction();
                              unawaited(ctrl.seekTo(target));
                            },
                          );
                        },
                      ),
                      const SizedBox(height: 2),
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final maxWidth = constraints.maxWidth;
                          final compact = maxWidth < 720;
                          final timeReadout = ValueListenableBuilder<PlaybackState>(
                            valueListenable: ctrl.playbackPositionListenable,
                            builder: (context, posState, _) {
                              return Text(
                                '${_fmt(posState.position)} / ${_fmt(posState.duration)}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: <ui.FontFeature>[
                                    ui.FontFeature.tabularFigures(),
                                  ],
                                ),
                              );
                            },
                          );
                          if (ctrl.windowState.isPip) {
                            return Row(
                              children: <Widget>[
                                _OsdIconButton(
                                  tooltip: state.isPlaying
                                      ? '暂停 (Space)'
                                      : '播放 (Space)',
                                  icon: state.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  iconSize: 30,
                                  onTap: () {
                                    widget.onUserInteraction();
                                    unawaited(ctrl.togglePlayPause());
                                  },
                                ),
                                const Spacer(),
                                timeReadout,
                              ],
                            );
                          }

                          final leftCluster = <Widget>[
                            if (ctrl.hasPreviousLocalEpisode) ...<Widget>[
                              _skipEpisodeButton(previous: true),
                              const SizedBox(width: 2),
                            ],
                            _OsdIconButton(
                              tooltip:
                                  state.isPlaying ? '暂停 (Space)' : '播放 (Space)',
                              icon: state.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              iconSize: 30,
                              onTap: () {
                                widget.onUserInteraction();
                                unawaited(ctrl.togglePlayPause());
                              },
                            ),
                            _skipEpisodeButton(previous: false),
                            const SizedBox(width: 6),
                            timeReadout,
                          ];

                          final danmakuToggleButton = _OsdIconButton(
                            tooltip: ctrl.danmakuVisible
                                ? '关闭弹幕 (D)'
                                : '显示弹幕 (D)',
                            icon: ctrl.danmakuVisible
                                ? Icons.subtitles_rounded
                                : Icons.subtitles_off_rounded,
                            active: ctrl.danmakuVisible,
                            onTap: () {
                              widget.onUserInteraction();
                              ctrl.toggleDanmakuVisible();
                            },
                          );
                          final danmakuSettingsButton = KeyedSubtree(
                            key: _anchorKeys[_OsdPopover.danmaku],
                            child: _OsdIconButton(
                              tooltip: '弹幕设置',
                              icon: Icons.tune_rounded,
                              active: _openPopover == _OsdPopover.danmaku,
                              onTap: () => _togglePopover(_OsdPopover.danmaku),
                            ),
                          );

                          final rightCluster = <Widget>[
                            if (!compact) ...<Widget>[
                              KeyedSubtree(
                                key: _anchorKeys[_OsdPopover.quality],
                                child: ValueListenableBuilder<EnhancementStatus>(
                                  valueListenable: ctrl.enhancementStatus,
                                  builder: (context, status, _) {
                                    final hasFallbackWarning =
                                        _hasEnhancementFallbackWarning(
                                      ctrl,
                                      status,
                                    );
                                    final badgeColor =
                                        ctrl.qualityEngine.isFilterFailed &&
                                                !_hasEnhancementStatusWarning(
                                                  status,
                                                )
                                            ? const Color(0xFFFFB74D)
                                            : enhancementActivationColor(
                                                status.activation,
                                              );
                                    return Stack(
                                      clipBehavior: Clip.none,
                                      children: <Widget>[
                                        _OsdPillButton(
                                          key: const ValueKey<String>(
                                            'osd-quality-pill',
                                          ),
                                          label: qualitySlotPrimaryLabel(
                                            ctrl.activeSlotSpec,
                                          ),
                                          active:
                                              _openPopover ==
                                                  _OsdPopover.quality ||
                                              ctrl.activeSlot > 0,
                                          accent: const Color(0xFFFB7299),
                                          tooltip: '画质增强',
                                          leadingIcon: Icons.settings_rounded,
                                          rotateIconOnHoverDegrees: -45.0,
                                          onTap: () => _togglePopover(
                                            _OsdPopover.quality,
                                          ),
                                        ),
                                        if (hasFallbackWarning)
                                          Positioned(
                                            top: 3,
                                            right: 3,
                                            child: IgnorePointer(
                                              child: Container(
                                                key: const ValueKey<String>(
                                                  'osd-quality-fallback-dot',
                                                ),
                                                width: 7,
                                                height: 7,
                                                decoration: BoxDecoration(
                                                  color: badgeColor,
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color: const Color(
                                                      0xFF151821,
                                                    ),
                                                    width: 1,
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
                              const SizedBox(width: 4),
                              KeyedSubtree(
                                key: _anchorKeys[_OsdPopover.tracksAndSpeed],
                                child: _OsdPillButton(
                                  label:
                                      '${state.rate.toStringAsFixed(state.rate == state.rate.roundToDouble() ? 1 : 2)}x',
                                  active:
                                      _openPopover ==
                                      _OsdPopover.tracksAndSpeed,
                                  accent: const Color(0xFF00AEEC),
                                  onTap: () => _togglePopover(
                                    _OsdPopover.tracksAndSpeed,
                                  ),
                                ),
                              ),
                            ],
                            KeyedSubtree(
                              key: _anchorKeys[_OsdPopover.aspect],
                              child: _OsdIconButton(
                                tooltip: '画面比例',
                                icon: Icons.aspect_ratio_rounded,
                                active: _openPopover == _OsdPopover.aspect,
                                onTap: () => _togglePopover(_OsdPopover.aspect),
                              ),
                            ),
                            const SizedBox(width: 6),
                            KeyedSubtree(
                              key: _anchorKeys[_OsdPopover.volume],
                              child: _VolumeControl(
                                controller: ctrl,
                                onInteraction: widget.onUserInteraction,
                                onHoverChanged: _handleVolumeHover,
                              ),
                            ),
                            const SizedBox(width: 4),
                            if (!compact)
                              KeyedSubtree(
                                key: const ValueKey<String>('osd-settings'),
                                child: _OsdIconButton(
                                  tooltip: '播放设置',
                                  icon: Icons.settings_rounded,
                                  rotateOnHoverDegrees: -45.0,
                                  active: widget.settingsDrawerOpen,
                                  onTap: () {
                                    widget.onUserInteraction();
                                    widget.onOpenSettings?.call();
                                  },
                                ),
                              ),
                            if (!compact && widget.onOpenEpisodeQueue != null)
                              KeyedSubtree(
                                key: const ValueKey<String>(
                                  'osd-episode-queue',
                                ),
                                child: _OsdIconButton(
                                  tooltip: '选集',
                                  icon: Icons.playlist_play_rounded,
                                  active: widget.queueDrawerOpen,
                                  onTap: () {
                                    widget.onUserInteraction();
                                    widget.onOpenEpisodeQueue!();
                                  },
                                ),
                              ),
                            KeyedSubtree(
                              key: const ValueKey<String>('osd-fullscreen'),
                              child: _OsdIconButton(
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
                            ),
                          ];

                          final capsuleWidget = KeyedSubtree(
                            key: _anchorKeys[_OsdPopover.sendStyle],
                            child: _DanmakuSendCapsule(
                              focusNode: widget.danmakuFocusNode,
                              textController: _danmakuInput,
                              styleActive:
                                  _openPopover == _OsdPopover.sendStyle,
                              onOpenStyle: () =>
                                  _togglePopover(_OsdPopover.sendStyle),
                              onSubmit: _submitDanmaku,
                            ),
                          );

                          const double danmakuLeftControlsWidth = 80.0;
                          final estimatedLeftWidth =
                              (ctrl.hasPreviousLocalEpisode ? 38.0 : 0.0) +
                              42.0 +
                              36.0 +
                              6.0 +
                              (state.duration.inHours > 0 ? 132.0 : 96.0) +
                              12.0;
                          final estimatedRightWidth =
                              104.0 +
                              4.0 +
                              58.0 +
                              6.0 +
                              40.0 +
                              4.0 +
                              36.0 +
                              36.0 +
                              (widget.onOpenEpisodeQueue != null ? 36.0 : 0.0) +
                              36.0 +
                              16.0;
                          final halfWidth = maxWidth / 2;
                          final maxCenteredHalf = math.min(
                            halfWidth -
                                estimatedLeftWidth -
                                danmakuLeftControlsWidth,
                            halfWidth - estimatedRightWidth,
                          );
                          final canCenterCapsule =
                              !compact && maxCenteredHalf >= 125.0;

                          if (canCenterCapsule) {
                            final centeredWidth =
                                (maxCenteredHalf * 2).clamp(250.0, 300.0);
                            final groupLeft =
                                (maxWidth - centeredWidth) / 2 -
                                danmakuLeftControlsWidth;
                            return Stack(
                              alignment: Alignment.center,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    ...leftCluster,
                                    const Spacer(),
                                    ...rightCluster,
                                  ],
                                ),
                                Positioned(
                                  left: groupLeft,
                                  top: 0,
                                  bottom: 0,
                                  child: Center(
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        SizedBox(
                                          width: danmakuLeftControlsWidth,
                                          child: Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.end,
                                            children: <Widget>[
                                              danmakuToggleButton,
                                              danmakuSettingsButton,
                                              const SizedBox(width: 8),
                                            ],
                                          ),
                                        ),
                                        SizedBox(
                                          key: const ValueKey<String>(
                                            'osd-danmaku-capsule-centered',
                                          ),
                                          width: centeredWidth,
                                          child: capsuleWidget,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            );
                          }

                          // Keep the full set of controls at intermediate
                          // widths where the send capsule needs its own row.
                          if ((!compact && maxWidth < 870) ||
                              (maxWidth >= 460 && maxWidth < 510)) {
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    danmakuToggleButton,
                                    if (!compact) danmakuSettingsButton,
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 300),
                                        child: capsuleWidget,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Row(children: [
                                  ...leftCluster,
                                  const Spacer(),
                                  ...rightCluster,
                                ]),
                              ],
                            );
                          }

                          return Row(
                            children: <Widget>[
                              ...leftCluster,
                              const SizedBox(width: 8),
                              if (maxWidth >= 460) ...<Widget>[
                                danmakuToggleButton,
                                if (!compact) danmakuSettingsButton,
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.center,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: 300,
                                      ),
                                      child: capsuleWidget,
                                    ),
                                  ),
                                ),
                              ] else ...<Widget>[
                                const Spacer(),
                                danmakuToggleButton,
                              ],
                              const SizedBox(width: 8),
                              ...rightCluster,
                            ],
                          );
                        },
                      ),
                    ],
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
                            offset: Offset(_popoverDx, 0),
                            child: MouseRegion(
                              onEnter: (_) {
                                _hoveredOsd = true;
                                _onVolumeCardHover(true);
                                _syncAutoHideLock();
                              },
                              onExit: (_) {
                                _hoveredOsd = false;
                                _onVolumeCardHover(false);
                                _syncAutoHideLock();
                              },
                              child: _buildPopoverCard(ctrl),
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
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned(
          right: 20,
          bottom: 98,
          child: ValueListenableBuilder<ChapterSkipSuggestion?>(
            valueListenable: ctrl.skipSuggestionListenable,
            builder: (context, suggestion, _) {
              if (suggestion == null || !ctrl.mediaVisible) {
                return const SizedBox.shrink();
              }
              return Material(
                color: const Color(0xE814161D),
                shape: const StadiumBorder(
                  side: BorderSide(color: Colors.white24),
                ),
                clipBehavior: Clip.antiAlias,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        minimumSize: const Size(0, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () =>
                          unawaited(ctrl.skipCurrentChapterSegment()),
                      child: Text(
                        suggestion.label,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭跳过提示',
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      onPressed: ctrl.dismissCurrentSkipSuggestion,
                      icon: const Icon(
                        Icons.close,
                        size: 14,
                        color: Colors.white60,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        controls,
      ],
    );
  }

  Widget _skipEpisodeButton({required bool previous}) {
    final ctrl = widget.controller;
    final enabled =
        previous ? ctrl.hasPreviousLocalEpisode : ctrl.hasNextLocalEpisode;
    final title =
        previous ? ctrl.previousLocalEpisodeTitle : ctrl.nextLocalEpisodeTitle;
    final label = previous ? '上一个' : '下一个';
    return VelaInteractiveIconButton(
      tooltip: title == null ? label : '$label（$title）',
      icon: previous ? Icons.skip_previous_rounded : Icons.skip_next_rounded,
      iconSize: 24,
      color: enabled ? Colors.white : Colors.white24,
      enabled: enabled,
      onTap: () {
        widget.onUserInteraction();
        unawaited(
          previous
              ? ctrl.playPreviousLocalEpisode()
              : ctrl.playNextLocalEpisode(),
        );
      },
    );
  }

  Widget _buildPopoverCard(VelaPlayerController ctrl) {
    if (_openPopover == _OsdPopover.volume) {
      return _VolumeCard(
        controller: ctrl,
        onInteraction: widget.onUserInteraction,
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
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
            _OsdPopover.quality => _QualitySlotPopover(
              controller: ctrl,
              onOpenEnhancementCenter: widget.onOpenEnhancementCenter == null
                  ? null
                  : () {
                      _setOpenPopover(_OsdPopover.none);
                      widget.onOpenEnhancementCenter!();
                    },
            ),
            _OsdPopover.tracksAndSpeed => _TracksAndSpeedPopover(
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
            _OsdPopover.volume ||
            _OsdPopover.none =>
              const SizedBox.shrink(),
          },
        ),
      ),
    );
  }

  static bool _hasEnhancementStatusWarning(EnhancementStatus status) =>
      status.isBypassed ||
      status.activation == EnhancementActivation.blocked ||
      status.activation == EnhancementActivation.notConfigured;

  static bool _hasEnhancementFallbackWarning(
    VelaPlayerController ctrl,
    EnhancementStatus status,
  ) =>
      _hasEnhancementStatusWarning(status) ||
      ctrl.qualityEngine.isFilterFailed;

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
    required this.chaptersListenable,
    required this.buffered,
    required this.buckets,
    required this.onSeek,
    required this.onScrubbingChanged,
    this.thumbnailService,
    required this.previewEnabled,
    this.mediaKey,
    this.osdVisible = true,
  });

  final Duration position;
  final Duration duration;
  final ValueListenable<List<MediaChapter>> chaptersListenable;
  final Duration buffered;
  final List<DanmakuDensityBucket> buckets;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<bool> onScrubbingChanged;
  final ThumbnailPreviewService? thumbnailService;
  final bool previewEnabled;
  final String? mediaKey;
  final bool osdVisible;

  @override
  State<_HeatmapSeekBar> createState() => _HeatmapSeekBarState();
}

class _HeatmapSeekBarState extends State<_HeatmapSeekBar> {
  double? _hoverFraction;
  double? _dragFraction;
  ui.Image? _previewImage;
  int? _previewBucketSeconds;
  int? _activeRequestBucket;
  int _requestGeneration = 0;
  bool _scrubRequestInFlight = false;
  double? _pendingScrubFraction;
  bool _disposed = false;

  @override
  void didUpdateWidget(covariant _HeatmapSeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaKey != widget.mediaKey ||
        oldWidget.thumbnailService != widget.thumbnailService) {
      oldWidget.thumbnailService?.cancelPending();
      _hoverFraction = null;
      _dragFraction = null;
      _clearPreview(cancelPending: true);
    } else if (oldWidget.osdVisible && !widget.osdVisible) {
      _hoverFraction = null;
      _dragFraction = null;
      _clearPreview(cancelPending: true);
    } else if (oldWidget.previewEnabled && !widget.previewEnabled) {
      _clearPreview(cancelPending: true);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _clearPreview(cancelPending: true);
    super.dispose();
  }

  void _clearPreview({bool cancelPending = true}) {
    _requestGeneration++;
    _activeRequestBucket = null;
    _scrubRequestInFlight = false;
    _pendingScrubFraction = null;
    if (cancelPending) {
      widget.thumbnailService?.cancelPending();
    }
    _previewBucketSeconds = null;
    _replacePreviewImage(null);
  }

  void _replacePreviewImage(ui.Image? next) {
    final prev = _previewImage;
    _previewImage = next;
    if (prev != null && !identical(prev, next)) {
      prev.dispose();
    }
  }

  int _quantizeBucket(
    Duration position,
    ThumbnailPreviewService service, {
    bool scrubbing = false,
  }) {
    final step = scrubbing && service is DefaultThumbnailPreviewService
        ? service.scrubBucketSeconds
        : (service is DefaultThumbnailPreviewService
            ? service.bucketSeconds
            : (widget.duration > Duration.zero &&
                    widget.duration < const Duration(minutes: 10)
                ? 1
                : 2));
    final safeStep = step < 1 ? 1 : step;
    final clampedSeconds = position.inSeconds < 0 ? 0 : position.inSeconds;
    return (clampedSeconds ~/ safeStep) * safeStep;
  }

  void _onHoverMoved(double fraction) {
    if (_dragFraction != null) return;
    setState(() {
      _hoverFraction = fraction;
    });
    final service = widget.thumbnailService;
    final totalMs = widget.duration.inMilliseconds;
    if (!widget.previewEnabled || service == null || totalMs <= 0) {
      return;
    }
    final hoverPos = Duration(milliseconds: (totalMs * fraction).round());
    final bucket = _quantizeBucket(hoverPos, service);
    if (_previewBucketSeconds == bucket && _previewImage != null) {
      return;
    }
    if (_activeRequestBucket == bucket) {
      return;
    }
    _activeRequestBucket = bucket;
    final gen = ++_requestGeneration;
    unawaited(_fetchAndDecodeThumbnail(service, hoverPos, gen, bucket: bucket));
  }

  void _onDragMoved(double fraction) {
    setState(() => _dragFraction = fraction);
    _pendingScrubFraction = fraction;
    if (!_scrubRequestInFlight) unawaited(_requestScrubPreview());
  }

  Future<void> _requestScrubPreview() async {
    final fraction = _pendingScrubFraction;
    final service = widget.thumbnailService;
    final totalMs = widget.duration.inMilliseconds;
    if (!widget.previewEnabled || fraction == null || service == null ||
        _dragFraction == null || totalMs <= 0) {
      return;
    }

    _pendingScrubFraction = null;
    final scrubPos = Duration(milliseconds: (totalMs * fraction).round());
    final bucket = _quantizeBucket(scrubPos, service, scrubbing: true);
    if (_previewBucketSeconds == bucket && _previewImage != null) {
      return;
    }
    _scrubRequestInFlight = true;
    final generation = ++_requestGeneration;
    _activeRequestBucket = bucket;
    try {
      await _fetchAndDecodeThumbnail(
        service,
        scrubPos,
        generation,
        bucket: bucket,
        scrubbing: true,
      );
    } finally {
      if (mounted && generation == _requestGeneration) {
        _scrubRequestInFlight = false;
      }
    }
    if (!mounted || generation != _requestGeneration) return;
    if (_pendingScrubFraction != null) unawaited(_requestScrubPreview());
  }

  Future<void> _fetchAndDecodeThumbnail(
    ThumbnailPreviewService service,
    Duration hoverPos,
    int gen, {
    required int bucket,
    bool scrubbing = false,
  }) async {
    ThumbnailPreviewResult? result;
    try {
      result = scrubbing && service is DefaultThumbnailPreviewService
          ? await service.requestScrubThumbnail(hoverPos)
          : await service.requestThumbnail(hoverPos);
    } catch (_) {
      result = null;
    } finally {
      if (!_disposed &&
          gen == _requestGeneration &&
          _activeRequestBucket == bucket) {
        _activeRequestBucket = null;
      }
    }
    if (_disposed ||
        !mounted ||
        gen != _requestGeneration ||
        (scrubbing
            ? _dragFraction == null
            : (_hoverFraction == null && _dragFraction == null))) {
      return;
    }
    if (result == null ||
        result.width <= 0 ||
        result.height <= 0 ||
        result.rgbaBytes.length < result.width * result.height * 4) {
      return;
    }
    if (_previewBucketSeconds == result.bucketSeconds && _previewImage != null) {
      return;
    }
    final completer = Completer<ui.Image?>();
    try {
      ui.decodeImageFromPixels(
        result.rgbaBytes,
        result.width,
        result.height,
        ui.PixelFormat.rgba8888,
        (ui.Image image) {
          if (!completer.isCompleted) {
            completer.complete(image);
          }
        },
      );
    } catch (_) {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    }
    final decoded = await completer.future;
    if (decoded == null) return;
    if (_disposed ||
        !mounted ||
        gen != _requestGeneration ||
        (scrubbing
            ? _dragFraction == null
            : (_hoverFraction == null && _dragFraction == null))) {
      decoded.dispose();
      return;
    }
    setState(() {
      _previewBucketSeconds = result!.bucketSeconds;
      _replacePreviewImage(decoded);
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<MediaChapter>>(
    valueListenable: widget.chaptersListenable,
    builder: (context, chapters, _) => _buildSeekBar(chapters),
  );

  Widget _buildSeekBar(List<MediaChapter> chapters) {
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
        final hoverFraction = _hoverFraction;
        final previewFraction = _dragFraction ?? hoverFraction;
        final previewPosition = previewFraction != null && totalMs > 0
            ? Duration(milliseconds: (totalMs * previewFraction).round())
            : null;
        final hoverLabel = previewPosition == null
            ? null
            : _PlaybackOsdOverlayState._fmt(previewPosition);
        final chapterTitle = previewPosition == null || chapters.isEmpty
            ? null
            : findActiveChapter(chapters, previewPosition)?.title.trim();
        final hasChapterTitle = chapterTitle != null && chapterTitle.isNotEmpty;
        final bubbleWidth = hasChapterTitle
            ? math.min(width, kSeekbarThumbnailPreviewSize.width)
            : 52.0;
        final previewImage = _previewImage;

        Widget caption(Text timestamp) {
          if (!hasChapterTitle) return timestamp;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              timestamp,
              Text(
                chapterTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 10.5),
              ),
            ],
          );
        }

        return MouseRegion(
          onHover: (event) {
            final f = (event.localPosition.dx / width).clamp(0.0, 1.0);
            _onHoverMoved(f);
          },
          onExit: (_) {
            setState(() {
              _hoverFraction = null;
              if (_dragFraction == null) _clearPreview(cancelPending: true);
            });
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (totalMs <= 0) return;
              final f = (details.localPosition.dx / width).clamp(0.0, 1.0);
              widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
            },
            onHorizontalDragStart: (details) {
              _scrubRequestInFlight = false;
              _pendingScrubFraction = null;
              widget.onScrubbingChanged(true);
              _onDragMoved((details.localPosition.dx / width).clamp(0.0, 1.0));
            },
            onHorizontalDragUpdate: (details) {
              _onDragMoved((details.localPosition.dx / width).clamp(0.0, 1.0));
            },
            onHorizontalDragEnd: (_) {
              final f = _dragFraction;
              setState(() {
                _dragFraction = null;
                _clearPreview(cancelPending: true);
              });
              widget.onScrubbingChanged(false);
              if (f != null && totalMs > 0) {
                widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
              }
            },
            onHorizontalDragCancel: () {
              setState(() {
                _dragFraction = null;
                _clearPreview(cancelPending: true);
              });
              widget.onScrubbingChanged(false);
            },
            child: SizedBox(
              key: const ValueKey('osd-seekbar'),
              height: 30,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _SeekBarPainter(
                        progress: activeFraction,
                        buffered: bufferedFraction,
                        hoverFraction: hoverFraction,
                        buckets: widget.buckets,
                        duration: widget.duration,
                        chapters: chapters,
                      ),
                      size: Size(width, 30),
                    ),
                  ),
                  if (hoverLabel != null && previewImage != null)
                    Positioned(
                      left: (previewFraction! * width -
                              kSeekbarThumbnailPreviewSize.width / 2)
                          .clamp(
                            0.0,
                            (width - kSeekbarThumbnailPreviewSize.width).clamp(
                              0.0,
                              double.infinity,
                            ),
                          ),
                      top: -(kSeekbarThumbnailPreviewSize.height + 2),
                      child: IgnorePointer(
                        child: Container(
                          key: const ValueKey<String>(
                            'seekbar-thumbnail-preview-card',
                          ),
                          width: kSeekbarThumbnailPreviewSize.width,
                          height: kSeekbarThumbnailPreviewSize.height,
                          decoration: BoxDecoration(
                            color: const Color(0xFF0E1016),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: const Color(0x40FFFFFF),
                              width: 1,
                            ),
                            boxShadow: const <BoxShadow>[
                              BoxShadow(
                                color: Color(0x88000000),
                                blurRadius: 16,
                                offset: Offset(0, 6),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                RawImage(
                                  image: previewImage,
                                  fit: BoxFit.cover,
                                ),
                                Align(
                                  alignment: Alignment.bottomCenter,
                                  child: Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: const BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          Color(0x00000000),
                                          Color(0xCC000000),
                                        ],
                                      ),
                                    ),
                                    child: caption(Text(
                                      hoverLabel,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        fontFeatures: <ui.FontFeature>[
                                          ui.FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    )),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    )
                  else if (hoverLabel != null)
                    Positioned(
                      left: (previewFraction! * width - bubbleWidth / 2)
                          .clamp(0.0, math.max(0.0, width - bubbleWidth)),
                      top: hasChapterTitle ? -36 : -22,
                      child: IgnorePointer(
                        child: Container(
                          width: hasChapterTitle ? bubbleWidth : null,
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
                          child: caption(Text(
                            hoverLabel,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: <ui.FontFeature>[
                                ui.FontFeature.tabularFigures(),
                              ],
                            ),
                          )),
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
    required this.duration,
    required this.chapters,
  });

  final double progress;
  final double buffered;
  final double? hoverFraction;
  final List<DanmakuDensityBucket> buckets;
  final Duration duration;
  final List<MediaChapter> chapters;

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

    if (chapters.isNotEmpty && duration > Duration.zero && size.width >= 1) {
      final paint = Paint()
        ..color = Colors.white70
        ..strokeWidth = 1;
      for (final chapter in chapters) {
        if (chapter.start <= Duration.zero || chapter.start >= duration) {
          continue;
        }
        final fraction = chapter.start.inMicroseconds / duration.inMicroseconds;
        final x = (size.width * fraction).clamp(0.5, size.width - 0.5);
        canvas.drawLine(
          Offset(x, railY - halfTrack),
          Offset(x, railY + halfTrack),
          paint,
        );
      }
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
        oldDelegate.buckets != buckets ||
        oldDelegate.chapters != chapters ||
        (chapters.isNotEmpty && oldDelegate.duration != duration);
  }
}

class _DanmakuSendCapsule extends StatelessWidget {
  const _DanmakuSendCapsule({
    required this.focusNode,
    required this.textController,
    required this.styleActive,
    required this.onOpenStyle,
    required this.onSubmit,
  });

  final FocusNode focusNode;
  final TextEditingController textController;
  final bool styleActive;
  final VoidCallback onOpenStyle;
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
            tooltip: '弹幕样式',
            icon: Icons.format_color_text,
            iconSize: 16,
            active: styleActive,
            padding: const EdgeInsets.all(8),
            onTap: onOpenStyle,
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
                hintText: '发条弹幕一起吐槽吧…',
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
  const _QualitySlotPopover({
    required this.controller,
    this.onOpenEnhancementCenter,
  });

  final VelaPlayerController controller;
  final VoidCallback? onOpenEnhancementCenter;

  @override
  Widget build(BuildContext context) {
    final rec = controller.recommendation;
    return ValueListenableBuilder<EnhancementStatus>(
      valueListenable: controller.enhancementStatus,
      builder: (context, status, _) {
        final statusWarning =
            _PlaybackOsdOverlayState._hasEnhancementStatusWarning(status);
        final hasFallbackWarning =
            _PlaybackOsdOverlayState._hasEnhancementFallbackWarning(
          controller,
          status,
        );
        final bannerColor = statusWarning
            ? enhancementActivationColor(status.activation)
            : const Color(0xFFFFB74D);
        final bannerIcon = statusWarning
            ? enhancementActivationIcon(status.activation)
            : Icons.warning_amber_rounded;
        final bannerHeadline =
            statusWarning ? status.headline : '画质增强滤镜失效，已回退原画';
        final bannerDetail = statusWarning
            ? status.detail
            : '检测到 @aji 滤镜异常，请重建滤镜链或检查运行时配置。';

        return Column(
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
            if (hasFallbackWarning) ...<Widget>[
              const SizedBox(height: 8),
              Container(
                key: const ValueKey<String>('quality-popover-status-banner'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: bannerColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: bannerColor.withValues(alpha: 0.42),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        bannerIcon,
                        size: 14,
                        color: bannerColor,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            bannerHeadline,
                            style: TextStyle(
                              color: bannerColor,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (bannerDetail.isNotEmpty &&
                              bannerDetail != bannerHeadline) ...<Widget>[
                            const SizedBox(height: 2),
                            Text(
                              bannerDetail,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 10.5,
                                height: 1.3,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 10),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (final slot in controller.qualitySlots)
                      _buildSlotTile(slot),
                    if (rec != null) ...<Widget>[
                      const Divider(color: Colors.white12, height: 14),
                      Text(
                        'Auto-Tuner 建议：${qualitySlotLabelForIndex(rec.recommendedSlot, controller.qualitySlots)} · ${rec.reason}',
                        style: const TextStyle(
                          color: Colors.white60,
                          fontSize: 11,
                        ),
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
              ),
            ),
            if (onOpenEnhancementCenter != null) ...<Widget>[
              const Divider(color: Colors.white12, height: 14),
              InkWell(
                key: const ValueKey<String>(
                  'quality-open-enhancement-center',
                ),
                borderRadius: BorderRadius.circular(8),
                onTap: onOpenEnhancementCenter,
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.auto_awesome_rounded,
                        size: 15,
                        color: Color(0xFF00AEEC),
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '画质增强中控',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 17,
                        color: Colors.white54,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildSlotTile(QualitySlotSpec slot) {
    final active = slot.slotIndex == controller.activeSlot;
    final primaryLabel = qualitySlotPrimaryLabel(slot);
    final subtitle = qualitySlotModelSubtitle(slot);
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: controller.busy
            ? null
            : () => unawaited(controller.switchQualitySlot(slot.slotIndex)),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: active ? const Color(0x28FB7299) : const Color(0x14FFFFFF),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active ? const Color(0xAAFB7299) : Colors.transparent,
            ),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                active ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 15,
                color: active ? const Color(0xFFFB7299) : Colors.white54,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      primaryLabel,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle,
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
    );
  }
}

class _TracksAndSpeedPopover extends StatefulWidget {
  const _TracksAndSpeedPopover({
    required this.controller,
    this.onOpenSettings,
  });

  final VelaPlayerController controller;

  /// Opens the settings drawer so the user can unlock speed with enhancement.
  final VoidCallback? onOpenSettings;

  @override
  State<_TracksAndSpeedPopover> createState() => _TracksAndSpeedPopoverState();
}

class _TracksAndSpeedPopoverState extends State<_TracksAndSpeedPopover> {
  static const List<double> _speeds = <double>[
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    2.0,
  ];

  /// mpv's live `sid`, read once when the menu opens (M4.2 read-only API).
  ///
  /// mpv auto-selects a subtitle track at load, but the frozen `TrackInfo`
  /// snapshot can still carry `isSelected: false` for every track, so the menu
  /// used to open with no check mark at all. `sid` is the authoritative source;
  /// [null] means "not resolved yet / 'auto'" and the UI falls back to the
  /// [TrackInfo.isSelected] snapshot.
  String? _engineSid;
  bool _sidResolved = false;

  VelaPlayerController get _controller => widget.controller;

  VoidCallback? get _onOpenSettings => widget.onOpenSettings;

  @override
  void initState() {
    super.initState();
    unawaited(_syncSubtitleSelection());
  }

  Future<void> _syncSubtitleSelection() async {
    final raw = await _controller.readSubtitleSelection();
    if (!mounted || raw == null) return;
    // The round-trip may outlive the selection it was meant to describe: a
    // quick episode switch or a click on a subtitle tile records a fresher
    // optimistic value while this read was in flight. Re-checking
    // [_sidResolved] after the await keeps that stale sid from clobbering the
    // newer pick (first real resolve still wins when nothing raced it).
    if (_sidResolved) return;
    setState(() {
      _engineSid = raw.trim().toLowerCase();
      _sidResolved = true;
    });
  }

  /// Normalized `sid`, or [null] when the engine value is unusable.
  String? get _resolvedSid {
    if (!_sidResolved) return null;
    final sid = _engineSid;
    if (sid == null || sid == 'auto') return null;
    return sid;
  }

  /// `sid` 'no' / '0' / empty means no subtitle track is active.
  bool _isSubtitleOff(List<TrackInfo> subTracks) {
    final sid = _resolvedSid;
    if (sid == null) return subTracks.every((t) => !t.isSelected);
    return sid.isEmpty || sid == 'no' || sid == '0';
  }

  bool _isSubtitleTrackSelected(TrackInfo track) {
    final sid = _resolvedSid;
    if (sid == null) return track.isSelected;
    return track.id.trim().toLowerCase() == sid;
  }

  /// Optimistic local echo so one click visibly moves the check mark even
  /// before the backend round-trips. `null` drops back to track state (used for
  /// external `uri:` subtitles, which no listed track id can match).
  void _rememberSubtitleSelection(String? sid) {
    setState(() {
      _engineSid = sid?.trim().toLowerCase();
      _sidResolved = sid != null;
    });
  }

  void _selectSubtitle(String trackId) {
    _rememberSubtitleSelection(trackId);
    unawaited(_controller.selectTrack(TrackType.subtitle, trackId));
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final state = controller.playbackState;
    final speedLocked = controller.speedLocked;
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
                  label: speedLocked && speed > 1.0
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text('${speed}x'),
                            const SizedBox(width: 3),
                            const Icon(
                              Icons.lock_rounded,
                              size: 11,
                              color: Colors.white38,
                            ),
                          ],
                        )
                      : Text('${speed}x'),
                  selected: (state.rate - speed).abs() < 0.02,
                  selectedColor: const Color(0xFF00AEEC),
                  onSelected: (_) {
                    if (speedLocked && speed > 1.0) {
                      // Locked speeds route to the settings drawer instead of
                      // silently clamping behind the user's back.
                      _onOpenSettings?.call();
                      return;
                    }
                    unawaited(controller.setRate(speed));
                  },
                ),
            ],
          ),
          if (speedLocked) ...<Widget>[
            const SizedBox(height: 6),
            Row(
              children: <Widget>[
                const Icon(Icons.lock_rounded, size: 12, color: Colors.white38),
                const SizedBox(width: 4),
                const Expanded(
                  child: Text(
                    '增强模式下倍速锁定 1.0x',
                    style: TextStyle(color: Colors.white38, fontSize: 10.5),
                  ),
                ),
                if (_onOpenSettings != null)
                  TextButton(
                    onPressed: _onOpenSettings,
                    child: const Text('去设置', style: TextStyle(fontSize: 10.5)),
                  ),
              ],
            ),
          ],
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
                    // The native picker outlives the card: the popover may
                    // already be gone (Escape / outside click) when it
                    // returns, and writing state then would throw.
                    if (!mounted) return;
                    // No listed track id can match the injected `uri:` track, so
                    // drop back to the backend snapshot instead of faking a sid.
                    _rememberSubtitleSelection(null);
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
            key: const ValueKey<String>('osd-subtitle-off'),
            title: '关闭字幕',
            selected: _isSubtitleOff(subTracks),
            onTap: () => _selectSubtitle('no'),
          ),
          for (final t in subTracks)
            _TrackOptionTile(
              key: ValueKey<String>('osd-subtitle-track-${t.id}'),
              title: _trackLabel(t),
              selected: _isSubtitleTrackSelected(t),
              onTap: () => _selectSubtitle(t.id),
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
    super.key,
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
  const _DanmakuSettingsPopover({
    required this.controller,
    this.onClosePopover,
  });

  final VelaPlayerController controller;
  final VoidCallback? onClosePopover;

  @override
  State<_DanmakuSettingsPopover> createState() =>
      _DanmakuSettingsPopoverState();
}

class _DanmakuSettingsPopoverState extends State<_DanmakuSettingsPopover> {
  late final TextEditingController _blockedCtrl = TextEditingController(
    text: widget.controller.danmakuFilterConfig.blockedKeywords.join(', '),
  );
  bool _showAdvanced = false;

  static const Map<String, String> _fontOptions = <String, String>{
    '黑体': 'Microsoft YaHei',
    '宋体': 'SimSun',
    '楷体': 'KaiTi',
    '仿宋': 'FangSong',
  };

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

  Widget _fontPresets() {
    Widget chip(String label, double value) {
      final active = (_ctrl.danmakuFontScale - value).abs() < 0.01;
      return Expanded(
        child: GestureDetector(
          onTap: () => _ctrl.setDanmakuFontScale(value),
          child: Container(
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active ? const Color(0xFFFB7299) : const Color(0xFF2A2C33),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: active ? Colors.white : Colors.white70,
                fontSize: 11.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: <Widget>[
          chip('小', 0.75),
          const SizedBox(width: 6),
          chip('标准', 1.0),
          const SizedBox(width: 6),
          chip('大', 1.5),
        ],
      ),
    );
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
                fontFeatures: const <ui.FontFeature>[
                  ui.FontFeature.tabularFigures(),
                ],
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

  /// Three-way dedup aggressiveness for the pipeline's exact / near-duplicate /
  /// cross-source layers. Tapping routes through
  /// [VelaPlayerController.setDanmakuDedupStrength] so the legacy
  /// `deduplicate` flag and `dedupStrength` stay consistent.
  void _setDedupStrength(DanmakuDedupStrength strength) {
    if (_ctrl.danmakuDedupStrength == strength) return;
    unawaited(_ctrl.setDanmakuDedupStrength(strength));
  }

  Widget _dedupStrengthPresets() {
    final active = _ctrl.danmakuDedupStrength;
    Widget chip(String label, DanmakuDedupStrength value) {
      final isActive = active == value;
      return Expanded(
        child: GestureDetector(
          key: ValueKey<String>('danmaku-dedup-${value.name}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _setDedupStrength(value),
          child: Container(
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: isActive
                  ? const Color(0xFFFB7299)
                  : const Color(0xFF2A2C33),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: isActive ? Colors.white : Colors.white70,
                fontSize: 11.5,
                fontWeight: isActive ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      key: const ValueKey<String>('danmaku-dedup-strength'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Row(
          children: <Widget>[
            Text(
              '去重强度',
              style: TextStyle(color: Colors.white70, fontSize: 11.5),
            ),
            Spacer(),
            Text(
              '精确 · 近重复 · 跨源合并',
              style: TextStyle(color: Colors.white38, fontSize: 10.5),
            ),
          ],
        ),
        const SizedBox(height: 5),
        Row(
          children: <Widget>[
            chip('关闭', DanmakuDedupStrength.off),
            const SizedBox(width: 6),
            chip('标准', DanmakuDedupStrength.standard),
            const SizedBox(width: 6),
            chip('强力', DanmakuDedupStrength.aggressive),
          ],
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
    return ListenableBuilder(
      listenable: _ctrl.danmakuSettingsChanges,
      builder: (context, _) {
        return SingleChildScrollView(
          child: _showAdvanced ? _buildAdvancedPage() : _buildMainPage(),
        );
      },
    );
  }

  Widget _buildMainPage() {
    final filter = _ctrl.danmakuFilterConfig;
    return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text(
            '弹幕样式与过滤',
            style: TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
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
              _DanmakuFilterChip(
                icon: Icons.auto_awesome_outlined,
                label: '高级',
                active: filter.showAdvanced,
                onTap: () => _toggleFilter(
                  (config) =>
                      config.copyWith(showAdvanced: !config.showAdvanced),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _dedupStrengthPresets(),
          const SizedBox(height: 2),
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
          _fontPresets(),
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
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => setState(() => _showAdvanced = true),
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '高级设置',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: Colors.white38,
                  ),
                ],
              ),
            ),
          ),
        ],
    );
  }

  Widget _buildAdvancedPage() {
    final stroke = _ctrl.danmakuStrokeStyle;
    final fontValue = _fontOptions.containsValue(_ctrl.danmakuFontFamily)
        ? _ctrl.danmakuFontFamily
        : _fontOptions.values.first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            SizedBox(
              width: 24,
              height: 24,
              child: IconButton(
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                icon: const Icon(
                  Icons.chevron_left_rounded,
                  size: 20,
                  color: Colors.white,
                ),
                onPressed: () => setState(() => _showAdvanced = false),
              ),
            ),
            const SizedBox(width: 2),
            const Text(
              '更多弹幕设置',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const Divider(color: Colors.white12, height: 14),
        const Text(
          '弹幕字体',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            Expanded(
              child: Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF0D0F14),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0x22FFFFFF)),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: fontValue,
                    dropdownColor: const Color(0xFF14161D),
                    borderRadius: BorderRadius.circular(8),
                    icon: const Icon(
                      Icons.arrow_drop_down_rounded,
                      color: Colors.white54,
                      size: 18,
                    ),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                    ),
                    items: _fontOptions.entries
                        .map(
                          (entry) => DropdownMenuItem<String>(
                            value: entry.value,
                            child: Text(
                              entry.key,
                              style: TextStyle(fontFamily: entry.value),
                            ),
                          ),
                        )
                        .toList(growable: false),
                    onChanged: (value) {
                      if (value == null) return;
                      _ctrl.setDanmakuFontFamily(value);
                      setState(() {});
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Checkbox(
              value: _ctrl.danmakuBold,
              activeColor: const Color(0xFFFB7299),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (value) {
                _ctrl.setDanmakuBold(value ?? true);
                setState(() {});
              },
            ),
            const Text(
              '粗体',
              style: TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const Text(
          '描边类型',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _strokeChoice('重墨', DanmakuStrokeStyle.heavy, stroke),
            const SizedBox(width: 6),
            _strokeChoice('描边', DanmakuStrokeStyle.outline, stroke),
            const SizedBox(width: 6),
            _strokeChoice('45°投影', DanmakuStrokeStyle.shadow45, stroke),
            const SizedBox(width: 6),
            _strokeChoice('无', DanmakuStrokeStyle.none, stroke),
          ],
        ),
        const SizedBox(height: 16),
        OutlinedButton(
          onPressed: () {
            _ctrl.resetDanmakuStyleDefaults();
            setState(() {});
          },
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white70,
            side: const BorderSide(color: Color(0x33FFFFFF)),
            minimumSize: const Size.fromHeight(34),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
          child: const Text('恢复默认设置', style: TextStyle(fontSize: 12)),
        ),
        const Divider(color: Colors.white12, height: 20),
        const Text(
          '弹幕源配置',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 4),
        Row(
          children: <Widget>[
            TextButton(
              onPressed: () {
                widget.onClosePopover?.call();
                _ctrl.openManualDanmakuSearch();
              },
              child: const Text('搜索绑定', style: TextStyle(fontSize: 11.5)),
            ),
            TextButton(
              onPressed: () => unawaited(_importLocalDanmaku()),
              child:
                  const Text('导入 XML/JSON', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
        if (_ctrl.danmakuSources.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 4),
            child: Text(
              '暂无已挂载弹幕（发送或拖拽 .xml/.json 即可叠加）',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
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
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                          ),
                        ),
                        Text(
                          '${source.commentCount} 条 · 偏移 ${(source.offset.inMilliseconds / 1000).toStringAsFixed(1)}s',
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.remove,
                      size: 14,
                      color: Colors.white70,
                    ),
                    onPressed: () => unawaited(
                      _ctrl.adjustSourceOffset(
                        source.sourceId,
                        const Duration(milliseconds: -500),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.add,
                      size: 14,
                      color: Colors.white70,
                    ),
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
    );
  }

  Future<void> _importLocalDanmaku() async {
    final picked = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: '弹幕文件', extensions: <String>['xml', 'json']),
      ],
    );
    if (picked == null) return;
    final pipeline = _ctrl.danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.attachLocalDanmakuFile(picked.path);
    }
  }

  Widget _strokeChoice(
    String label,
    DanmakuStrokeStyle style,
    DanmakuStrokeStyle current,
  ) {
    final active = current == style;
    return Expanded(
      child: GestureDetector(
        onTap: () {
          _ctrl.setDanmakuStrokeStyle(style);
          setState(() {});
        },
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFFFB7299) : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

/// Bilibili-style outbound danmaku style card: font size, mode and color.
class _SendStylePopover extends StatefulWidget {
  const _SendStylePopover({
    required this.fontSize,
    required this.mode,
    required this.colorArgb,
    required this.onFontSize,
    required this.onMode,
    required this.onColor,
  });

  final double fontSize;
  final DanmakuMode mode;
  final int colorArgb;
  final ValueChanged<double> onFontSize;
  final ValueChanged<DanmakuMode> onMode;
  final ValueChanged<int> onColor;

  @override
  State<_SendStylePopover> createState() => _SendStylePopoverState();
}

class _SendStylePopoverState extends State<_SendStylePopover> {
  late final TextEditingController _hexCtrl =
      TextEditingController(text: _hex(widget.colorArgb));
  final FocusNode _hexFocus = FocusNode();

  static const List<int> _palette = <int>[
    0xFFFF5D5D,
    0xFFFF9F43,
    0xFFFFD93D,
    0xFFFFF066,
    0xFFB8E986,
    0xFF7ED321,
    0xFF50E3C2,
    0xFF00AEEC,
    0xFF4A90E2,
    0xFF9013FE,
    0xFFFF69B4,
    0xFFFB7299,
    0xFFFFFFFF,
    0xFFBFBFBF,
    0xFF7F7F7F,
    0xFF000000,
  ];

  static String _hex(int argb) =>
      '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  void didUpdateWidget(covariant _SendStylePopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.colorArgb != oldWidget.colorArgb && !_hexFocus.hasFocus) {
      _hexCtrl.text = _hex(widget.colorArgb);
    }
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    _hexFocus.dispose();
    super.dispose();
  }

  void _applyHex() {
    var raw = _hexCtrl.text.trim();
    if (raw.startsWith('#')) raw = raw.substring(1);
    final value = raw.length == 6 ? int.tryParse(raw, radix: 16) : null;
    if (value == null) {
      _hexCtrl.text = _hex(widget.colorArgb);
      return;
    }
    widget.onColor(0xFF000000 | value);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const Text(
          '字号',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _segment('小', widget.fontSize <= 20, () => widget.onFontSize(18)),
            const SizedBox(width: 8),
            _segment('标准', widget.fontSize > 20, () => widget.onFontSize(25)),
          ],
        ),
        const SizedBox(height: 14),
        const Text(
          '模式',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            _modeTile('滚动', Icons.swap_horiz_rounded, DanmakuMode.scrollRtl),
            const SizedBox(width: 8),
            _modeTile(
              '顶部',
              Icons.vertical_align_top_rounded,
              DanmakuMode.topFixed,
            ),
            const SizedBox(width: 8),
            _modeTile(
              '底部',
              Icons.vertical_align_bottom_rounded,
              DanmakuMode.bottomFixed,
            ),
          ],
        ),
        const SizedBox(height: 14),
        const Text(
          '颜色',
          style: TextStyle(color: Colors.white70, fontSize: 12),
        ),
        const SizedBox(height: 6),
        Row(
          children: <Widget>[
            SizedBox(
              width: 110,
              height: 32,
              child: Focus(
                onKeyEvent: (node, event) => event is KeyDownEvent
                    ? KeyEventResult.handled
                    : KeyEventResult.ignored,
                child: TextField(
                focusNode: _hexFocus,
                controller: _hexCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 12),
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _applyHex(),
                onTapOutside: (_) => _applyHex(),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF0D0F14),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 9,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: const BorderSide(color: Color(0xFF00AEEC)),
                  ),
                ),
              ),
              ),
            ),
            const SizedBox(width: 10),
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: Color(widget.colorArgb),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: const Color(0x4DFFFFFF)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: _palette.map(_swatch).toList(growable: false),
        ),
      ],
    );
  }

  Widget _segment(String label, bool active, VoidCallback onTap) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? const Color(0xFFFB7299) : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _modeTile(String label, IconData icon, DanmakuMode mode) {
    final active = widget.mode == mode;
    return Expanded(
      child: GestureDetector(
        onTap: () => widget.onMode(mode),
        child: Container(
          height: 52,
          decoration: BoxDecoration(
            color: active ? const Color(0xFFFB7299) : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                icon,
                size: 18,
                color: active ? Colors.white : Colors.white60,
              ),
              const SizedBox(height: 2),
              Text(
                label,
                style: TextStyle(
                  color: active ? Colors.white : Colors.white70,
                  fontSize: 11,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _swatch(int argb) {
    final selected = (argb & 0xFFFFFF) == (widget.colorArgb & 0xFFFFFF);
    return GestureDetector(
      onTap: () {
        _hexCtrl.text = _hex(argb);
        widget.onColor(0xFF000000 | argb);
      },
      child: Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: Color(argb),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected ? Colors.white : const Color(0x33FFFFFF),
            width: selected ? 2 : 1,
          ),
        ),
      ),
    );
  }
}

class _VolumeControl extends StatelessWidget {
  const _VolumeControl({
    required this.controller,
    required this.onInteraction,
    required this.onHoverChanged,
  });

  final VelaPlayerController controller;
  final VoidCallback onInteraction;
  final ValueChanged<bool> onHoverChanged;

  @override
  Widget build(BuildContext context) {
    final state = controller.playbackState;
    return SizedBox(
      width: 40,
      height: 40,
      child: VelaInteractiveIconButton(
        icon: state.isMuted || state.volume <= 0.1
            ? Icons.volume_off_rounded
            : (state.volume < 50
                ? Icons.volume_down_rounded
                : Icons.volume_up_rounded),
        onHoverChanged: onHoverChanged,
        onTap: () {
          onInteraction();
          unawaited(controller.toggleMute());
        },
      ),
    );
  }
}

/// Bilibili-style volume card: a narrow vertical slider with the numeric
/// level on top, shown while the speaker is hovered.
class _VolumeCard extends StatelessWidget {
  const _VolumeCard({
    required this.controller,
    required this.onInteraction,
  });

  final VelaPlayerController controller;
  final VoidCallback onInteraction;

  @override
  Widget build(BuildContext context) {
    final state = controller.playbackState;
    return Container(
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
              fontFeatures: <ui.FontFeature>[
                ui.FontFeature.tabularFigures(),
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
                    overlayShape: SliderComponentShape.noOverlay,
                    activeTrackColor: const Color(0xFF00AEEC),
                    inactiveTrackColor: const Color(0x33FFFFFF),
                    thumbColor: const Color(0xFF00AEEC),
                  ),
                  child: Slider(
                    value: state.isMuted ? 0.0 : state.volume.clamp(0.0, 100.0),
                    max: 100.0,
                    onChanged: (v) {
                      onInteraction();
                      if (state.isMuted && v > 0) {
                        unawaited(controller.toggleMute());
                      }
                      unawaited(controller.setVolume(v));
                    },
                  ),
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
    this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        width: 56,
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: active ? const Color(0x2EFB7299) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? const Color(0xAAFB7299) : const Color(0x18FFFFFF),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 16,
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
  }
}

class _OsdIconButton extends StatelessWidget {
  const _OsdIconButton({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 24,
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
    super.key,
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
