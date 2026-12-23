import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

class ImmersiveScrollbar extends StatelessWidget {
  const ImmersiveScrollbar({
    super.key,
    required this.controller,
    required this.child,
  });
  final ScrollController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Touch platforms have no desktop caption controls or automatic track.
    if (Theme.of(context).platform
        case TargetPlatform.android ||
            TargetPlatform.iOS ||
            TargetPlatform.fuchsia) {
      return child;
    }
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
        child: Scrollbar(
          controller: controller,
          notificationPredicate: (n) =>
              n.depth == 0 && n.metrics.axis == Axis.vertical,
          child: MediaQuery(data: orig, child: child),
        ),
      ),
    );
  }
}
