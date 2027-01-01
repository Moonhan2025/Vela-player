import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../config/versioned_file_store.dart';

/// Resolves a shortcut usage when Windows supplies a key without a scan code.
int resolveShortcutUsbHidUsage(KeyEvent event) {
  final usage = event.physicalKey.usbHidUsage;
  // A standard physical key keeps its identity across layouts and IMEs.
  if (usage >= 0x00070004 && usage <= 0x000700E7) return usage;
  return _logicalShortcutUsages[event.logicalKey] ?? usage;
}

final _logicalShortcutUsages = Map<LogicalKeyboardKey, int>.unmodifiable({
  LogicalKeyboardKey.keyA: 0x00070004,
  LogicalKeyboardKey.keyB: 0x00070005,
  LogicalKeyboardKey.keyC: 0x00070006,
  LogicalKeyboardKey.keyD: 0x00070007,
  LogicalKeyboardKey.keyE: 0x00070008,
  LogicalKeyboardKey.keyF: 0x00070009,
  LogicalKeyboardKey.keyG: 0x0007000a,
  LogicalKeyboardKey.keyH: 0x0007000b,
  LogicalKeyboardKey.keyI: 0x0007000c,
  LogicalKeyboardKey.keyJ: 0x0007000d,
  LogicalKeyboardKey.keyK: 0x0007000e,
  LogicalKeyboardKey.keyL: 0x0007000f,
  LogicalKeyboardKey.keyM: 0x00070010,
  LogicalKeyboardKey.keyN: 0x00070011,
  LogicalKeyboardKey.keyO: 0x00070012,
  LogicalKeyboardKey.keyP: 0x00070013,
  LogicalKeyboardKey.keyQ: 0x00070014,
  LogicalKeyboardKey.keyR: 0x00070015,
  LogicalKeyboardKey.keyS: 0x00070016,
  LogicalKeyboardKey.keyT: 0x00070017,
  LogicalKeyboardKey.keyU: 0x00070018,
  LogicalKeyboardKey.keyV: 0x00070019,
  LogicalKeyboardKey.keyW: 0x0007001a,
  LogicalKeyboardKey.keyX: 0x0007001b,
  LogicalKeyboardKey.keyY: 0x0007001c,
  LogicalKeyboardKey.keyZ: 0x0007001d,
  LogicalKeyboardKey.digit1: 0x0007001e,
  LogicalKeyboardKey.digit2: 0x0007001f,
  LogicalKeyboardKey.digit3: 0x00070020,
  LogicalKeyboardKey.digit4: 0x00070021,
  LogicalKeyboardKey.digit5: 0x00070022,
  LogicalKeyboardKey.digit6: 0x00070023,
  LogicalKeyboardKey.digit7: 0x00070024,
  LogicalKeyboardKey.digit8: 0x00070025,
  LogicalKeyboardKey.digit9: 0x00070026,
  LogicalKeyboardKey.digit0: 0x00070027,
  LogicalKeyboardKey.enter: 0x00070028,
  LogicalKeyboardKey.escape: kEscUsbHidUsage,
  LogicalKeyboardKey.backspace: 0x0007002a,
  LogicalKeyboardKey.tab: 0x0007002b,
  LogicalKeyboardKey.space: 0x0007002c,
  LogicalKeyboardKey.minus: 0x0007002d,
  LogicalKeyboardKey.equal: 0x0007002e,
  LogicalKeyboardKey.bracketLeft: 0x0007002f,
  LogicalKeyboardKey.bracketRight: 0x00070030,
  LogicalKeyboardKey.backslash: 0x00070031,
  LogicalKeyboardKey.semicolon: 0x00070033,
  LogicalKeyboardKey.quoteSingle: 0x00070034,
  LogicalKeyboardKey.backquote: 0x00070035,
  LogicalKeyboardKey.comma: 0x00070036,
  LogicalKeyboardKey.period: 0x00070037,
  LogicalKeyboardKey.slash: 0x00070038,
  LogicalKeyboardKey.f1: 0x0007003a,
  LogicalKeyboardKey.f2: 0x0007003b,
  LogicalKeyboardKey.f3: 0x0007003c,
  LogicalKeyboardKey.f4: 0x0007003d,
  LogicalKeyboardKey.f5: 0x0007003e,
  LogicalKeyboardKey.f6: 0x0007003f,
  LogicalKeyboardKey.f7: 0x00070040,
  LogicalKeyboardKey.f8: 0x00070041,
  LogicalKeyboardKey.f9: 0x00070042,
  LogicalKeyboardKey.f10: 0x00070043,
  LogicalKeyboardKey.f11: 0x00070044,
  LogicalKeyboardKey.f12: 0x00070045,
  LogicalKeyboardKey.insert: 0x00070049,
  LogicalKeyboardKey.home: 0x0007004a,
  LogicalKeyboardKey.pageUp: 0x0007004b,
  LogicalKeyboardKey.delete: 0x0007004c,
  LogicalKeyboardKey.end: 0x0007004d,
  LogicalKeyboardKey.pageDown: 0x0007004e,
  LogicalKeyboardKey.arrowRight: 0x0007004f,
  LogicalKeyboardKey.arrowLeft: 0x00070050,
  LogicalKeyboardKey.arrowDown: 0x00070051,
  LogicalKeyboardKey.arrowUp: 0x00070052,
});

