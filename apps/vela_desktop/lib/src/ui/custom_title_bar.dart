import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/release_update_check.dart';
import '../app/vela_player_controller.dart';
import 'update_notice.dart';
import 'vela_micro_widgets.dart';

/// Bilibili-style frameless title bar: back arrow + episode title on the left,
/// compact action cluster (diagnostics, window controls) on the right.
class CustomTitleBar extends StatefulWidget {
  const CustomTitleBar({
    super.key,
    required this.controller,
    this.updateChecker,
  });

  final VelaPlayerController controller;

  /// Injectable for tests; defaults to the real GitHub release lookup.
  final ReleaseUpdateChecker? updateChecker;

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
    unawaited(_checkForUpdate());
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
      if (mounted) unawaited(showUpdateNoticeDialog(context, release));
    });
  }

  String _title() {
    final identity = widget.controller.currentIdentity;
    if (identity != null) {
      return '${identity.series.title}【第${identity.episodeIndex}集】';
    }
    return widget.controller.currentItem?.displayTitle ?? 'Vela';
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final release = _release;
    final compact = MediaQuery.sizeOf(context).width < 800;
    return Container(
      height: 48,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Color(0xB3000000),
            Color(0x59000000),
            Color(0x00000000),
          ],
          stops: <double>[0.0, 0.55, 1.0],
        ),
      ),
      child: Row(
        children: <Widget>[
          const SizedBox(width: 4),
          _TitleBarAction(
            tooltip: '返回主页',
            icon: Icons.arrow_back_ios_new_rounded,
            iconSize: 17,
            enabled: controller.mediaVisible,
            onTap: () => unawaited(controller.closeCurrentMedia()),
          ),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: (_) => unawaited(controller.beginWindowDrag()),
              onDoubleTap: () => unawaited(controller.toggleMaximizeWindow()),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _title(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (release != null)
            UpdateNoticeBadge(
              release: release,
              onTap: () => unawaited(showUpdateNoticeDialog(context, release)),
            ),
          if (!controller.windowState.isPip && !compact)
            _TitleBarAction(
              tooltip: controller.diagnosticsOpen ? '收起诊断面板' : '展开诊断面板',
              icon: Icons.analytics_outlined,
              active: controller.diagnosticsOpen,
              onTap: controller.toggleDiagnosticsDrawer,
            ),
          _TitleBarAction(
            tooltip: controller.windowState.isPip ? '退出画中画' : '画中画',
            icon: Icons.picture_in_picture_alt_rounded,
            active: controller.windowState.isPip,
            onTap: () => unawaited(controller.togglePictureInPicture()),
          ),
          if (!controller.windowState.isFullscreen) ...<Widget>[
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
            _TitleBarAction(
              tooltip: '关闭',
              icon: Icons.close,
              hoverColor: const Color(0xFFC42B1C),
              onTap: () => unawaited(controller.closeWindow()),
            ),
          ],
        ],
      ),
    );
  }
}

class _TitleBarAction extends StatefulWidget {
  const _TitleBarAction({
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.iconSize = 16,
    this.hoverColor = const Color(0x1AFFFFFF),
    this.active = false,
    this.enabled = true,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final double iconSize;
  final Color hoverColor;
  final bool active;
  final bool enabled;

  @override
  State<_TitleBarAction> createState() => _TitleBarActionState();
}

class _TitleBarActionState extends State<_TitleBarAction> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _recoilTimer;

  @override
  void dispose() {
    _recoilTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final targetScale = !widget.enabled
        ? 1.0
        : (_pressed ? 0.90 : (_hovered ? 1.10 : 1.0));
    return VelaTooltip(
      message: widget.tooltip,
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: widget.enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) {
          if (widget.enabled) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (!widget.enabled) return;
          setState(() {
            _hovered = false;
            _pressed = false;
          });
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown:
              widget.enabled ? (_) => setState(() => _pressed = true) : null,
          onTapCancel:
              widget.enabled ? () => setState(() => _pressed = false) : null,
          onTap: widget.enabled
              ? () {
                  _recoilTimer?.cancel();
                  setState(() => _pressed = true);
                  _recoilTimer = Timer(const Duration(milliseconds: 90), () {
                    if (mounted) setState(() => _pressed = false);
                  });
                  widget.onTap();
                }
              : null,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOutCubic,
            width: 46,
            height: 48,
            color: _hovered
                ? widget.hoverColor
                : (widget.active
                    ? const Color(0xFF1F2430)
                    : Colors.transparent),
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
                color: !widget.enabled
                    ? Colors.white24
                    : (widget.active
                        ? const Color(0xFF00AEEC)
                        : Colors.white70),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
