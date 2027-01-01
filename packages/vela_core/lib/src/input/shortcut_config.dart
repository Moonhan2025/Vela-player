import 'package:meta/meta.dart';

/// USB HID usage for the Escape key, reserved regardless of modifiers.
const int kEscUsbHidUsage = 0x00070029;
const Set<int> kProtectedShortcutUsages = <int>{kEscUsbHidUsage};

enum MouseWheelAction {
  volume('volume', '调节音量'),
  seek('seek', '快进 / 快退'),
  none('none', '无操作');

  const MouseWheelAction(this.storageKey, this.displayLabel);
  final String storageKey;
  final String displayLabel;

  static MouseWheelAction fromStorage(Object? raw) {
    for (final action in values) {
      if (action.storageKey == raw) return action;
    }
    return volume;
  }
}

enum MouseDoubleClickAction {
  toggleFullscreen('toggle_fullscreen', '切换全屏'),
  togglePlayPause('toggle_play_pause', '播放 / 暂停'),
  none('none', '无操作');

  const MouseDoubleClickAction(this.storageKey, this.displayLabel);
  final String storageKey;
  final String displayLabel;

  static MouseDoubleClickAction fromStorage(Object? raw) {
    for (final action in values) {
      if (action.storageKey == raw) return action;
    }
    return toggleFullscreen;
  }
}

enum ShortcutCategory {
  playback('播放控制'),
  quality('画质与对比'),
  tracksAndChapters('轨道与章节'),
  danmakuAndView('弹幕与视图');

  const ShortcutCategory(this.displayLabel);
  final String displayLabel;
}

enum ShortcutAction {
  togglePlayPause('toggle_play_pause', '播放 / 暂停', ShortcutCategory.playback),
  seekBackward('seek_backward', '快退', ShortcutCategory.playback),
  seekForward('seek_forward', '快进', ShortcutCategory.playback),
  volumeUp('volume_up', '提高音量', ShortcutCategory.playback),
  volumeDown('volume_down', '降低音量', ShortcutCategory.playback),
  toggleMute('toggle_mute', '切换静音', ShortcutCategory.playback),
  speedUp('speed_up', '提高播放速度', ShortcutCategory.playback),
  speedDown('speed_down', '降低播放速度', ShortcutCategory.playback),
  speedReset('speed_reset', '重置播放速度', ShortcutCategory.playback),
  frameStepForward('frame_step_forward', '前进一帧', ShortcutCategory.playback),
  frameStepBackward('frame_step_backward', '后退一帧', ShortcutCategory.playback),
  cycleQualitySlot('cycle_quality_slot', '循环切换画质', ShortcutCategory.quality),
  emergencyPassthrough(
    'emergency_passthrough',
    '切换至原画（S0）',
    ShortcutCategory.quality,
    qualitySlotIndex: 0,
  ),
  holdCompareOriginal(
    'hold_compare_original',
    '按住对比原画',
    ShortcutCategory.quality,
  ),
  switchQualitySlot1(
    'switch_quality_slot1',
    '切换至画质槽 S1',
    ShortcutCategory.quality,
    qualitySlotIndex: 1,
  ),
  switchQualitySlot2(
    'switch_quality_slot2',
    '切换至画质槽 S2',
    ShortcutCategory.quality,
    qualitySlotIndex: 2,
  ),
  switchQualitySlot3(
    'switch_quality_slot3',
    '切换至画质槽 S3',
    ShortcutCategory.quality,
    qualitySlotIndex: 3,
  ),
  switchQualitySlot4(
    'switch_quality_slot4',
    '切换至画质槽 S4',
    ShortcutCategory.quality,
    qualitySlotIndex: 4,
  ),
  switchQualitySlot5(
    'switch_quality_slot5',
    '切换至画质槽 S5',
    ShortcutCategory.quality,
    qualitySlotIndex: 5,
  ),
  switchQualitySlot6(
    'switch_quality_slot6',
    '切换至画质槽 S6',
    ShortcutCategory.quality,
    qualitySlotIndex: 6,
  ),
  switchQualitySlot7(
    'switch_quality_slot7',
    '切换至画质槽 S7',
    ShortcutCategory.quality,
    qualitySlotIndex: 7,
  ),
  switchQualitySlot8(
    'switch_quality_slot8',
    '切换至画质槽 S8',
    ShortcutCategory.quality,
    qualitySlotIndex: 8,
  ),
  switchQualitySlot9(
    'switch_quality_slot9',
    '切换至画质槽 S9',
    ShortcutCategory.quality,
    qualitySlotIndex: 9,
  ),
  cycleAudioTrack(
    'cycle_audio_track',
    '切换音轨',
    ShortcutCategory.tracksAndChapters,
  ),
  cycleSubtitleTrack(
    'cycle_subtitle_track',
    '切换字幕',
    ShortcutCategory.tracksAndChapters,
  ),
  previousChapter(
    'previous_chapter',
    '上一章节',
    ShortcutCategory.tracksAndChapters,
  ),
  nextChapter('next_chapter', '下一章节', ShortcutCategory.tracksAndChapters),
  skipChapterSegment(
    'skip_chapter_segment',
    '跳过片头 / 片尾',
    ShortcutCategory.tracksAndChapters,
  ),
  takeScreenshot('take_screenshot', '截图', ShortcutCategory.tracksAndChapters),
  subDelayDecrease(
    'sub_delay_decrease',
    '减少字幕延迟',
    ShortcutCategory.tracksAndChapters,
  ),
  subDelayIncrease(
    'sub_delay_increase',
    '增加字幕延迟',
    ShortcutCategory.tracksAndChapters,
  ),
  audioDelayDecrease(
    'audio_delay_decrease',
    '减少音频延迟',
    ShortcutCategory.tracksAndChapters,
  ),
  audioDelayIncrease(
    'audio_delay_increase',
    '增加音频延迟',
    ShortcutCategory.tracksAndChapters,
  ),
  toggleFullscreen(
    'toggle_fullscreen',
    '切换全屏',
    ShortcutCategory.danmakuAndView,
  ),
  toggleStats('toggle_stats', '切换播放统计', ShortcutCategory.danmakuAndView),
  statsPagePrev('stats_page_prev', '统计上一页', ShortcutCategory.danmakuAndView),
  statsPageNext('stats_page_next', '统计下一页', ShortcutCategory.danmakuAndView),
  toggleDanmaku('toggle_danmaku', '切换弹幕显示', ShortcutCategory.danmakuAndView),
  jumpToNextDanmakuBurst(
    'jump_to_next_danmaku_burst',
    '跳至下一高能波峰',
    ShortcutCategory.danmakuAndView,
  ),
  openDanmakuSearch(
    'open_danmaku_search',
    '打开弹幕搜索',
    ShortcutCategory.danmakuAndView,
  ),
  openDiagnostics('open_diagnostics', '打开诊断', ShortcutCategory.danmakuAndView),
  openCommandPalette(
    'open_command_palette',
    '打开快捷命令面板',
    ShortcutCategory.danmakuAndView,
  );