final class ShortcutCoordinator {
  ShortcutCoordinator({File? file, Directory? directory, this._keyboard})
    : _store = VersionedFileStore(
        fileName: 'vela_shortcuts.json',
        schemaVersion: ShortcutConfig.currentSchemaVersion,
        file: file,
        directory: directory,
      );

  final HardwareKeyboard? _keyboard;
  final VersionedFileStore _store;
  final _config = ValueNotifier(ShortcutConfig.defaults);
  Future<bool>? _load;
  // Clearing a failed _load for retry must not turn a rollback into first run.
  bool _reloadPending = false;
  Future<bool>? startupRecovery;
  bool _disposed = false;

  ValueListenable<ShortcutConfig> get configListenable => _config;
  ShortcutConfig get config => _config.value;

  Future<void> load() => _load ??= _loadConfig();

  /// Re-reads the persisted config after a `.vela-profile` import.
  Future<void> reload({bool Function()? current}) =>
      _load = (_load ?? Future<void>.value()).then((_) {
        _reloadPending = true;
        return _loadConfig(current);
      });

  Future<bool> _loadConfig([bool Function()? current]) async {
    final saved = await _store.readChecked();
    if (_disposed || current?.call() == false) return false;
    final useDefaults = saved.missing || (!_reloadPending && saved.archived);
    if (!useDefaults && saved.payload == null) return false;
    _reloadPending = false;
    _config.value = useDefaults
        ? ShortcutConfig.defaults
        : ShortcutConfig.fromJson(saved.payload);
    return true;
  }

  Future<bool> _canWrite() async {
    final gate = startupRecovery;
    if (gate != null && !await gate) return false;
    final read = _load ??= _loadConfig();
    if (!await read && identical(read, _load)) _load = null;
    return identical(read, _load) && identical(gate, startupRecovery);
  }

  Future<ShortcutRebindResult> rebind({
    required ShortcutAction action,
    required bool isSecondary,
    required ShortcutChord? chord,
  }) async {
    if (!await _canWrite() || _disposed) {
      return ShortcutRebindResult(config: config, accepted: false);
    }
    final result = config.rebind(
      action: action,
      isSecondary: isSecondary,
      chord: chord,
    );
    if (result.accepted && !_disposed) await _save(result.config);
    return result;
  }

  Future<void> resetAction(ShortcutAction action) =>
      _update((current) => current.resetAction(action));

  Future<void> resetAll() => _update((current) => current.resetAll());

  Future<void> setMouseWheelAction(MouseWheelAction action) =>
      _update((current) => current.copyWith(mouseWheelAction: action));

  Future<void> setMouseDoubleClickAction(MouseDoubleClickAction action) =>
      _update((current) => current.copyWith(mouseDoubleClickAction: action));

  Future<void> _update(ShortcutConfig Function(ShortcutConfig current) apply) async {
    if (await _canWrite() && !_disposed) await _save(apply(config));
  }

  Future<void> _save(ShortcutConfig next) {
    final write = _store.write(next.toJson());
    _config.value = next;
    return write;
  }

  ShortcutAction? resolveKeyEvent(
    KeyEvent event, {
    bool Function(ShortcutAction)? filter,
  }) {
    final usage = resolveShortcutUsbHidUsage(event);
    if (usage == kEscUsbHidUsage) return null;
    final keyboard = _keyboard ?? HardwareKeyboard.instance;
    return config.matchAction(
      ShortcutChord(
        usbHidUsage: usage,
        ctrl: keyboard.isControlPressed,
        alt: keyboard.isAltPressed,
        shift: keyboard.isShiftPressed,
        meta: keyboard.isMetaPressed,
      ),
      filter: filter,
    );
  }

  void dispose() {
    _disposed = true;
    _config.dispose();
  }
}
