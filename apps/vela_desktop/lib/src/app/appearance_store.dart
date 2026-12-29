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
  Future<bool>? _load;
  // Clearing a failed _load for retry must not turn a rollback into first run.
  bool _reloadPending = false;
  int _reloadGeneration = 0;
  Future<bool>? startupRecovery;
  bool _disposed = false;

  ValueListenable<AppearancePreferences> get preferencesListenable =>
      _preferences;
  AppearancePreferences get preferences => _preferences.value;
  VelaVisualTokens get tokens => VelaVisualTokens.fromPreferences(preferences);

  Future<void> load() => _load ??= _loadPreferences();

  Future<bool> _loadPreferences({bool Function()? current}) async {
    final saved = await _store.readChecked();
    if (_disposed || current?.call() == false) return false;
    final useDefaults = saved.missing || (!_reloadPending && saved.archived);
    if (!useDefaults && saved.payload == null) return false;
    // Edits can still see the old snapshot while the reload Future is pending.
    if (_reloadPending) _reloadGeneration++;
    _reloadPending = false;
    _preferences.value = useDefaults
        ? AppearancePreferences.defaults
        : AppearancePreferences.fromJson(saved.payload);
    return true;
  }

  Future<void> update(AppearancePreferences next) {
    final base = preferences;
    final generation = _reloadGeneration;
    return _update((current) {
      // A complete control-center edit can straddle startup rollback. Only
      // differences from the visible snapshot carry intent. Use a setter
      // to explicitly reselect a value already visible before rollback.
      if (generation == _reloadGeneration || current == base) return next;
      T? changed<T>(T before, T after) => before == after ? null : after;
      return current.copyWith(
        accent: changed(base.accent, next.accent),
        surfaceTheme: changed(base.surfaceTheme, next.surfaceTheme),
        followSystemBrightness: changed(
          base.followSystemBrightness,
          next.followSystemBrightness,
        ),
        qualityTier: changed(base.qualityTier, next.qualityTier),
        reduceMotion: changed(base.reduceMotion, next.reduceMotion),
        backgroundTexture: changed(base.backgroundTexture, next.backgroundTexture),
        homeAmbientTintEnabled: changed(
          base.homeAmbientTintEnabled,
          next.homeAmbientTintEnabled,
        ),
        homeLayoutMode: changed(base.homeLayoutMode, next.homeLayoutMode),
        defaultStartTab: changed(base.defaultStartTab, next.defaultStartTab),
        minimalHideTopBar: changed(base.minimalHideTopBar, next.minimalHideTopBar),
        navLayout: changed(base.navLayout, next.navLayout),
      );
    });
  }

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
  Future<void> reload({bool Function()? current}) =>
      _load = (_load ?? Future<void>.value()).then((_) {
        _reloadPending = true;
        return _loadPreferences(current: current);
      });

  Future<void> _update(
    AppearancePreferences Function(AppearancePreferences current) apply,
  ) async {
    final gate = startupRecovery;
    if (gate != null && !await gate) return;
    final read = _load ??= _loadPreferences();
    if (!await read && identical(read, _load)) _load = null;
    if (_disposed || !identical(read, _load) || !identical(gate, startupRecovery)) return;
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