  const ShortcutAction(
    this.storageKey,
    this.displayLabel,
    this.category, {
    this.qualitySlotIndex,
  });

  final String storageKey;
  final String displayLabel;
  final ShortcutCategory category;
  final int? qualitySlotIndex;

  bool get isHoldAction => this == holdCompareOriginal;

  static ShortcutAction? fromStorage(Object? raw) {
    for (final action in values) {
      if (action.storageKey == raw) return action;
    }
    return null;
  }
}

@immutable
final class ShortcutChord {
  const ShortcutChord({
    required this.usbHidUsage,
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
    this.meta = false,
  });

  final int usbHidUsage;
  final bool ctrl;
  final bool alt;
  final bool shift;
  final bool meta;

  bool get isProtected => kProtectedShortcutUsages.contains(usbHidUsage);

  String get displayLabel => <String>[
    if (ctrl) 'Ctrl',
    if (alt) 'Alt',
    if (shift) 'Shift',
    if (meta) 'Meta',
    _physicalKeyLabel(usbHidUsage),
  ].join('+');

  Map<String, Object?> toJson() => <String, Object?>{
    'usbHidUsage': usbHidUsage,
    'ctrl': ctrl,
    'alt': alt,
    'shift': shift,
    'meta': meta,
  };

  static ShortcutChord? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final usage = raw['usbHidUsage'];
    if (usage is! int || !_isValidUsage(usage)) return null;
    for (final key in const ['ctrl', 'alt', 'shift', 'meta']) {
      if (raw.containsKey(key) && raw[key] is! bool) return null;
    }
    final chord = ShortcutChord(
      usbHidUsage: usage,
      ctrl: raw['ctrl'] == true,
      alt: raw['alt'] == true,
      shift: raw['shift'] == true,
      meta: raw['meta'] == true,
    );
    return chord.isProtected ? null : chord;
  }

  static bool _isValidUsage(int usage) => usage > 0 && usage <= 0xFFFFFFFF;

  @override
  bool operator ==(Object other) =>
      other is ShortcutChord &&
      usbHidUsage == other.usbHidUsage &&
      ctrl == other.ctrl &&
      alt == other.alt &&
      shift == other.shift &&
      meta == other.meta;

  @override
  int get hashCode => Object.hash(usbHidUsage, ctrl, alt, shift, meta);
}

