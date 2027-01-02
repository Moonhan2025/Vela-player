import 'dart:async';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart'
    show
        MouseDoubleClickAction,
        MouseWheelAction,
        ShortcutAction,
        ShortcutChord;

import '../../config/index.dart' show ShortcutCoordinator;
import '../../app/playback_orchestrator/index.dart';
import '../custom_title_bar.dart';
import '../media_stats_overlay.dart';
import '../playback_osd_overlay.dart';

/// Dispatches shell keyboard shortcuts, S-01 Escape ladder, hold-to-boost /
/// hold-to-compare interactions, stage mouse wheel, and double-tap gestures.
final class ShellShortcutDispatcher {
  ShellShortcutDispatcher({
    required this.readController,
    required this.readShortcuts,
    required this.isTextInputFocused,
    required this.isDanmakuFocused,
    required this.isCommandPaletteOpen,
    required this.isControlCenterOpen,
    this.isSeriesDrawerOpen = _defaultFalse,
    required this.isQueueDrawerOpen,
    required this.isSearchDialogOpen,
    required this.isOsdPopoverOpen,
    this.isInlineDanmakuSelectionOpen,
    this.onCloseInlineDanmakuSelection,
    required this.statsOverlayMode,
    required this.statsOverlayKey,
    required this.onCloseCommandPalette,
    required this.onToggleCommandPalette,
    required this.onCloseControlCenter,
    this.onCloseSeriesDrawer,
    this.onEscapeStreamWorkspace,
    required this.onToggleDiagnosticsCenter,
    required this.onCloseOsdPopover,
    required this.onCloseEpisodeQueue,
    required this.onDismissTextInput,
    required this.onHideTextInputInControlCenter,
    required this.onBumpOsdVisibility,
    required this.onSpeedBoostChanged,
  });

  static bool _defaultFalse() => false;

  final VelaPlayerController Function() readController;
  final ShortcutCoordinator Function() readShortcuts;
  final bool Function() isTextInputFocused;
  final bool Function() isDanmakuFocused;
  final bool Function() isCommandPaletteOpen;
  final bool Function() isControlCenterOpen;
  final bool Function() isSeriesDrawerOpen;
  final bool Function() isQueueDrawerOpen;
  final bool Function() isSearchDialogOpen;
  final bool Function() isOsdPopoverOpen;
  final bool Function()? isInlineDanmakuSelectionOpen;
  final VoidCallback? onCloseInlineDanmakuSelection;
  final ValueNotifier<MediaStatsOverlayMode> statsOverlayMode;
  final GlobalKey<MediaStatsOverlayState> statsOverlayKey;
  final VoidCallback onCloseCommandPalette;
  final VoidCallback onToggleCommandPalette;
  final VoidCallback onCloseControlCenter;
  final VoidCallback? onCloseSeriesDrawer;
  final bool Function()? onEscapeStreamWorkspace;
  final VoidCallback onToggleDiagnosticsCenter;
  final VoidCallback onCloseOsdPopover;
  final VoidCallback onCloseEpisodeQueue;
  final VoidCallback onDismissTextInput;
  final VoidCallback onHideTextInputInControlCenter;
  final VoidCallback onBumpOsdVisibility;
  final VoidCallback onSpeedBoostChanged;

  bool _speedBoosting = false;
  double _preBoostRate = 1.0;
  double _boostRate = 2.0;
  PhysicalKeyboardKey? _seekForwardKey;
  Timer? _seekForwardHoldTimer;
  bool _pointerBoosting = false;
  PhysicalKeyboardKey? _compareKey;

  bool get isSpeedBoosting => _speedBoosting;
  double get boostRate => _boostRate;

  void startPointerBoost() {
    _pointerBoosting = true;
    _startSpeedBoost();
  }

  void releasePointerBoost() {
    _pointerBoosting = false;
    if (_seekForwardKey == null || _seekForwardHoldTimer != null) {
      _endSpeedBoost();
    }
  }

  void cancelHeldShortcuts() {
    _compareKey = null;
    readController().cancelHoldCompare();
    _pointerBoosting = false;
    _releaseSeekForwardHold(allowTap: false);
  }

  void dispose() {
    _seekForwardHoldTimer?.cancel();
    _seekForwardHoldTimer = null;
  }

  void _startSpeedBoost() {
    if (_speedBoosting) return;
    final ctrl = readController();
    // Speed lock engaged (enhancement active, not allowed): long-press
    // boost must not take effect at all.
    if (ctrl.speedLocked) return;
    _preBoostRate = ctrl.playbackState.rate;
    final preferred = ctrl.playbackPreferencesNotifier.value.holdBoostRate;
    _boostRate = _preBoostRate < preferred ? preferred : _preBoostRate;
    if (_boostRate != _preBoostRate) {
      unawaited(ctrl.setRate(_boostRate));
    }
    _speedBoosting = true;
    onSpeedBoostChanged();
  }

