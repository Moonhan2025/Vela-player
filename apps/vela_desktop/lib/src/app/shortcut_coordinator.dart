import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../config/versioned_file_store.dart';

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
  Future<void>? _load;
  bool _disposed = false;

  ValueListenable<ShortcutConfig> get configListenable => _config;
  ShortcutConfig get config => _config.value;

  Future<void> load() => _load ??= _loadConfig();

  Future<void> _loadConfig() async {
    final saved = await _store.read();
    if (!_disposed && saved != null) {
      _config.value = ShortcutConfig.fromJson(saved);
    }
  }

  Future<ShortcutRebindResult> rebind({
    required ShortcutAction action,
    required bool isSecondary,
    required ShortcutChord? chord,
  }) async {
    await load();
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
    await load();
    if (!_disposed) await _save(apply(config));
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
    final usage = event.physicalKey.usbHidUsage;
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
