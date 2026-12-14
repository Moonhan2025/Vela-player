import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart'
    show ChapterSkipSuggestion, DisplayTitleSource, MediaDisplayInfo;

import '../app/release_update_check.dart';
import '../app/vela_player_controller.dart';
import 'appearance_tokens_ext.dart';
import 'update_notice.dart';
import 'vela_micro_widgets.dart';

/// Bilibili-style frameless title bar: back arrow + episode title on the left,
/// compact action cluster (PiP, window controls) on the right. Diagnostics
/// lives in the playback settings drawer, not in the title bar.
class CustomTitleBar extends StatefulWidget {
  const CustomTitleBar({
    super.key,
    required this.controller,
    this.updateChecker,
    this.onBlankTap,
    this.onBarHover,
    this.onOpenInAppUpdate,
  });

  static const double playbackScrimHeight = 72;

  final VelaPlayerController controller;

  /// Injectable for tests; defaults to the real GitHub release lookup.
  final ReleaseUpdateChecker? updateChecker;

  /// Invoked when the empty part of the title strip is clicked (not a button,
  /// not a drag, not a double-click). Used to dismiss an open OSD popover.
  final VoidCallback? onBlankTap;

  /// Invoked when the pointer hovers over the interactive 48 px title strip.
  final VoidCallback? onBarHover;
  final VoidCallback? onOpenInAppUpdate;

  @override
  State<CustomTitleBar> createState() => _CustomTitleBarState();
}

