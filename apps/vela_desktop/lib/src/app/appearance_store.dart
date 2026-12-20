import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../config/versioned_file_store.dart';

final class AppearanceStore {
  AppearanceStore({File? file, Directory? directory})
    : _store = VersionedFileStore(
        fileName: 'vela_appearance.json',
        schemaVersion: AppearancePreferences.currentSchemaVersion,
        file: file,
        directory: directory,
      );

  final VersionedFileStore _store;
  final _preferences = ValueNotifier(AppearancePreferences.defaults);
  Future<void>? _load;
  bool _disposed = false;

  ValueListenable<AppearancePreferences> get preferencesListenable =>
      _preferences;
  AppearancePreferences get preferences => _preferences.value;
  VelaVisualTokens get tokens => VelaVisualTokens.fromPreferences(preferences);

  Future<void> load() => _load ??= _loadPreferences();

  Future<void> _loadPreferences() async {
    final saved = await _store.read();
    if (!_disposed) _preferences.value = AppearancePreferences.fromJson(saved);
  }

  Future<void> update(AppearancePreferences next) => _update((_) => next);

  Future<void> setAccent(VelaAccentPalette accent) =>
      _update((current) => current.copyWith(accent: accent));

  Future<void> setOledPureBlack(bool enabled) =>
      _update((current) => current.copyWith(oledPureBlack: enabled));

  Future<void> setBackgroundTexture(HomeBackgroundTexture texture) =>
      _update((current) => current.copyWith(backgroundTexture: texture));

  Future<void> setReduceMotion(bool enabled) =>
      _update((current) => current.copyWith(reduceMotion: enabled));

  Future<void> setHomeAmbientTintEnabled(bool enabled) =>
      _update((current) => current.copyWith(homeAmbientTintEnabled: enabled));

  Future<void> setHomeLayoutMode(HomeLayoutMode mode) =>
      _update((current) => current.copyWith(homeLayoutMode: mode));

  Future<void> setDefaultStartTab(WorkspaceStartTab tab) =>
      _update((current) => current.copyWith(defaultStartTab: tab));

  Future<void> setMinimalHideTopBar(bool enabled) =>
      _update((current) => current.copyWith(minimalHideTopBar: enabled));

  Future<void> setNavLayout(WorkspaceNavLayout layout) =>
      _update((current) => current.copyWith(navLayout: layout));

  /// Re-reads the persisted preferences after a `.vela-profile` import.
  Future<void> reload() async {
    final saved = await _store.read();
    if (!_disposed) {
      _preferences.value = AppearancePreferences.fromJson(saved);
    }
  }

  Future<void> _update(
    AppearancePreferences Function(AppearancePreferences current) apply,
  ) async {
    await load();
    if (_disposed) return;
    final next = apply(preferences);
    final write = _store.write(next.toJson());
    _preferences.value = next;
    await write;
  }

  void dispose() {
    _disposed = true;
    _preferences.dispose();
  }
}
