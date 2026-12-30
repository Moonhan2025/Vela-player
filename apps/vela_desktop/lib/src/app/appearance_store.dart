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
  int _reloadGeneration = 0;
  int _loadedGeneration = 0;
  AppearancePreferences _persisted = AppearancePreferences.defaults;
  int _pendingWrites = 0;
  Future<bool>? startupRecovery;
  Future<bool>? _gateAtReload;
  bool _disposed = false;

  ValueListenable<AppearancePreferences> get preferencesListenable =>
      _preferences;
  AppearancePreferences get preferences => _preferences.value;
  VelaVisualTokens get tokens => VelaVisualTokens.fromPreferences(preferences);

  Future<void> load() => _load ??= _loadPreferences(_reloadGeneration);

  Future<bool> _loadPreferences(int generation, {bool Function()? current}) async {
    if (_disposed || generation != _reloadGeneration) return false;
    final saved = await _store.readChecked();
    if (_disposed || generation != _reloadGeneration) return false;
    if (current?.call() == false) {
      // Retire waiting edits only for the gate that started this read.
      // A replacement gate still has its own first rollback ahead of it.
      if (identical(_gateAtReload, startupRecovery)) _reloadGeneration++;
      _load = null;
      return false;
    }
    // Retrying a failed reload must not treat an archive as a cold start.
    final useDefaults = saved.missing || (generation == _loadedGeneration && saved.archived);
    if (!useDefaults && saved.payload == null) return false;
    _loadedGeneration = generation;
    _persisted = useDefaults
        ? AppearancePreferences.defaults
        : AppearancePreferences.fromJson(saved.payload);
    _preferences.value = _persisted;
    return true;
  }

  /// A snapshot can only express differences across a reload. Use [patch]
  /// for explicit selections, including a re-selection of the visible value.
  Future<void> update(AppearancePreferences next) {
    final base = preferences;
    final generation = _loadedGeneration;
    return _update((current) {
      if (generation == _loadedGeneration || current == base) return next;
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

  /// Merge only the supplied fields into the snapshot admitted for writing.
  Future<void> patch({
    VelaAccentPalette? accent,
    bool? oledPureBlack,
    VelaSurfaceTheme? surfaceTheme,
    bool? followSystemBrightness,
    VisualQualityTier? qualityTier,
    bool? reduceMotion,
    HomeBackgroundTexture? backgroundTexture,
    bool? homeAmbientTintEnabled,
    HomeLayoutMode? homeLayoutMode,
    WorkspaceStartTab? defaultStartTab,
    bool? minimalHideTopBar,
    WorkspaceNavLayout? navLayout,
    bool Function()? current,
  }) => _update(
    (prefs) => prefs.copyWith(
      accent: accent,
      oledPureBlack: oledPureBlack,
      surfaceTheme: surfaceTheme,
      followSystemBrightness: followSystemBrightness,
      qualityTier: qualityTier,
      reduceMotion: reduceMotion,
      backgroundTexture: backgroundTexture,
      homeAmbientTintEnabled: homeAmbientTintEnabled,
      homeLayoutMode: homeLayoutMode,
      defaultStartTab: defaultStartTab,
      minimalHideTopBar: minimalHideTopBar,
      navLayout: navLayout,
    ),
    current: current,
  );

  Future<void> setAccent(VelaAccentPalette accent) => patch(accent: accent);

  Future<void> setOledPureBlack(bool enabled) =>
      patch(oledPureBlack: enabled);

  Future<void> setBackgroundTexture(HomeBackgroundTexture texture) =>
      patch(backgroundTexture: texture);

  Future<void> setReduceMotion(bool enabled) => patch(reduceMotion: enabled);

  Future<void> setHomeAmbientTintEnabled(bool enabled) =>
      patch(homeAmbientTintEnabled: enabled);

  Future<void> setHomeLayoutMode(HomeLayoutMode mode) =>
      patch(homeLayoutMode: mode);

  Future<void> setDefaultStartTab(WorkspaceStartTab tab) =>
      patch(defaultStartTab: tab);

  Future<void> setMinimalHideTopBar(bool enabled) =>
      patch(minimalHideTopBar: enabled);

  Future<void> setNavLayout(WorkspaceNavLayout layout) =>
      patch(navLayout: layout);

  /// Re-reads the persisted preferences after a `.vela-profile` import.
  Future<void> reload({bool Function()? current}) {
    _gateAtReload = startupRecovery;
    final generation = ++_reloadGeneration;
    return _load = (_load ?? Future<void>.value()).then(
      (_) => _loadPreferences(generation, current: current),
    );
  }

  Future<void> _update(
    AppearancePreferences Function(AppearancePreferences current) apply, {
    bool Function()? current,
  }) async {
    final gate = startupRecovery;
    if (gate != null) {
      // Only clicks before this recovery's first reload can cross it.
      // Recovery can remain pending after that read has already finished.
      final beforeRollback = !identical(gate, _gateAtReload);
      final allowed = beforeRollback ? _reloadGeneration + 1 : _reloadGeneration;
      if (!await gate || _reloadGeneration > allowed) return;
    }
    if (_disposed || !identical(gate, startupRecovery)) return;
    final read = _load ??= _loadPreferences(_reloadGeneration);
    final loaded = await read;
    if (_disposed || !identical(read, _load) || !identical(gate, startupRecovery)) {
      return;
    }
    if (!loaded) {
      _load = null;
      return;
    }
    if (current?.call() == false) return;

    // Apply and enqueue without yielding. VersionedFileStore serializes
    // writes and subsequent reads for this path. Keep live previews until
    // the last write settles, even if an earlier write fails.
    final next = apply(preferences);
    final write = _store.write(next.toJson());
    _pendingWrites++;
    _preferences.value = next;
    try {
      await write;
      _persisted = next;
    } finally {
      _pendingWrites--;
      if (!_disposed && _pendingWrites == 0) _preferences.value = _persisted;
    }
  }

  void dispose() {
    _disposed = true;
    _preferences.dispose();
  }
}
