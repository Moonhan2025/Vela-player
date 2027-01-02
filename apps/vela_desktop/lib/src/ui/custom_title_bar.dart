import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart'
    show ChapterSkipSuggestion, DisplayTitleSource, MediaDisplayInfo;

import '../update/index.dart' show VelaReleaseInfo, ReleaseUpdateChecker;
import '../app/playback_orchestrator/index.dart';
import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';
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

  /// Optional lookup for standalone title bars.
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
  // The workspace shell owns the session check. Standalone title bars
  // may still receive an explicit checker, e.g. in component tests.
  VelaReleaseInfo? _release;

  @override
  void initState() {
    super.initState();
    final checker = widget.updateChecker;
    if (checker != null) {
      unawaited(
        checker.checkForUpdate().then((release) {
          if (mounted) setState(() => _release = release);
        }),
      );
    }
  }

  void _showUpdateNotice(VelaReleaseInfo release) {
    unawaited(
      showUpdateNoticeDialog(
        context,
        release,
        onOpenInAppUpdate: widget.onOpenInAppUpdate,
      ),
    );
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
    final key =
        controller.currentIdentity?.episodeKey ??
        (item != null ? controller.displayIdentityKeyFor(item.locator) : null);
    if (key == null) return null;
    return infos[key];
  }

  static const double _barHeight = 48;

  static const LinearGradient _idleScrimGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[Color(0xB3000000), Color(0x59000000), Color(0x00000000)],
    stops: <double>[0.0, 0.55, 1.0],
  );

  // Keep the 72 px click-through skirt transparent so video stays unobscured;
  // legibility on bright frames comes from localized drop shadows.
  static const LinearGradient _playbackScrimGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: <Color>[
      Color(0x00000000),
      Color(0x00000000),
    ],
    stops: <double>[0.0, 1.0],
  );

  static const List<Shadow> _titleShadows = <Shadow>[
    Shadow(color: Color(0xCC000000), blurRadius: 4, offset: Offset(0, 1)),
  ];

  @override
  Widget build(BuildContext context) {
    final playing = widget.controller.mediaVisible;
    return VelaDarkroomOverride(
      active: playing,
      child: Builder(builder: (context) => _buildBar(context, playing)),
    );
  }

  Widget _buildBar(BuildContext context, bool playing) {
    final controller = widget.controller;
    final release = _release;
    final tokens = VelaAppearanceScope.of(context);
    final foreground = playing
        ? tokens.playbackForeground
        : tokens.textPrimaryColor;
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
                  gradient: playing
                      ? _playbackScrimGradient
                      : tokens.isLight
                      ? null
                      : _idleScrimGradient,
                  color: !playing && tokens.isLight ? tokens.canvasColor : null,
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
                        tooltip: '退出播放',
                        icon: Icons.arrow_back_ios_new_rounded,
                        iconSize: 17,
                        iconShadows: _titleShadows,
                        hoverColor: foreground.withAlpha(20),
                        hoverRadius: VelaVisualTokensFlutterX.controlRadius,
                        onTap: () => unawaited(controller.closeCurrentMedia()),
                      ),
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onBlankTap,
                        onPanStart: (_) =>
                            unawaited(controller.beginWindowDrag()),
                        onDoubleTap: () =>
                            unawaited(controller.toggleMaximizeWindow()),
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
                            child:
                                ValueListenableBuilder<
                                  Map<String, MediaDisplayInfo>
                                >(
                                  valueListenable:
                                      controller.displayInfoListenable,
                                  builder: (context, infos, _) {
                                    if (!controller.mediaVisible) {
                                      return tokens.isLight
                                          ? Text(
                                              'Vela',
                                              style: TextStyle(
                                                color: tokens.textPrimaryColor,
                                              ),
                                            )
                                          : const SizedBox.shrink();
                                    }
                                    final info = _displayInfoFor(infos);
                                    // Filename fallback keeps the existing display title;
                                    // only Bangumi/manual titles replace it.
                                    final resolved =
                                        info != null &&
                                        info.source !=
                                            DisplayTitleSource.filenameFallback;
                                    final subtitle =
                                        info != null && info.hasDistinctSubtitle
                                        ? info.originalFileName
                                        : null;
                                    return Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Text(
                                          resolved
                                              ? info.primaryTitle
                                              : _title(),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: foreground,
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
                                            style: TextStyle(
                                              color: foreground.withAlpha(184),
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
                        return GestureDetector(
                          onSecondaryTap:
                              controller.dismissCurrentSkipSuggestion,
                          child: TextButton.icon(
                            style: TextButton.styleFrom(
                              foregroundColor: foreground,
                              backgroundColor: tokens.scrimColor.withAlpha(179),
                              overlayColor: tokens.accentColor,
                              side: BorderSide(
                                color: foreground.withAlpha(61),
                              ),
                              minimumSize: const Size(0, 28),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              visualDensity: VisualDensity.standard,
                              shape: const RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                              ),
                              textStyle: const TextStyle(fontSize: 12),
                              iconSize: 16,
                            ),
                            onPressed: () => unawaited(
                              controller.skipCurrentChapterSegment(),
                            ),
                            icon: const Icon(Icons.skip_next_rounded),
                            label: Text(suggestion.label),
                          ),
                        );
                      },
                    ),
                    if (playing) ...<Widget>[
                      _TitleBarAction(
                        key: const ValueKey<String>('titlebar-pip-action'),
                        foreground: foreground,
                        iconShadows: _titleShadows,
                        showTooltip: false,
                        tooltip: controller.windowState.isPip ? '退出画中画' : '画中画',
                        icon: Icons.picture_in_picture_alt_rounded,
                        active: controller.windowState.isPip,
                        onTap: () =>
                            unawaited(controller.togglePictureInPicture()),
                      ),
                      _TitleBarAction(
                        key: const ValueKey<String>(
                          'titlebar-screenshot-action',
                        ),
                        foreground: foreground,
                        iconShadows: _titleShadows,
                        showTooltip: false,
                        tooltip: '截图 (F12)',
                        icon: Icons.photo_camera_outlined,
                        onTap: () => unawaited(controller.captureScreenshot()),
                      ),
                    ],
                    if (!fullscreen) ...<Widget>[
                      _TitleBarAction(
                        foreground: foreground,
                        iconShadows: playing ? _titleShadows : null,
                        tooltip: '最小化',
                        icon: Icons.remove,
                        onTap: () => unawaited(controller.minimizeWindow()),
                      ),
                      _TitleBarAction(
                        foreground: foreground,
                        iconShadows: playing ? _titleShadows : null,
                        tooltip: controller.windowState.isMaximized
                            ? '还原'
                            : '最大化',
                        icon: controller.windowState.isMaximized
                            ? Icons.filter_none
                            : Icons.crop_square,
                        iconSize: 13,
                        onTap: () =>
                            unawaited(controller.toggleMaximizeWindow()),
                      ),
                    ] else if (!playing)
                      _TitleBarAction(
                        foreground: foreground,
                        tooltip: '退出全屏 (F11)',
                        icon: Icons.fullscreen_exit_rounded,
                        onTap: () => unawaited(controller.toggleFullscreen()),
                      ),
                    if (!fullscreen || !playing)
                      _TitleBarAction(
                        foreground: foreground,
                        iconShadows: playing ? _titleShadows : null,
                        tooltip: '关闭',
                        icon: Icons.close,
                        hoverColor: tokens.dangerColor,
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
    this.showTooltip = true,
    required this.icon,
    required this.onTap,
    this.foreground,
    this.iconShadows,
    this.iconSize = 16,
    this.hoverColor,
    this.hoverRadius = VelaVisualTokensFlutterX.controlRadius,
    this.active = false,
  });

  final String tooltip;
  final bool showTooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color? foreground;
  final List<Shadow>? iconShadows;
  final Color? hoverColor;
  final BorderRadius hoverRadius;
  final bool active;

  @override
  State<_TitleBarAction> createState() => _TitleBarActionState();
}