String _physicalKeyLabel(int usage) {
  if (usage >= 0x00070004 && usage <= 0x0007001D) {
    return String.fromCharCode(0x41 + usage - 0x00070004);
  }
  if (usage >= 0x0007001E && usage <= 0x00070026) {
    return '${usage - 0x0007001D}';
  }
  if (usage >= 0x0007003A && usage <= 0x00070045) {
    return 'F${usage - 0x00070039}';
  }
  if (usage >= 0x00070068 && usage <= 0x00070073) {
    return 'F${usage - 0x0007005B}';
  }
  return switch (usage) {
    0x00070027 => '0',
    0x00070028 => 'Enter',
    kEscUsbHidUsage => 'Esc',
    0x0007002A => 'Backspace',
    0x0007002B => 'Tab',
    0x0007002C => 'Space',
    0x0007002D => '-',
    0x0007002E => '=',
    0x0007002F => '[',
    0x00070030 => ']',
    0x00070031 => r'\',
    0x00070033 => ';',
    0x00070034 => "'",
    0x00070035 => '`',
    0x00070036 => ',',
    0x00070037 => '.',
    0x00070038 => '/',
    0x00070049 => 'Insert',
    0x0007004A => 'Home',
    0x0007004B => 'PageUp',
    0x0007004C => 'Delete',
    0x0007004D => 'End',
    0x0007004E => 'PageDown',
    0x0007004F => 'ArrowRight',
    0x00070050 => 'ArrowLeft',
    0x00070051 => 'ArrowDown',
    0x00070052 => 'ArrowUp',
    _ => '0x${usage.toRadixString(16).toUpperCase().padLeft(8, '0')}',
  };
}

@immutable
final class ShortcutBinding {
  const ShortcutBinding({this.primary, this.secondary});

  static const ShortcutBinding unbound = ShortcutBinding();

  final ShortcutChord? primary;
  final ShortcutChord? secondary;

  bool matches(ShortcutChord chord) => primary == chord || secondary == chord;

  ShortcutBinding clearChord(ShortcutChord chord) => ShortcutBinding(
    primary: primary == chord ? null : primary,
    secondary: secondary == chord ? null : secondary,
  );

  ShortcutBinding withSlot(bool isSecondary, ShortcutChord? chord) =>
      ShortcutBinding(
        primary: isSecondary ? primary : chord,
        secondary: isSecondary ? chord : secondary,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'primary': primary?.toJson(),
    'secondary': secondary?.toJson(),
  };

