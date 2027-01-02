import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  final defaults = ShortcutConfig.defaults;

  test('upgrades an old binding map and preserves an existing B assignment', () {
    const action = ShortcutAction.jumpToNextDanmakuBurst;
    const b = ShortcutChord(usbHidUsage: 0x00070005);
    final older = ShortcutConfig.fromJson({'bindings': <String, Object?>{}});
    expect(older.bindingFor(action).primary, b);

    const existing = ShortcutAction.togglePlayPause;
    final upgraded = ShortcutConfig.fromJson({
      'bindings': {existing.storageKey: const ShortcutBinding(primary: b).toJson()},
    });
    expect(upgraded.matchAction(b), existing);
    expect(upgraded.bindingFor(action).primary, isNull);
  });

  test('matches the complete P0 default table without conflicts', () {
    const labels = <ShortcutAction, (String?, String?)>{
      ShortcutAction.togglePlayPause: ('Space', null),
      ShortcutAction.seekBackward: ('ArrowLeft', null),
      ShortcutAction.seekForward: ('ArrowRight', null),
      ShortcutAction.volumeUp: ('ArrowUp', null),
      ShortcutAction.volumeDown: ('ArrowDown', null),
      ShortcutAction.toggleMute: ('M', null),
      ShortcutAction.speedUp: (']', null),
      ShortcutAction.speedDown: ('[', null),
      ShortcutAction.speedReset: ('Backspace', null),
      ShortcutAction.frameStepForward: ('.', null),
      ShortcutAction.frameStepBackward: (',', null),
      ShortcutAction.cycleQualitySlot: ('Q', null),
      ShortcutAction.emergencyPassthrough: ('1', '0'),
      ShortcutAction.holdCompareOriginal: ('\u0060', 'C'),
      ShortcutAction.switchQualitySlot1: ('2', null),
      ShortcutAction.switchQualitySlot2: ('3', null),
      ShortcutAction.switchQualitySlot3: ('4', null),
      ShortcutAction.switchQualitySlot4: ('5', null),
      ShortcutAction.switchQualitySlot5: ('6', null),
      ShortcutAction.switchQualitySlot6: ('7', null),
      ShortcutAction.switchQualitySlot7: ('8', null),
      ShortcutAction.switchQualitySlot8: ('9', null),
      ShortcutAction.switchQualitySlot9: (null, null),
      ShortcutAction.cycleAudioTrack: ('A', null),
      ShortcutAction.cycleSubtitleTrack: ('S', null),
      ShortcutAction.previousChapter: ('Alt+ArrowLeft', null),
      ShortcutAction.nextChapter: ('Alt+ArrowRight', null),
      ShortcutAction.skipChapterSegment: ('G', null),
      ShortcutAction.takeScreenshot: ('F12', 'Shift+S'),
      ShortcutAction.subDelayDecrease: ('Z', null),
      ShortcutAction.subDelayIncrease: ('X', null),
      ShortcutAction.audioDelayDecrease: ('Shift+Z', null),
      ShortcutAction.audioDelayIncrease: ('Shift+X', null),
      ShortcutAction.toggleFullscreen: ('F11', 'F'),
      ShortcutAction.toggleStats: ('I', 'T'),
      ShortcutAction.statsPagePrev: ('PageUp', null),
      ShortcutAction.statsPageNext: ('PageDown', null),
      ShortcutAction.toggleDanmaku: ('D', null),
      ShortcutAction.jumpToNextDanmakuBurst: ('B', null),
      ShortcutAction.openDanmakuSearch: ('Ctrl+D', null),
      ShortcutAction.openDiagnostics: ('Ctrl+Shift+D', null),
      ShortcutAction.openCommandPalette: ('Ctrl+K', null),
    };
    expect(defaults.bindings.keys, unorderedEquals(labels.keys));
    final seen = <ShortcutChord>{};
    for (final action in ShortcutAction.values) {
      final binding = defaults.bindingFor(action);
      expect(
        (binding.primary?.displayLabel, binding.secondary?.displayLabel),
        labels[action],
        reason: action.name,
      );
      for (final chord in [binding.primary, binding.secondary].nonNulls) {
        expect(chord.isProtected, isFalse);
        expect(seen.add(chord), isTrue);
        expect(defaults.matchAction(chord), action);
        expect(defaults.matchAction(chord, filter: (_) => false), isNull);
      }
      expect(ShortcutAction.fromStorage(action.storageKey), action);
      expect(action.displayLabel, isNotEmpty);
      expect(action.isHoldAction, action == ShortcutAction.holdCompareOriginal);
    }
    expect(
      ShortcutAction.values.map((action) => action.qualitySlotIndex).nonNulls,
      orderedEquals(List<int>.generate(10, (index) => index)),
    );
    expect(ShortcutConfig.currentSchemaVersion, 1);
  });

  test('Ctrl+K migration preserves a legacy secondary binding and round-trips', () {
    const chord = ShortcutChord(usbHidUsage: 0x0007000E, ctrl: true);
    const existing = ShortcutAction.toggleMute;
    const palette = ShortcutAction.openCommandPalette;
    final legacy = {
      'bindings': {
        existing.storageKey: const ShortcutBinding(secondary: chord).toJson(),
      },
    };
    final upgraded = ShortcutConfig.fromJson(legacy);
    expect(upgraded.matchAction(chord), existing);
    expect(upgraded.bindingFor(palette), ShortcutBinding.unbound);
    expect(ShortcutConfig.fromJson(upgraded.toJson()).matchAction(chord), existing);
    expect(ShortcutConfig.fromJson(<String, Object?>{}).matchAction(chord), palette);
  });

  test('compares physical usage and all modifier flags by value', () {
    const chord = ShortcutChord(
      usbHidUsage: 0x00070007,
      ctrl: true,
      alt: true,
      shift: true,
      meta: true,
    );
    final restored = ShortcutChord.fromJson(chord.toJson());
    expect(restored, chord);
    expect(restored.hashCode, chord.hashCode);
    expect(chord.displayLabel, 'Ctrl+Alt+Shift+Meta+D');
    expect(
      ShortcutChord.fromJson({'usbHidUsage': 0x00070007, 'ctrl': 'true'}),
      isNull,
    );
    expect(ShortcutChord.fromJson({'usbHidUsage': -1}), isNull);
  });

  test('refuses all Esc modifiers on rebind, decode and match', () {
    const action = ShortcutAction.togglePlayPause;
    for (var flags = 0; flags < 16; flags++) {
      final escape = ShortcutChord(
        usbHidUsage: kEscUsbHidUsage,
        ctrl: flags & 1 != 0,
        alt: flags & 2 != 0,
        shift: flags & 4 != 0,
        meta: flags & 8 != 0,
      );
      final result = defaults.rebind(
        action: action,
        isSecondary: false,
        chord: escape,
      );
      expect(result.accepted, isFalse);
      expect(result.config, same(defaults));
      expect(result.clearedConflicts, isEmpty);
      expect(result.rejectedReason, isNotEmpty);
      expect(ShortcutChord.fromJson(escape.toJson()), isNull);
      final loaded = ShortcutConfig.fromJson({
        'bindings': {
          action.storageKey: {'primary': escape.toJson()},
        },
      });
      expect(loaded.bindingFor(action), ShortcutBinding.unbound);
      expect(loaded.matchAction(escape), isNull);
      final direct = ShortcutConfig(
        bindings: {action: ShortcutBinding(primary: escape)},
      );
      expect(direct.matchAction(escape), isNull);
    }
  });

  test('rebind reports each cleared slot and leaves target binding intact', () {
    const action = ShortcutAction.togglePlayPause;
    const other = ShortcutAction.toggleFullscreen;
    const chord = ShortcutChord(usbHidUsage: 0x0007002C);
    final config = ShortcutConfig(
      bindings: {
        action: const ShortcutBinding(primary: chord, secondary: chord),
        other: const ShortcutBinding(primary: chord, secondary: chord),
      },
    );
    final result = config.rebind(
      action: action,
      isSecondary: false,
      chord: chord,
    );
    expect(result.accepted, isTrue);
    expect(
      result.clearedConflicts.map(
        (clearance) =>
            (clearance.action, clearance.wasSecondary, clearance.clearedChord),
      ),
      [(action, true, chord), (other, false, chord), (other, true, chord)],
    );
    expect(result.config.bindingFor(action), const ShortcutBinding(primary: chord));
    expect(result.config.bindingFor(other), ShortcutBinding.unbound);
    expect(config.bindingFor(action).secondary, chord);
  });

  test('round-trips overrides, unbound slots, mouse actions and reset', () {
    const fullscreen = ShortcutAction.toggleFullscreen;
    const stats = ShortcutAction.toggleStats;
    final f11 = defaults.bindingFor(fullscreen).primary!;
    final changed = defaults.copyWith(
      mouseWheelAction: MouseWheelAction.none,
      mouseDoubleClickAction: MouseDoubleClickAction.togglePlayPause,
    ).rebind(action: stats, isSecondary: true, chord: f11).config;
    final loaded = ShortcutConfig.fromJson(jsonDecode(jsonEncode(changed.toJson())));
    expect(loaded.toJson(), changed.toJson());
    expect(loaded.bindingFor(fullscreen).primary, isNull);
    expect(loaded.matchAction(f11), stats);

    final reset = loaded.resetAction(fullscreen);
    expect(reset.bindingFor(fullscreen), defaults.bindingFor(fullscreen));
    expect(reset.bindingFor(stats).secondary, isNull);
    expect(reset.mouseWheelAction, MouseWheelAction.none);
    expect(reset.mouseDoubleClickAction, MouseDoubleClickAction.togglePlayPause);
    expect(reset.resetAll(), same(defaults));
    expect(MouseWheelAction.fromStorage(false), MouseWheelAction.volume);
    expect(MouseDoubleClickAction.fromStorage('unknown'),
        MouseDoubleClickAction.toggleFullscreen);
  });

  test('fills absent actions and deterministically cleans duplicate overrides', () {
    const play = ShortcutAction.togglePlayPause;
    const mute = ShortcutAction.toggleMute;
    const chord = ShortcutChord(usbHidUsage: 0x00070005);
    final loaded = ShortcutConfig.fromJson({
      'bindings': {
        mute.storageKey: const ShortcutBinding(primary: chord).toJson(),
        play.storageKey: const ShortcutBinding(primary: chord, secondary: chord)
            .toJson(),
        'new_unknown_action': true,
      },
    });
    expect(loaded.bindingFor(play), const ShortcutBinding(primary: chord));
    expect(loaded.bindingFor(mute), ShortcutBinding.unbound);
    expect(loaded.bindingFor(ShortcutAction.takeScreenshot),
        defaults.bindingFor(ShortcutAction.takeScreenshot));
    expect(loaded.bindings.length, ShortcutAction.values.length);
  });

  test('P1 audit: legacy overrides win over defaults for absent actions', () {
    const customAction = ShortcutAction.openDiagnostics;
    const space = ShortcutChord(usbHidUsage: 0x0007002C);
    final loaded = ShortcutConfig.fromJson({
      'bindings': {
        customAction.storageKey: const ShortcutBinding(primary: space).toJson(),
      },
    });
    expect(loaded.matchAction(space), customAction);
    expect(loaded.bindingFor(ShortcutAction.togglePlayPause), ShortcutBinding.unbound);
  });

  test('bare K is opt-in, saved chords survive, reset restores Space only', () {
    const play = ShortcutAction.togglePlayPause;
    const search = ShortcutAction.openCommandPalette;
    const space = ShortcutChord(usbHidUsage: 0x0007002C);
    const k = ShortcutChord(usbHidUsage: 0x0007000E);
    const ctrlK = ShortcutChord(usbHidUsage: 0x0007000E, ctrl: true);
    final saved = ShortcutConfig.fromJson({
      'bindings': {
        play.storageKey: const ShortcutBinding(primary: space, secondary: k).toJson(),
      },
    });
    expect(saved.matchAction(k), play);
    expect(ShortcutConfig.fromJson(saved.toJson()).matchAction(k), play);
    expect(saved.matchAction(ctrlK), search);
    for (final reset in [defaults, saved.resetAction(play), saved.resetAll()]) {
      expect(reset.bindingFor(play), const ShortcutBinding(primary: space));
      expect(reset.matchAction(k), isNull);
      expect(reset.matchAction(ctrlK), search);
    }
  });
}
