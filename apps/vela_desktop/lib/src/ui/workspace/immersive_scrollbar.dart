import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../appearance_tokens_ext.dart';
import 'workspace_transition.dart';

class ImmersiveScrollbar extends StatefulWidget {
  const ImmersiveScrollbar({
    super.key,
    required this.controller,
    required this.child,
  });
  final ScrollController controller;
  final Widget child;

  @override
  State<ImmersiveScrollbar> createState() => _ImmersiveScrollbarState();
}

class _ImmersiveScrollbarState extends State<ImmersiveScrollbar> {
  Timer? _quiet;

  bool _scroll(ScrollNotification event) {
    if (event.depth == 0 &&
        event.metrics.axis == Axis.vertical &&
        event is ScrollUpdateNotification) {
      final idle = _quiet == null;
      _quiet?.cancel();
      _quiet = Timer(const Duration(milliseconds: 350), () {
        setState(() => _quiet = null);
      });
      if (idle) setState(() {});
    }
    return false;
  }

  @override
  void dispose() {
    _quiet?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Touch platforms have no desktop caption controls or automatic track.
    if (Theme.of(context).platform
        case TargetPlatform.android ||
            TargetPlatform.iOS ||
            TargetPlatform.fuchsia) {
      return widget.child;
    }
    final ink = VelaAppearanceScope.of(context).textPrimaryColor;
    bool engaged(Set<WidgetState> states) =>
        states.contains(WidgetState.hovered) ||
        states.contains(WidgetState.dragged);
    final orig = MediaQuery.of(context);
    final behavior = ScrollConfiguration.of(context);
    return ScrollConfiguration(
      behavior: behavior.copyWith(scrollbars: false),
      child: MediaQuery(
        data: orig.copyWith(
          padding: orig.padding.copyWith(
            top: math.max(44.0, orig.padding.top),
            bottom: math.max(8.0, orig.padding.bottom),
          ),
        ),
        child: NotificationListener<ScrollNotification>(
          onNotification: _scroll,
          child: TweenAnimationBuilder<double>(
            duration: workspaceMotionDisabled(context)
                ? Duration.zero
                : const Duration(milliseconds: 120),
            tween: Tween(end: _quiet == null ? 3.0 : 5.0),
            child: Scrollbar(
              controller: widget.controller,
              thumbVisibility: false,
              interactive: true,
              notificationPredicate: (n) =>
                  n.depth == 0 && n.metrics.axis == Axis.vertical,
              child: MediaQuery(data: orig, child: widget.child),
            ),
            builder: (context, width, child) => ScrollbarTheme(
              data: ScrollbarThemeData(
                radius: const Radius.circular(12),
                crossAxisMargin: 3,
                minThumbLength: 28,
                thickness: WidgetStateProperty.resolveWith(
                  (states) => engaged(states) ? 7.0 : width,
                ),
                thumbColor: WidgetStateProperty.resolveWith(
                  (states) =>
                      ink.withValues(alpha: engaged(states) ? .53 : .33),
                ),
                trackVisibility: WidgetStateProperty.resolveWith(engaged),
                trackColor: WidgetStatePropertyAll(ink.withValues(alpha: .055)),
                trackBorderColor: WidgetStatePropertyAll(
                  ink.withValues(alpha: 0),
                ),
              ),
              child: child!,
            ),
          ),
        ),
      ),
    );
  }
}