  factory ShortcutBinding.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return unbound;
    return ShortcutBinding(
      primary: ShortcutChord.fromJson(raw['primary']),
      secondary: ShortcutChord.fromJson(raw['secondary']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ShortcutBinding &&
      primary == other.primary &&
      secondary == other.secondary;

  @override
  int get hashCode => Object.hash(primary, secondary);
}

@immutable
final class ShortcutConflictClearance {
  const ShortcutConflictClearance({
    required this.action,
    required this.wasSecondary,
    required this.clearedChord,
  });

  final ShortcutAction action;
  final bool wasSecondary;
  final ShortcutChord clearedChord;
}

@immutable
final class ShortcutRebindResult {
  const ShortcutRebindResult({
    required this.config,
    required this.accepted,
    this.rejectedReason,
    this.clearedConflicts = const <ShortcutConflictClearance>[],
  });

  final ShortcutConfig config;
  final bool accepted;
  final String? rejectedReason;
  final List<ShortcutConflictClearance> clearedConflicts;
}

@immutable
final class ShortcutConfig {
  /// Pass immutable bindings when constructing a config directly.
  const ShortcutConfig({
    required this.bindings,
    this.mouseWheelAction = MouseWheelAction.volume,
    this.mouseDoubleClickAction = MouseDoubleClickAction.toggleFullscreen,
  });

  static const int currentSchemaVersion = 1;
  static final ShortcutConfig defaults = _buildDefaultShortcutConfig();

  final Map<ShortcutAction, ShortcutBinding> bindings;
  final MouseWheelAction mouseWheelAction;
  final MouseDoubleClickAction mouseDoubleClickAction;

  ShortcutBinding bindingFor(ShortcutAction action) =>
      bindings[action] ?? ShortcutBinding.unbound;

  ShortcutAction? matchAction(
    ShortcutChord chord, {
    bool Function(ShortcutAction action)? filter,
  }) {
    if (chord.isProtected) return null;
    for (final action in ShortcutAction.values) {
      if (bindingFor(action).matches(chord) && (filter?.call(action) ?? true)) {
        return action;
      }
    }
    return null;
  }

  ShortcutRebindResult rebind({
    required ShortcutAction action,
    required bool isSecondary,
    required ShortcutChord? chord,
  }) {
    if (chord != null &&
        (chord.isProtected || !ShortcutChord._isValidUsage(chord.usbHidUsage))) {
      return ShortcutRebindResult(
        config: this,
        accepted: false,
        rejectedReason: chord.isProtected ? 'Esc 为保留按键' : '无效的按键',
      );
    }

    final next = Map<ShortcutAction, ShortcutBinding>.of(bindings);
    final cleared = <ShortcutConflictClearance>[];
    if (chord != null) {
      for (final candidate in ShortcutAction.values) {
        final binding = bindingFor(candidate);
        for (final (wasSecondary, existing) in [
          (false, binding.primary),
          (true, binding.secondary),
        ]) {
          if (existing != chord ||
              (candidate == action && wasSecondary == isSecondary)) {
            continue;
          }
          next[candidate] = next[candidate]!.withSlot(wasSecondary, null);
          cleared.add(ShortcutConflictClearance(
            action: candidate,
            wasSecondary: wasSecondary,
            clearedChord: chord,
          ));
        }
      }
    }
    next[action] = (next[action] ?? ShortcutBinding.unbound)
        .withSlot(isSecondary, chord);
    return ShortcutRebindResult(
      config: copyWith(bindings: next),
      accepted: true,
      clearedConflicts: List<ShortcutConflictClearance>.unmodifiable(cleared),
    );
  }

  ShortcutConfig resetAction(ShortcutAction action) {
    final binding = defaults.bindingFor(action);
    final primaryReset = rebind(
      action: action,
      isSecondary: false,
      chord: binding.primary,
    );
    return primaryReset.config.rebind(
      action: action,
      isSecondary: true,
      chord: binding.secondary,
    ).config;
  }

  ShortcutConfig resetAll() => defaults;

  ShortcutConfig copyWith({
    Map<ShortcutAction, ShortcutBinding>? bindings,
    MouseWheelAction? mouseWheelAction,
    MouseDoubleClickAction? mouseDoubleClickAction,
  }) {
    return ShortcutConfig(
      bindings: Map<ShortcutAction, ShortcutBinding>.unmodifiable(
        bindings ?? this.bindings,
      ),
      mouseWheelAction: mouseWheelAction ?? this.mouseWheelAction,
      mouseDoubleClickAction:
          mouseDoubleClickAction ?? this.mouseDoubleClickAction,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'bindings': <String, Object?>{
      for (final entry in bindings.entries)
        entry.key.storageKey: entry.value.toJson(),
    },
    'mouseWheelAction': mouseWheelAction.storageKey,
    'mouseDoubleClickAction': mouseDoubleClickAction.storageKey,
  };

  factory ShortcutConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    final rawBindings = raw['bindings'];
    final storedBindings = rawBindings is Map<Object?, Object?>
        ? rawBindings
        : const <Object?, Object?>{};
    final seen = <ShortcutChord>{};
    final bindings = <ShortcutAction, ShortcutBinding>{};

    ShortcutChord? unique(ShortcutChord? chord) =>
        chord != null && seen.add(chord) ? chord : null;

    ShortcutBinding uniqueBinding(ShortcutBinding binding) => ShortcutBinding(
      primary: unique(binding.primary),
      secondary: unique(binding.secondary),
    );

    // Stored slots take precedence over defaults introduced by an upgrade.
    for (final action in ShortcutAction.values) {
      if (!storedBindings.containsKey(action.storageKey)) continue;
      bindings[action] = uniqueBinding(
        ShortcutBinding.fromJson(storedBindings[action.storageKey]),
      );
    }

    return ShortcutConfig(
      bindings: Map<ShortcutAction, ShortcutBinding>.unmodifiable({
        for (final action in ShortcutAction.values)
          action: bindings[action] ?? uniqueBinding(defaults.bindingFor(action)),
      }),
      mouseWheelAction: MouseWheelAction.fromStorage(raw['mouseWheelAction']),
      mouseDoubleClickAction: MouseDoubleClickAction.fromStorage(
        raw['mouseDoubleClickAction'],
      ),
    );
  }
}

ShortcutConfig _buildDefaultShortcutConfig() => const ShortcutConfig(
  bindings: <ShortcutAction, ShortcutBinding>{
    ShortcutAction.togglePlayPause: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007002C),
      secondary: ShortcutChord(usbHidUsage: 0x0007000E),
    ),
    ShortcutAction.seekBackward: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070050),
    ),
    ShortcutAction.seekForward: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007004F),
    ),
    ShortcutAction.volumeUp: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070052),
    ),
    ShortcutAction.volumeDown: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070051),
    ),
    ShortcutAction.toggleMute: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070010),
    ),
    ShortcutAction.speedUp: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070030),
    ),
    ShortcutAction.speedDown: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007002F),
    ),
    ShortcutAction.speedReset: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007002A),
    ),
    ShortcutAction.frameStepForward: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070037),
    ),
    ShortcutAction.frameStepBackward: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070036),
    ),
    ShortcutAction.cycleQualitySlot: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070014),
    ),
    ShortcutAction.emergencyPassthrough: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001E),
      secondary: ShortcutChord(usbHidUsage: 0x00070027),
    ),
    ShortcutAction.holdCompareOriginal: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070035),
      secondary: ShortcutChord(usbHidUsage: 0x00070006),
    ),
    ShortcutAction.switchQualitySlot1: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001F),
    ),
    ShortcutAction.switchQualitySlot2: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070020),
    ),
    ShortcutAction.switchQualitySlot3: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070021),
    ),
    ShortcutAction.switchQualitySlot4: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070022),
    ),
    ShortcutAction.switchQualitySlot5: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070023),
    ),
    ShortcutAction.switchQualitySlot6: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070024),
    ),
    ShortcutAction.switchQualitySlot7: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070025),
    ),
    ShortcutAction.switchQualitySlot8: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070026),
    ),
    ShortcutAction.switchQualitySlot9: ShortcutBinding.unbound,
    ShortcutAction.cycleAudioTrack: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070004),
    ),
    ShortcutAction.cycleSubtitleTrack: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070016),
    ),
    ShortcutAction.previousChapter: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070050, alt: true),
    ),
    ShortcutAction.nextChapter: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007004F, alt: true),
    ),
    ShortcutAction.skipChapterSegment: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007000A),
    ),
    ShortcutAction.takeScreenshot: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070045),
      secondary: ShortcutChord(usbHidUsage: 0x00070016, shift: true),
    ),
    ShortcutAction.subDelayDecrease: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001D),
    ),
    ShortcutAction.subDelayIncrease: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001B),
    ),
    ShortcutAction.audioDelayDecrease: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001D, shift: true),
    ),
    ShortcutAction.audioDelayIncrease: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007001B, shift: true),
    ),
    ShortcutAction.toggleFullscreen: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070044),
      secondary: ShortcutChord(usbHidUsage: 0x00070009),
    ),
    ShortcutAction.toggleStats: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007000C),
      secondary: ShortcutChord(usbHidUsage: 0x00070017),
    ),
    ShortcutAction.statsPagePrev: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007004B),
    ),
    ShortcutAction.statsPageNext: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007004E),
    ),
    ShortcutAction.toggleDanmaku: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070007),
    ),
    ShortcutAction.jumpToNextDanmakuBurst: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070005),
    ),
    ShortcutAction.openDanmakuSearch: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070007, ctrl: true),
    ),
    ShortcutAction.openDiagnostics: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x00070007, ctrl: true, shift: true),
    ),
    ShortcutAction.openCommandPalette: ShortcutBinding(
      primary: ShortcutChord(usbHidUsage: 0x0007000E, ctrl: true),
    ),
  },
);
