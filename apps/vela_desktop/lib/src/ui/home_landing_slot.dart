import 'dart:io' show File;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import 'empty_stage_home.dart';

/// The home view mounted by the shell when no media is visible.
class HomeLandingSlot extends StatelessWidget {
  const HomeLandingSlot({
    super.key,
    required this.controller,
    required this.appearance,
    required this.thumbnails,
    required this.brandMarkKey,
    required this.hideBrandMark,
    required this.onOpenControlCenter,
    this.ambientTintArgb,
  });

  final VelaPlayerController controller;
  final ValueListenable<AppearancePreferences> appearance;
  final ValueListenable<Map<String, File>> thumbnails;
  final GlobalKey brandMarkKey;
  final bool hideBrandMark;
  final VoidCallback onOpenControlCenter;
  final ValueListenable<int?>? ambientTintArgb;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: appearance,
      builder: (context, appearance, _) => ValueListenableBuilder(
        valueListenable: thumbnails,
        builder: (context, thumbnails, _) => EmptyStageHome(
          controller: controller,
          thumbnails: thumbnails,
          backgroundTexture: appearance.backgroundTexture,
          appearancePreferences: appearance,
          ambientTintArgb: ambientTintArgb,
          brandMarkKey: brandMarkKey,
          hideBrandMark: hideBrandMark,
          onOpenControlCenter: onOpenControlCenter,
        ),
      ),
    );
  }
}