class _TitleBarActionState extends State<_TitleBarAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final policy = VelaMotionPolicy.of(context);
    final hover =
        widget.hoverColor ??
        (tokens.isLight
            ? tokens.controlHoverFillColor
            : tokens.playbackForeground.withAlpha(26));
    final caption = widget.foreground != null;
    final button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: policy.hoverDuration,
          width: 46,
          height: caption ? 32 : 48,
          decoration: BoxDecoration(
            borderRadius: widget.hoverRadius,
            color: _hovered ? hover : Colors.transparent,
          ),
          alignment: Alignment.center,
          child: VelaTactilePress(
            enableHoverLift: false,
            child: Icon(
              widget.icon,
              size: widget.iconSize,
              shadows: widget.iconShadows,
              color: widget.active
                  ? tokens.focusRingColor
                  : _hovered && hover == tokens.dangerColor
                  ? tokens.playbackForeground
                  : widget.foreground ?? (tokens.isLight ? tokens.iconPrimaryColor : tokens.playbackForeground),
            ),
          ),
        ),
      ),
    );
    final action = widget.showTooltip
        ? VelaTooltip(message: widget.tooltip, preferBelow: true, child: button)
        : Semantics(label: widget.tooltip, button: true, child: button);
    // Caption buttons touch the top edge. The rest of the playback strip
    // retains its 48 px hit region and click-through gradient below it.
    return caption
        ? Align(alignment: Alignment.topCenter, widthFactor: 1, child: action)
        : action;
  }
}