class _CustomTitleBarState extends State<CustomTitleBar> {
  ReleaseUpdateChecker? _ownedChecker;
  VelaReleaseInfo? _release;
  bool _noticeShown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_checkForUpdate());
      }
    });
  }

  @override
  void dispose() {
    _ownedChecker?.close();
    super.dispose();
  }

  /// Non-blocking: startup continues while the single HTTPS request runs.
  Future<void> _checkForUpdate() async {
    final checker =
        widget.updateChecker ?? (_ownedChecker = ReleaseUpdateChecker());
    final release = await checker.checkForUpdate();
    if (!mounted || release == null) return;
    setState(() => _release = release);
    if (_noticeShown || widget.controller.mediaVisible) return;
    _noticeShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showUpdateNotice(release);
    });
  }

  void _showUpdateNotice(VelaReleaseInfo release) {
    unawaited(showUpdateNoticeDialog(
      context,
      release,
      onOpenInAppUpdate: widget.onOpenInAppUpdate,
    ));
  }

  String _title() {
    final identity = widget.controller.currentIdentity;
    if (identity != null) {
      return '${identity.series.title}【第${identity.episodeIndex}集】';
    }
    return widget.controller.currentItem?.displayTitle ?? 'Vela';
  }

  /// Presentation-only lookup; never feeds back into playback identity.
  MediaDisplayInfo? _displayInfoFor(Map<String, MediaDisplayInfo> infos) {
    final controller = widget.controller;
    final item = controller.currentItem;
    final key = controller.currentIdentity?.episodeKey ??
        (item != null ? controller.displayIdentityKeyFor(item.locator) : null);
    if (key == null) return null;
    return infos[key];
  }

  static const double _barHeight = 48;

  static const LinearGradient _idleScrimGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[
      Color(0xB3000000),
      Color(0x59000000),
      Color(0x00000000),
    ],
    stops: <double>[0.0, 0.55, 1.0],
  );

  // The skirt below the interactive strip stays click-through.
  static const LinearGradient _playbackScrimGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[
      Color(0x8C000000),
      Color(0x4D000000),
      Color(0x1A000000),
      Color(0x00000000),
    ],
    stops: <double>[0.0, 0.50, 0.67, 1.0],
  );

  static const List<Shadow> _titleShadows = <Shadow>[
    Shadow(
      color: Color(0xCC000000),
      blurRadius: 4,
      offset: Offset(0, 1),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final release = _release;
    final playing = controller.mediaVisible;
    final fullscreen = controller.windowState.isFullscreen;
    return SizedBox(
      height: playing ? CustomTitleBar.playbackScrimHeight : _barHeight,
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey<String>('custom-title-bar-scrim'),
                decoration: BoxDecoration(
                  gradient: playing ? _playbackScrimGradient : _idleScrimGradient,
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.topCenter,
            child: MouseRegion(
              onHover: widget.onBarHover == null
                  ? null
                  : (_) => widget.onBarHover!(),
              child: SizedBox(
                height: _barHeight,
                child: Row(
                children: <Widget>[
                  if (playing)
                    _TitleBarAction(
                      tooltip: '返回主页',
                      icon: Icons.arrow_back_ios_new_rounded,
                      iconSize: 17,
                      hoverColor: const Color(0x14FFFFFF),
                      hoverRadius: VelaVisualTokensFlutterX.controlRadius,
                      onTap: () => unawaited(controller.closeCurrentMedia()),
                    ),
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onBlankTap,
                      onPanStart: (_) => unawaited(controller.beginWindowDrag()),
                      onDoubleTap: () => unawaited(controller.toggleMaximizeWindow()),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: playing ? 6 : 16,
                          right: 6,
                        ),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          // Only this title text node subscribes to the standalone
                          // displayInfoListenable; backfills/renames refresh it without
                          // rebuilding the bar layout or the stage tree.
                          child: ValueListenableBuilder<Map<String, MediaDisplayInfo>>(
                            valueListenable: controller.displayInfoListenable,
                            builder: (context, infos, _) {
                              if (!controller.mediaVisible) return const SizedBox.shrink();
                              final info = _displayInfoFor(infos);
                              // Filename fallback keeps the existing display title;
                              // only Bangumi/manual titles replace it.
                              final resolved = info != null &&
                                  info.source != DisplayTitleSource.filenameFallback;
                              final subtitle =
                                  info != null && info.hasDistinctSubtitle
                                      ? info.originalFileName
                                      : null;
                              return Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    resolved ? info.primaryTitle : _title(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w500,
                                      shadows: _titleShadows,
                                    ),
                                  ),
                                  if (subtitle != null)
                                    Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Color(0xB8FFFFFF),
                                        fontSize: 10,
                                        shadows: _titleShadows,
                                      ),
                                    ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (release != null)
                    UpdateNoticeBadge(
                      release: release,
                      onTap: () => _showUpdateNotice(release),
                    ),
                  ValueListenableBuilder<ChapterSkipSuggestion?>(
                    valueListenable: controller.skipSuggestionListenable,
                    builder: (context, suggestion, _) {
                      if (!controller.mediaVisible || suggestion == null) {
                        return const SizedBox.shrink();
                      }
                      final accent = Theme.of(context).colorScheme.primary;
                      return GestureDetector(
                        onSecondaryTap: controller.dismissCurrentSkipSuggestion,
                        child: TextButton.icon(
                          style: TextButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: const Color(0xB314161D),
                            overlayColor: accent,
                            side: const BorderSide(color: Colors.white24),
                            minimumSize: const Size(0, 28),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.standard,
                            shape: const RoundedRectangleBorder(
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            ),
                            textStyle: const TextStyle(fontSize: 12),
                            iconSize: 16,
                          ),
                          onPressed: () =>
                              unawaited(controller.skipCurrentChapterSegment()),
                          icon: const Icon(Icons.skip_next_rounded),
                          label: Text(suggestion.label),
                        ),
                      );
                    },
                  ),
                  if (playing) ...<Widget>[
                    _TitleBarAction(
                      key: const ValueKey<String>('titlebar-pip-action'),
                      tooltip: controller.windowState.isPip ? '退出画中画' : '画中画',
                      icon: Icons.picture_in_picture_alt_rounded,
                      active: controller.windowState.isPip,
                      onTap: () => unawaited(controller.togglePictureInPicture()),
                    ),
                    _TitleBarAction(
                      key: const ValueKey<String>('titlebar-screenshot-action'),
                      tooltip: '截图 (F12)',
                      icon: Icons.photo_camera_outlined,
                      onTap: () => unawaited(controller.captureScreenshot()),
                    ),
                  ],
                  if (!fullscreen) ...<Widget>[
                    _TitleBarAction(
                      tooltip: '最小化',
                      icon: Icons.remove,
                      onTap: () => unawaited(controller.minimizeWindow()),
                    ),
                    _TitleBarAction(
                      tooltip: controller.windowState.isMaximized ? '还原' : '最大化',
                      icon: controller.windowState.isMaximized
                          ? Icons.filter_none
                          : Icons.crop_square,
                      iconSize: 13,
                      onTap: () => unawaited(controller.toggleMaximizeWindow()),
                    ),
                  ] else if (!playing)
                    _TitleBarAction(
                      tooltip: '退出全屏 (F11)',
                      icon: Icons.fullscreen_exit_rounded,
                      onTap: () => unawaited(controller.toggleFullscreen()),
                    ),
                  if (!fullscreen || !playing)
                    _TitleBarAction(
                      tooltip: '关闭',
                      icon: Icons.close,
                      hoverColor: const Color(0xFFC42B1C),
                      onTap: () => unawaited(controller.closeWindow()),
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

class _TitleBarAction extends StatefulWidget {
  const _TitleBarAction({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 16,
    this.hoverColor = const Color(0x1AFFFFFF),
    this.hoverRadius = VelaVisualTokensFlutterX.controlRadius,
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color hoverColor;
  final BorderRadius hoverRadius;
  final bool active;

  @override
  State<_TitleBarAction> createState() => _TitleBarActionState();
}

class _TitleBarActionState extends State<_TitleBarAction> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _recoilTimer;

  @override
  void didUpdateWidget(covariant _TitleBarAction oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active && _hovered) {
      _hovered = false;
    }
  }

  @override
  void dispose() {
    _recoilTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final targetScale = _pressed ? 0.90 : (_hovered ? 1.10 : 1.0);
    return VelaTooltip(
      message: widget.tooltip,
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) {
          setState(() {
            _hovered = false;
            _pressed = false;
          });
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _pressed = true),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: () {
            _recoilTimer?.cancel();
            setState(() => _pressed = true);
            _recoilTimer = Timer(const Duration(milliseconds: 90), () {
              if (mounted) setState(() => _pressed = false);
            });
            widget.onTap();
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
            width: 46,
            height: 48,
            decoration: BoxDecoration(
              borderRadius: widget.hoverRadius,
              color: _hovered ? widget.hoverColor : Colors.transparent,
            ),
            alignment: Alignment.center,
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 1.0, end: targetScale),
              duration: Duration(milliseconds: _pressed ? 70 : 140),
              curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
              builder: (context, scale, child) {
                return Transform.scale(scale: scale, child: child);
              },
              child: Icon(
                widget.icon,
                size: widget.iconSize,
                color: widget.active
                    ? VelaAppearanceScope.of(context).accentColor
                    : Colors.white70,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