  void _endSpeedBoost() {
    if (!_speedBoosting) return;
    _speedBoosting = false;
    onSpeedBoostChanged();
    // controller.setRate clamps through the speed-lock gate, so a stale
    // `_preBoostRate > 1x` can never be poured back while locked.
    unawaited(readController().setRate(_preBoostRate));
  }

  void _beginSeekForwardHold(PhysicalKeyboardKey key) {
    if (_seekForwardKey != null) return;
    _seekForwardKey = key;
    _seekForwardHoldTimer = Timer(const Duration(milliseconds: 250), () {
      _seekForwardHoldTimer = null;
      _startSpeedBoost();
    });
  }

  void _releaseSeekForwardHold({required bool allowTap}) {
    final tapped = _seekForwardHoldTimer != null;
    _seekForwardHoldTimer?.cancel();
    _seekForwardHoldTimer = null;
    _seekForwardKey = null;
    if (!_pointerBoosting) _endSpeedBoost();
    if (allowTap && tapped) {
      unawaited(readController().seekBy(const Duration(seconds: 5)));
      onBumpOsdVisibility();
    }
  }

  static bool _matchesKey(
    KeyEvent event,
    LogicalKeyboardKey logical,
    PhysicalKeyboardKey physical,
  ) =>
      event.logicalKey == logical || event.physicalKey == physical;

  bool _playerControlFocused(FocusNode shell) {
    if (!shell.hasFocus || shell.hasPrimaryFocus || isSearchDialogOpen()) return false;
    final target = FocusManager.instance.primaryFocus?.context;
    return target?.findAncestorWidgetOfExactType<PlaybackOsdOverlay>() != null ||
        target?.findAncestorWidgetOfExactType<CustomTitleBar>() != null;
  }

  KeyEventResult _handleEscape(FocusNode shell, bool textInputFocused) {
    // S-01 Esc ladder gains a new top rung: an open command palette always
    // closes first and must never cascade into the centre / stats / fullscreen
    // rungs below it.
    if (isCommandPaletteOpen()) {
      onCloseCommandPalette();
      return KeyEventResult.handled;
    }
    if (isInlineDanmakuSelectionOpen?.call() ?? false) {
      onCloseInlineDanmakuSelection?.call();
      return KeyEventResult.handled;
    }
    final ctrl = readController();
    if (isControlCenterOpen()) {
      if (textInputFocused) {
        onHideTextInputInControlCenter();
      } else {
        onCloseControlCenter();
      }
    } else if (isSeriesDrawerOpen()) {
      onCloseSeriesDrawer?.call();
    } else if (onEscapeStreamWorkspace?.call() ?? false) {
      return KeyEventResult.handled;
    } else if (isOsdPopoverOpen()) {
      onCloseOsdPopover();
      if (textInputFocused && !isDanmakuFocused()) {
        onDismissTextInput();
      }
    } else if (isDanmakuFocused() || textInputFocused) {
      onDismissTextInput();
    } else if (isQueueDrawerOpen()) {
      onCloseEpisodeQueue();
    } else if (statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      statsOverlayMode.value = MediaStatsOverlayMode.hidden;
    } else if (ctrl.mediaVisible && _playerControlFocused(shell)) {
      shell.requestFocus();
    } else if (ctrl.windowState.isFullscreen) {
      unawaited(ctrl.toggleFullscreen());
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  KeyEventResult handleKeyEvent(FocusNode node, KeyEvent event) {
    final ctrl = readController();
    final shortcuts = readShortcuts();
    final key = event.physicalKey;
    final textInputFocused = isTextInputFocused();
    final danmakuFocused = isDanmakuFocused();
    final editing = danmakuFocused || textInputFocused;

    // The key that started a hold also ends it. Its modifiers or binding may
    // have changed while it was pressed.
    if (event is KeyUpEvent) {
      if (key == _compareKey) {
        _compareKey = null;
        if (event.synthesized) {
          ctrl.cancelHoldCompare();
        } else {
          ctrl.handleHoldCompareKeyUp();
        }
        return KeyEventResult.handled;
      }
      if (key == _seekForwardKey) {
        _releaseSeekForwardHold(
          allowTap: !event.synthesized &&
              !editing &&
              !isControlCenterOpen() &&
              !isQueueDrawerOpen() &&
              !isSearchDialogOpen() &&
              ctrl.mediaVisible,
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent || event.synthesized) {
      return KeyEventResult.ignored;
    }

    if (_matchesKey(
      event,
      LogicalKeyboardKey.escape,
      PhysicalKeyboardKey.escape,
    )) {
      return _handleEscape(node, textInputFocused);
    }
    // While the palette is open every other key belongs to its search field
    // and list — except a genuine Ctrl+K toggle-off. No playback shortcut may
    // leak through this rung.
    if (isCommandPaletteOpen()) {
      if (shortcuts.resolveKeyEvent(event) ==
          ShortcutAction.openCommandPalette) {
        onToggleCommandPalette();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (isSearchDialogOpen()) return KeyEventResult.ignored;

    final statsOpen = statsOverlayMode.value != MediaStatsOverlayMode.hidden;
    final action = shortcuts.resolveKeyEvent(
      event,
      filter: (action) => switch (action) {
        ShortcutAction.statsPagePrev || ShortcutAction.statsPageNext => statsOpen,
        _ => true,
      },
    );
    if (action == null) return KeyEventResult.ignored;
    // Preserve the shell fallback when the OSD capsule still has focus
    // underneath the control centre. Editable panes own their own input.
    final controlCenterOpen = isControlCenterOpen();
    final diagnosticsOverOsdInput = controlCenterOpen && danmakuFocused;
    if (editing && !diagnosticsOverOsdInput) return KeyEventResult.ignored;
    if (controlCenterOpen &&
        action != ShortcutAction.openDiagnostics &&
        action != ShortcutAction.openCommandPalette) {
      return KeyEventResult.ignored;
    }
    if (isSeriesDrawerOpen() &&
        action != ShortcutAction.openDiagnostics &&
        action != ShortcutAction.openCommandPalette) {
      return KeyEventResult.ignored;
    }
    if (!ctrl.mediaVisible &&
        action.qualitySlotIndex == null &&
        action != ShortcutAction.openDiagnostics &&
        action != ShortcutAction.toggleFullscreen &&
        action != ShortcutAction.openCommandPalette) {
      return KeyEventResult.ignored;
    }

    final queueDrawerOpen = isQueueDrawerOpen();
    switch (action) {
      case ShortcutAction.togglePlayPause:
        unawaited(ctrl.togglePlayPause());
        onBumpOsdVisibility();
      case ShortcutAction.seekBackward:
        unawaited(ctrl.seekBy(const Duration(seconds: -5)));
        onBumpOsdVisibility();
      case ShortcutAction.seekForward:
        if (!queueDrawerOpen) _beginSeekForwardHold(key);
        onBumpOsdVisibility();
      case ShortcutAction.volumeUp:
        unawaited(_adjustVolume(ctrl, 5));
        onBumpOsdVisibility();
      case ShortcutAction.volumeDown:
        unawaited(_adjustVolume(ctrl, -5));
        onBumpOsdVisibility();
      case ShortcutAction.toggleMute:
        unawaited(ctrl.toggleMute());
        onBumpOsdVisibility();
      case ShortcutAction.speedUp:
        unawaited(ctrl.stepSpeed(faster: true));
      case ShortcutAction.speedDown:
        unawaited(ctrl.stepSpeed(faster: false));
      case ShortcutAction.speedReset:
        unawaited(ctrl.resetSpeed());
      case ShortcutAction.frameStepForward:
        unawaited(ctrl.stepFrame(forward: true));
      case ShortcutAction.frameStepBackward:
        unawaited(ctrl.stepFrame(forward: false));
      case ShortcutAction.cycleQualitySlot:
        unawaited(ctrl.cycleQualitySlot());
      case ShortcutAction.holdCompareOriginal:
        if (_compareKey == null && !queueDrawerOpen) {
          _compareKey = key;
          ctrl.handleHoldCompareKeyDown();
        }
      case ShortcutAction.cycleAudioTrack:
        unawaited(ctrl.cycleAudioTrack());
      case ShortcutAction.cycleSubtitleTrack:
        unawaited(ctrl.cycleSubtitleTrack());
      case ShortcutAction.previousChapter:
        unawaited(ctrl.previousChapter());
      case ShortcutAction.nextChapter:
        unawaited(ctrl.nextChapter());
      case ShortcutAction.skipChapterSegment:
        unawaited(ctrl.skipCurrentChapterSegment());
      case ShortcutAction.takeScreenshot:
        unawaited(ctrl.captureScreenshot());
      case ShortcutAction.subDelayDecrease:
        unawaited(ctrl.adjustSubDelay(-0.1));
      case ShortcutAction.subDelayIncrease:
        unawaited(ctrl.adjustSubDelay(0.1));
      case ShortcutAction.audioDelayDecrease:
        unawaited(ctrl.adjustAudioDelay(-0.05));
      case ShortcutAction.audioDelayIncrease:
        unawaited(ctrl.adjustAudioDelay(0.05));
      case ShortcutAction.toggleStats:
        _toggleStats(key);
      case ShortcutAction.statsPagePrev:
        statsOverlayKey.currentState?.cyclePage(-1);
      case ShortcutAction.statsPageNext:
        statsOverlayKey.currentState?.cyclePage(1);
      case ShortcutAction.toggleDanmaku:
        ctrl.toggleDanmakuVisible();
        onBumpOsdVisibility();
      case ShortcutAction.jumpToNextDanmakuBurst:
        unawaited(ctrl.jumpToNextDanmakuBurst());
        onBumpOsdVisibility();
      case ShortcutAction.openDanmakuSearch:
        onCloseOsdPopover();
        ctrl.openManualDanmakuSearch();
      case ShortcutAction.toggleFullscreen:
        unawaited(ctrl.toggleFullscreen());
        onBumpOsdVisibility();
      case ShortcutAction.openDiagnostics:
        onToggleDiagnosticsCenter();
      case ShortcutAction.openCommandPalette:
        onToggleCommandPalette();
      case ShortcutAction.emergencyPassthrough:
      case ShortcutAction.switchQualitySlot1:
      case ShortcutAction.switchQualitySlot2:
      case ShortcutAction.switchQualitySlot3:
      case ShortcutAction.switchQualitySlot4:
      case ShortcutAction.switchQualitySlot5:
      case ShortcutAction.switchQualitySlot6:
      case ShortcutAction.switchQualitySlot7:
      case ShortcutAction.switchQualitySlot8:
      case ShortcutAction.switchQualitySlot9:
        unawaited(ctrl.switchQualitySlot(action.qualitySlotIndex!));
    }
    return KeyEventResult.handled;
  }

  void _toggleStats(PhysicalKeyboardKey key) {
    // The primary binding (I by default) toggles temporary stats. The
    // secondary binding (T by default) toggles pinned stats.
    final keyboard = HardwareKeyboard.instance;
    final chord = ShortcutChord(
      usbHidUsage: key.usbHidUsage,
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      meta: keyboard.isMetaPressed,
    );
    final binding = readShortcuts().config.bindingFor(
      ShortcutAction.toggleStats,
    );
    final mode = statsOverlayMode.value;
    if (binding.secondary == chord) {
      statsOverlayMode.value = mode == MediaStatsOverlayMode.pinned
          ? MediaStatsOverlayMode.hidden
          : MediaStatsOverlayMode.pinned;
    } else {
      statsOverlayMode.value = mode == MediaStatsOverlayMode.hidden
          ? MediaStatsOverlayMode.temporary
          : MediaStatsOverlayMode.hidden;
    }
  }

  Future<void> _adjustVolume(VelaPlayerController ctrl, double delta) async {
    try {
      await ctrl.audioCoordinator.adjustVolume(delta);
    } catch (_) {
      ctrl.pushToast('无法调整音量');
    }
  }

  void handlePointerSignal(PointerSignalEvent event) {
    final ctrl = readController();
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dy == 0 ||
        !ctrl.mediaVisible ||
        isControlCenterOpen() ||
        isCommandPaletteOpen() ||
        isSeriesDrawerOpen() ||
        isQueueDrawerOpen() ||
        isSearchDialogOpen() ||
        isOsdPopoverOpen() ||
        statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      return;
    }
    final action = readShortcuts().config.mouseWheelAction;
    if (action == MouseWheelAction.none) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final delta = event.scrollDelta.dy < 0 ? 5 : -5;
      switch (action) {
        case MouseWheelAction.volume:
          unawaited(_adjustVolume(ctrl, delta.toDouble()));
        case MouseWheelAction.seek:
          unawaited(ctrl.seekBy(Duration(seconds: delta)));
        case MouseWheelAction.none:
          return;
      }
      onBumpOsdVisibility();
    });
  }

  void handleDoubleTap() {
    final ctrl = readController();
    if (ctrl.windowState.isPip) {
      unawaited(ctrl.togglePictureInPicture());
    } else {
      switch (readShortcuts().config.mouseDoubleClickAction) {
        case MouseDoubleClickAction.toggleFullscreen:
          unawaited(ctrl.toggleFullscreen());
        case MouseDoubleClickAction.togglePlayPause:
          unawaited(ctrl.togglePlayPause());
        case MouseDoubleClickAction.none:
          return;
      }
    }
    onBumpOsdVisibility();
  }
}
