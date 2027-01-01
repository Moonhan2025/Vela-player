import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../playback/gpu_compat.dart';
import 'animejanai_quality_engine.dart';
import 'enhancement_conf_overlay.dart';
import 'enhancement_runtime_inspector.dart';
import 'managed_runtime_store.dart';
import 'vela_enhancement_store.dart';

/// Directory picker seam for the BYOR import flow (overridden in tests).
typedef EnhancementDirectoryPicker = Future<String?> Function();

/// Production directory picker backed by the OS folder dialog.
Future<String?> pickEnhancementRuntimeDirectory() => getDirectoryPath();

/// App-layer enhancement runtime service for M5a / M5b.
///
/// Owns the `vela_enhancement.json` preferences, the read-only BYOR and
/// managed-release inspection, the native-first conf overlay in `VelaDataDir`,
/// and the hot-switch wiring into [QualityProfileEngine]. Everything here fails
/// open to S0: a missing file, broken conf, unsupported GPU or failed slot
/// switch never interrupts playback.
class VelaEnhancementService {
  VelaEnhancementService({
    required this.qualityEngine,
    VelaEnhancementStore? store,
    ManagedRuntimeStore? managedStore,
    String? overlayPath,
    String? statsLogPath,
    EnhancementDirectoryPicker? directoryPicker,
    this.persistToDisk = true,
    this.refreshBarrier,
  }) : _store = store ?? VelaEnhancementStore(persistToDisk: persistToDisk),
       // ignore: prefer_initializing_formals
       _managedStore = managedStore,
       _overlayPath =
           overlayPath ??
           VelaDataDir.current().child('vela_enhancement.conf'),
       // `aji.dll` appends to `stats=` on every inference; pointing it at the
       // BYOR tree would make a read-only / immutable runtime directory dirty.
       _statsLogPath =
           statsLogPath ?? VelaDataDir.current().child('vela_aji_stats.log'),
       // ignore: prefer_initializing_formals
       _directoryPicker = directoryPicker;

  final QualityProfileEngine qualityEngine;
  final VelaEnhancementStore _store;
  final ManagedRuntimeStore? _managedStore;
  final String _overlayPath;
  final String _statsLogPath;
  final EnhancementDirectoryPicker? _directoryPicker;

  /// `false` keeps JSON/overlay writes in memory (tests, headless wiring).
  final bool persistToDisk;

  /// Test seam only: awaited at the start of a passive `_refreshStatus` so a
  /// unit test can hold a refresh in flight while a newer operation lands.
  /// Production code always leaves this `null`.
  final Future<void> Function()? refreshBarrier;

  EnhancementPreferences _preferences = EnhancementPreferences.defaults;
  EnhancementRuntimeInspection? _inspection;
  final _availableChainOptions =
      ValueNotifier<List<EnhancementChainOption>>(const []);
  final _slotBindings = ValueNotifier(EnhancementSlotBindings.defaults);
  Map<EnhancementConfigurableSlot, EnhancementChainOption> _boundChains = const {};
  Map<EnhancementConfigurableSlot, int> _slotTargets = const {};
  Map<String, int> _customSlotPhysicalIndices = const {};
  List<String> _upscaleModels = const [];
  List<String> _rifeModels = const [];
  String? _effectiveCustomSlotId;
  int _nextCustomSlotId = 0;
  List<GpuAdapterInfo> _gpuAdapters = const <GpuAdapterInfo>[];
  EnhancementStatus _status = EnhancementStatus.initial;
  EnhancementRangeStatus _rangeStatus = EnhancementRangeStatus.unknown;
  QualityRuntimeConfig? _activeRuntimeConfig;
  QualityRuntimeConfig? _legacySourceConfig;
  ({
    QualityRuntimeConfig config,
    List<CustomEnhancementSlot> aiSlots,
    GlobalEngineOverrides overrides,
  })? _loadedLegacyOverlay;
  GlobalEngineOverrides _loadedGlobalOverrides = GlobalEngineOverrides.defaults;
  String? _lastError;
  bool _mediaOpen = false;
  bool _noChainsLatch = false;
  Future<void>? _loadFuture;
  Future<void> _pendingRuntimeWork = Future<void>.value();

  /// Runtime-changing operations advance this fence so slow preflight work
  /// cannot overwrite a newer overlay, slot switch, or removal.
  int _opGeneration = 0;

  /// True once this service successfully switched to a non-zero enhancement
  /// slot. Passive refreshes (media open / one-click re-check) only force S0
  /// away from a legacy `vela_runtime.json` resume slot or an OSD-picked slot
  /// after an enhancement session actually existed.
  bool _hasActivatedEnhancement = false;

  /// Signature of the runtime config + overlay content that the engine's
  /// `@aji` filter chain is currently mounted with. `null` means the mounted
  /// chain is unknown (legacy `vela_runtime.json` startup, failed mount or
  /// removed binding), so the next activation must rebuild instead of only
  /// sending `vf-command aji slot`.
  String? _mountedRuntimeSignature;

  /// Signature produced by [prepareRuntimeConfig] at startup. When it matches
  /// the activation signature and the filter is already attached, the engine
  /// is known to hold this exact config and a plain slot switch is enough.
  String? _preparedRuntimeSignature;

  /// Latest immutable status, also mirrored into the controller's notifier.
  EnhancementStatus get status => _status;

  /// Current evaluated source range for the open media, or `unknown` when idle.
  EnhancementRangeStatus get rangeStatus =>
      _mediaOpen ? _rangeStatus : EnhancementRangeStatus.unknown;

  EnhancementPreferences get preferences => _preferences;
  String? get effectiveCustomSlotId => _effectiveCustomSlotId;
  int? physicalIndexForCustomSlot(String id) => _customSlotPhysicalIndices[id];
  int? physicalIndexForPreset(EnhancementPreset preset) => _resolveSlot(preset);

  // Shortcuts, the OSD and restored physical slots can bypass the settings
  // preflight. A verified replacement binding supersedes the original chain.
  bool _isUnavailableTarget(EnhancementConfigurableSlot slot) {
    if (_inspection == null) return false;
    if (_preferences.slotBindings.optionIdFor(slot) != null) {
      return !_boundChains.containsKey(slot);
    }
    return _inspection!.unavailableRifeSlots.contains(_slotTargets[slot]) ||
        (_inspection!.defaultModelsDamaged && slot != EnhancementConfigurableSlot.interpolate);
  }

  bool isUnavailablePhysicalSlot(int index) {
    if (index == 0) return false;
    for (final entry in _slotTargets.entries) {
      if (entry.value == index) return _isUnavailableTarget(entry.key);
    }
    // A saved series override can refer directly to a workshop slot.
    for (final slot in _preferences.customSlots) {
      if (_customSlotPhysicalIndices[slot.id] == index && slot.requiresAiRuntime) {
        return !_customPreflight(slot).ready;
      }
    }
    return _inspection?.unavailableRifeSlots.contains(index) ?? false;
  }

  bool isUnavailablePreset(EnhancementPreset preset) {
    final slot = _configurableSlot(preset);
    return slot != null && _isUnavailableTarget(slot);
  }

  List<String> discoverAvailableUpscaleModels() => _upscaleModels;
  List<String> discoverAvailableRifeModels() => _rifeModels;

  ValueListenable<List<EnhancementChainOption>>
      get availableChainOptionsNotifier => _availableChainOptions;

  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier =>
      _slotBindings;

  EnhancementRuntimeInspection? get inspection => _inspection;

  /// Sanitized runtime label for UI / diagnostics.
  String get runtimeRootDisplay => switch (_preferences.runtimeSource) {
    EnhancementRuntimeSource.managed =>
      _isRuntimeBound
          ? (_preferences.hasCustomManagedRuntimeRoot
                ? '<自定义目录>'
                : '${VelaDataDir.current().displayPath}\\enhancement_runtime')
          : '',
    EnhancementRuntimeSource.byor => _preferences.hasByorRoot ? '<BYOR>' : '',
    EnhancementRuntimeSource.none => '',
  };

  ManagedRuntimeStore? get managedStore => _managedStore;

  String get _activeRuntimeRoot => switch (_preferences.runtimeSource) {
    EnhancementRuntimeSource.managed =>
      _managedStore?.activeReleasePath?.trim() ?? '',
    EnhancementRuntimeSource.byor => _preferences.byorRoot.trim(),
    EnhancementRuntimeSource.none => '',
  };

  bool get _isRuntimeBound => _activeRuntimeRoot.isNotEmpty;

  /// Generated native-first overlay path inside `VelaDataDir`.
  String get overlayConfPath => _overlayPath;

  /// Runtime config used by the last activation attempt (read-only runtime
  /// paths plus the overlay conf).
  QualityRuntimeConfig? get activeRuntimeConfig => _activeRuntimeConfig;

  /// Loads the persisted preferences once. Never throws on corrupt files.
  Future<void> load() => _loadFuture ??= _load();

  /// A profile import changes preferences, never the machine's runtime source.
  Future<void> reloadPreferences() => _loadFuture = _reloadAfter(_loadFuture);

  Future<void> _reloadAfter(Future<void>? previous) async {
    await previous;
    ++_opGeneration;
    _preparedRuntimeSignature = null;
    _lastError = null;
    _noChainsLatch = false;
    await _load(reload: true);
  }

  Future<void> _load({bool reload = false}) async {
    await (reload ? _store.reload() : _store.load());
    _preferences = _store.preferences;
    final managedStore = _managedStore;
    if (managedStore != null) {
      final configuredRoot = _preferences.managedRuntimeRoot.trim();
      if (configuredRoot.isNotEmpty &&
          !ManagedRuntimePathPolicy.isSameDirectory(
            managedStore.rootDir,
            configuredRoot,
          )) {
        await managedStore.rebindRootDir(configuredRoot);
      } else {
        await managedStore.load();
      }
    }
    if (_preferences.activeCustomSlot?.isExperimental == true) {
      _preferences = _preferences.copyWith(
        clearActiveCustomSlot: true,
        preset: EnhancementPreset.s0Passthrough,
      );
    }
    _slotBindings.value = _preferences.slotBindings;
    await _inspect();
    _status = _computeStatus();
  }

  Future<void> _ensureLoaded() => load();

  /// Refreshes the native adapter list used for GPU tiering.
  EnhancementStatus updateGpuAdapters(List<GpuAdapterInfo> adapters) {
    _gpuAdapters = List<GpuAdapterInfo>.unmodifiable(adapters);
    _status = _computeStatus();
    return _status;
  }

  /// Builds the native-first overlay config for controller startup.
  ///
  /// Legacy mixed profiles also need the overlay before the first mount.
  Future<QualityRuntimeConfig?> prepareRuntimeConfig({
    QualityRuntimeConfig? fallbackConfig,
  }) async {
    await _ensureLoaded();
    final generation = _opGeneration;
    final bound = _isRuntimeBound ? await _prepareBoundRuntime(generation) : null;
    if (bound != null || fallbackConfig == null || !persistToDisk) {
      return bound ?? fallbackConfig;
    }
    return _serializeRuntime(() async {
      if (_isStale(generation)) return null;
      final String content;
      try {
        content = await File(fallbackConfig.animejanaiConfPath).readAsString();
        if (!EnhancementConfOverlay.shouldProtectLegacy(
          content, _preferences.customSlots,
        )) {
          return fallbackConfig;
        }
      } catch (_) {
        return fallbackConfig;
      }
      // A known mixed profile must not silently mount the unsafe source
      // if the separate Vela-owned destination is unavailable.
      try {
        return await _loadLegacySource(
          fallbackConfig, generation, startupContent: content,
        );
      } catch (_) {
        if (!_isStale(generation)) {
          // Keep the read-only source available for a preflight retry. Never
          // mount an unsafe fallback or expose local paths in the diagnostic.
          _legacySourceConfig = fallbackConfig;
          _lastError = '无法生成增强配置，已回退原画直通。';
          _status = _computeStatus(legacyOverlayFailed: true);
        }
        return null;
      }
    });
  }

  Future<QualityRuntimeConfig?> _prepareBoundRuntime(int generation) async {
    await _inspect();
    return _serializeRuntime(() async {
      if (_isStale(generation)) return null;
      final inspection = _inspection;
      if (inspection == null || inspection.confContent == null) return null;
      try {
        final overlay = await _buildOverlay(inspection);
        if (_isStale(generation)) return null;
        final config = _runtimeConfigFor(inspection, overlay.overlayPath);
        _activeRuntimeConfig = config;
        _preparedRuntimeSignature = AnimeJaNaiQualityEngine.profileSignature(
          config,
          overlay.content,
        );
        _loadedGlobalOverrides = _preferences.globalEngineOverrides;
        return config;
      } catch (_) {
        return null;
      }
    });
  }

  /// Re-runs the full preflight and returns the structured report
  /// (「一键重新检测」). May hot-switch when the runtime became ready.
  Future<EnhancementPreflightResult> refreshPreflight() async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    final status = await _refreshStatus(
      generation: generation,
      passiveRefresh: true,
    );
    return _isStale(generation) ? _status.preflight : status.preflight;
  }

  /// Opens the folder picker and binds the picked directory.
  ///
  /// Returns `null` when the user cancelled the dialog.
  Future<EnhancementStatus?> pickAndImportRuntime() async {
    final picker = _directoryPicker ?? pickEnhancementRuntimeDirectory;
    final picked = await picker();
    if (picked == null || picked.trim().isEmpty) return null;
    return importRuntime(picked);
  }

  /// Binds [rawPath] as the BYOR runtime root and persists it.
  Future<EnhancementStatus> importRuntime(String rawPath) async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    final normalized = normalizeRuntimePath(rawPath);
    try {
      await _checkRuntimeWritePath(_store.filePath, <String>[normalized]);
    } on FileSystemException {
      if (_isStale(generation)) return _status;
      _lastError = '自备运行时目录与 Vela 数据目录重叠。';
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }
    if (_isStale(generation)) return _status;
    _preferences = _preferences.copyWith(
      byorRoot: normalized,
      runtimeSource: EnhancementRuntimeSource.byor,
    );
    await _store.save(_preferences);
    if (_isStale(generation)) return _status;
    _noChainsLatch = false;
    _preparedRuntimeSignature = null;
    if (_preferences.enabled && _preferences.preset.requiresRuntime) {
      return _refreshStatus(generation: generation, passiveRefresh: false);
    }
    await _inspect();
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Removes the BYOR binding and restores S0 passthrough.
  Future<EnhancementStatus> removeRuntime() async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    final removedRoot = _preferences.byorRoot;
    final nextSource =
        _preferences.runtimeSource == EnhancementRuntimeSource.byor
            ? EnhancementRuntimeSource.none
            : _preferences.runtimeSource;
    _preferences = _preferences.copyWith(
      preset: EnhancementPreset.s0Passthrough,
      byorRoot: '',
      runtimeSource: nextSource,
    );
    await _store.save(_preferences);
    if (_isStale(generation)) return _status;
    _inspection = null;
    _activeRuntimeConfig = null;
    _mountedRuntimeSignature = null;
    _preparedRuntimeSignature = null;
    _lastError = null;
    _noChainsLatch = false;
    _hasActivatedEnhancement = false;
    await _serializeRuntime(() async {
      if (_isStale(generation)) return;
      try {
        final overlay = File(_overlayPath);
        await _checkRuntimeWritePath(overlay.path, <String>[removedRoot]);
        if (await overlay.exists()) await overlay.delete();
      } catch (_) {
        // Best-effort cleanup of our own generated file only.
      }
    });
    if (_isStale(generation)) return _status;
    await _inspect();
    if (_isStale(generation)) return _status;
    await _safeSwitchTo(0);
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Switches the active enhancement runtime source (`managed` / `byor` /
  /// `none`), re-inspects, and triggers `@aji` rebuild when the mounted
  /// signature changes.
  Future<EnhancementStatus> switchRuntimeSource(
    EnhancementRuntimeSource source,
  ) async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    if (_preferences.runtimeSource == source) {
      await _inspect();
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }
    _preferences = _preferences.copyWith(runtimeSource: source);
    await _store.save(_preferences);
    if (_isStale(generation)) return _status;
    _lastError = null;
    _noChainsLatch = false;
    _preparedRuntimeSignature = null;
    if (source == EnhancementRuntimeSource.none) {
      _inspection = null;
      _activeRuntimeConfig = null;
      _mountedRuntimeSignature = null;
      _hasActivatedEnhancement = false;
      await _inspect();
      if (_isStale(generation)) return _status;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }
    if (_preferences.enabled && _preferences.preset.requiresRuntime) {
      return _refreshStatus(generation: generation, passiveRefresh: false);
    }
    await _inspect();
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Activates the managed source after a new managed release is committed
  /// and triggers `@aji` rebuild if enhancement is currently enabled.
  Future<EnhancementStatus> refreshAfterManagedInstall() async {
    await _ensureLoaded();
    await _managedStore?.load();
    final generation = ++_opGeneration;
    if (_preferences.runtimeSource != EnhancementRuntimeSource.managed) {
      _preferences = _preferences.copyWith(
        runtimeSource: EnhancementRuntimeSource.managed,
      );
      await _store.save(_preferences);
      if (_isStale(generation)) return _status;
    }
    _lastError = null;
    _noChainsLatch = false;
    _preparedRuntimeSignature = null;
    if (_preferences.enabled && _preferences.preset.requiresRuntime) {
      return _refreshStatus(generation: generation, passiveRefresh: false);
    }
    await _inspect();
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Switches back to S0 and detaches managed runtime references before an
  /// uninstall removes release directories.
  Future<EnhancementStatus> prepareForManagedUninstall() async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    if (_preferences.runtimeSource == EnhancementRuntimeSource.managed) {
      _preferences = _preferences.copyWith(
        preset: EnhancementPreset.s0Passthrough,
        runtimeSource: EnhancementRuntimeSource.none,
      );
      await _store.save(_preferences);
      if (_isStale(generation)) return _status;
      _inspection = null;
      _activeRuntimeConfig = null;
      _mountedRuntimeSignature = null;
      _preparedRuntimeSignature = null;
      _lastError = null;
      _noChainsLatch = false;
      _hasActivatedEnhancement = false;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
    }
    await _inspect(includeManaged: false);
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Persists the custom managed runtime root (`''` resets to default).
  Future<EnhancementStatus> setManagedRuntimeRoot(String nextRoot) async {
    await _ensureLoaded();
    final trimmed = nextRoot.trim();
    if (_preferences.managedRuntimeRoot != trimmed) {
      _preferences = _preferences.copyWith(managedRuntimeRoot: trimmed);
      await _store.save(_preferences);
    }
    _status = _computeStatus();
    return _status;
  }

  /// Re-inspects managed/BYOR runtimes after the managed root changed without
  /// overwriting an active BYOR selection.
  Future<EnhancementStatus> refreshAfterManagedRootChanged() async {
    await _ensureLoaded();
    await _managedStore?.load();
    final generation = ++_opGeneration;
    await _inspect();
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  /// Changes a card's chain. A null ID restores the source profile's default.
  Future<void> setSlotBinding(
    EnhancementConfigurableSlot slot,
    String? optionId,
  ) async {
    await _ensureLoaded();
    final bindings = _preferences.slotBindings.withBinding(slot, optionId);
    final generation = ++_opGeneration;
    _preferences = _preferences.copyWith(slotBindings: bindings);
    _slotBindings.value = bindings;
    await _store.save(_preferences);
    if (_isStale(generation)) return;
    _noChainsLatch = false;
    await _refreshStatus(
      generation: generation,
      passiveRefresh: false,
      writeOverlay: true,
    );
  }

  /// Persists the explicit download proxy override (`''` clears).
  Future<EnhancementStatus> setProxyOverride(String rawProxy) async {
    await _ensureLoaded();
    final trimmed = rawProxy.trim();
    if (_preferences.proxyOverride == trimmed) return _status;
    _preferences = _preferences.copyWith(proxyOverride: trimmed);
    await _store.save(_preferences);
    _status = _computeStatus();
    return _status;
  }

  /// Enables or disables enhancement. Disabling always converges to S0.
  Future<EnhancementStatus> setEnabled(bool enabled) async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    if (_preferences.enabled == enabled &&
        (enabled || _preferences.activeCustomSlotId == null)) {
      return _status;
    }
    _preferences = _preferences.copyWith(
      enabled: enabled,
      clearActiveCustomSlot: !enabled,
    );
    await _store.save(_preferences);
    if (_isStale(generation)) return _status;
    _noChainsLatch = false;
    if (!enabled) {
      _lastError = null;
      _hasActivatedEnhancement = false;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }
    return _refreshStatus(generation: generation, passiveRefresh: false);
  }

  /// Selects S0–S3. S0 / disabled always converges to the passthrough slot.
  Future<EnhancementStatus> setPreset(EnhancementPreset preset) async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    _preferences = _preferences.copyWith(preset: preset, clearActiveCustomSlot: true);
    await _store.save(_preferences);
    if (_isStale(generation)) return _status;
    _noChainsLatch = false;
    if (preset == EnhancementPreset.s0Passthrough || !_preferences.enabled) {
      _lastError = null;
      _hasActivatedEnhancement = false;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }
    return _refreshStatus(generation: generation, passiveRefresh: false);
  }

  Future<void> saveCustomSlot(CustomEnhancementSlot slot) async {
    await _ensureLoaded();
    final normalized = CustomEnhancementSlot.fromJson(slot.toJson());
    if (normalized == null || !validateCustomSlotRawIni(slot.extraRawKeys).isValid) {
      throw ArgumentError('自定义槽配置无效');
    }
    final slots = _preferences.customSlots.toList();
    final index = slots.indexWhere((existing) => existing.id == normalized.id);
    if (index < 0) {
      if (slots.length >= kMaxCustomEnhancementSlots) {
        throw StateError('已达到自定义槽上限');
      }
      slots.add(normalized);
    } else {
      slots[index] = normalized;
    }
    await _updateWorkshop(
      _preferences.copyWith(customSlots: slots), slotEdit: true,
      writeOverlay: normalized.requiresAiRuntime ||
          (index >= 0 && _preferences.customSlots[index].requiresAiRuntime),
    );
  }

  Future<CustomEnhancementSlot?> cloneToCustomSlot({
    String? fromCustomSlotId,
    EnhancementPreset? fromBuiltInPreset,
  }) async {
    await _ensureLoaded();
    if (_preferences.customSlots.length >= kMaxCustomEnhancementSlots) return null;
    final generation = _opGeneration;
    final source = fromCustomSlotId != null
        ? _preferences.customSlots.where((slot) => slot.id == fromCustomSlotId).firstOrNull
        : fromBuiltInPreset == null ? null : await _builtInSlot(fromBuiltInPreset);
    if (source == null || _isStale(generation)) return null;
    String id;
    do {
      id = 'custom-${DateTime.now().microsecondsSinceEpoch}-${_nextCustomSlotId++}';
    } while (_preferences.customSlots.any((slot) => slot.id == id));
    const suffix = ' (副本)';
    final nameLimit = CustomEnhancementSlot.maxNameLength - suffix.length;
    final name = String.fromCharCodes(source.name.runes.take(nameLimit));
    final clone = source.copyWith(id: id, name: '$name$suffix');
    await saveCustomSlot(clone);
    return clone;
  }

  Future<void> reorderCustomSlots(int oldIndex, int newIndex) async {
    await _ensureLoaded();
    final slots = _preferences.customSlots.toList();
    RangeError.checkValidIndex(oldIndex, slots);
    RangeError.checkValueInInterval(newIndex, 0, slots.length);
    // ReorderableListView supplies an insertion index before removal.
    final insertionIndex = oldIndex < newIndex ? newIndex - 1 : newIndex;
    if (oldIndex == insertionIndex) return;
    final moved = slots.removeAt(oldIndex);
    slots.insert(insertionIndex, moved);
    await _updateWorkshop(_preferences.copyWith(customSlots: slots), slotEdit: true, writeOverlay: true);
  }

  Future<void> deleteCustomSlot(String id) async {
    await _ensureLoaded();
    final next = _preferences.withoutCustomSlot(id);
    if (next.customSlots.length == _preferences.customSlots.length) return;
    await _updateWorkshop(next, slotEdit: true, writeOverlay: true);
  }

  Future<void> selectCustomSlot(
    String id, {
    EnhancementRangeStatus? sourceRange,
  }) async {
    await _ensureLoaded();
    if (!_preferences.customSlots.any((slot) => slot.id == id)) {
      await setPreset(EnhancementPreset.s0Passthrough);
      return;
    }
    if (sourceRange != null) {
      _mediaOpen = true;
      _rangeStatus = sourceRange;
    }
    await _updateWorkshop(_preferences.copyWith(
      activeCustomSlotId: id,
      preset: EnhancementPreset.s0Passthrough,
    ));
  }

  Future<void> updateGlobalEngineOverrides(GlobalEngineOverrides overrides) async {
    await _ensureLoaded();
    final current = _preferences.globalEngineOverrides;
    if (current.reuseHeldFrames == overrides.reuseHeldFrames &&
        current.logging == overrides.logging) {
      return;
    }
    await _updateWorkshop(
      _preferences.copyWith(globalEngineOverrides: overrides),
      writeOverlay: true,
    );
  }

  Future<void> _updateWorkshop(EnhancementPreferences preferences,
      {bool slotEdit = false, bool writeOverlay = false}) async {
    final generation = ++_opGeneration;
    final resetSelection = _preferences.activeCustomSlotId != null &&
        preferences.activeCustomSlotId == null;
    if (slotEdit) {
      await _store.saveWorkshop(preferences);
      if (!identical(_store.preferences, preferences)) return;
    }
    _preferences = preferences;
    if (!_isStale(generation)) _noChainsLatch = false;
    if (!slotEdit) await _store.save(preferences);
    if (_isStale(generation)) return;
    if (resetSelection) {
      await _serializeRuntime(() async {
        if (!_isStale(generation)) await _safeSwitchTo(0);
      });
      if (_isStale(generation)) return;
    }
    await _refreshStatus(
      generation: generation, passiveRefresh: true,
      writeOverlay: writeOverlay, workshopChange: true,
    );
  }

  Future<CustomEnhancementSlot?> _builtInSlot(EnhancementPreset preset) async {
    if (preset == EnhancementPreset.s0Passthrough) {
      return CustomEnhancementSlot(id: preset.name, name: preset.displayName);
    }
    final inspection = _inspection;
    final content = inspection?.confContent;
    final slotIndex = _resolveSlot(preset);
    if (inspection == null || content == null || slotIndex == null) return null;
    final preview = await _buildOverlay(inspection, preview: true);
    final sections = AnimeJaNaiQualityEngine.readConfSections(preview.content);
    final fields = sections['slot_$slotIndex'];
    if (fields == null) return null;
    final chains = <CustomEnhancementChain>[];
    final prefixes = fields.keys.map(AnimeJaNaiQualityEngine.chainKeyPattern.firstMatch)
        .whereType<RegExpMatch>().map((match) => match.group(1)!).toSet().toList()
      ..sort((a, b) => int.parse(a.substring(6)).compareTo(int.parse(b.substring(6))));
    for (final prefix in prefixes.take(CustomEnhancementSlot.maxChains)) {
      String? field(String key) => fields['${prefix}_$key'];
      bool? flag(String key) => _iniFlag(field(key));
      chains.add(CustomEnhancementChain.fromJson({
        'minResolution': field('min_resolution'),
        'maxResolution': field('max_resolution'),
        'minFps': double.tryParse(field('min_fps') ?? ''),
        'maxFps': double.tryParse(field('max_fps') ?? ''),
        'upscale': flag('upscale'),
        'modelNames': [
          for (var i = 1; i <= CustomEnhancementChain.maxModelsPerChain; i++)
            if (field('model_${i}_name') case final String value) value,
        ],
        'preUpscaleResizeFactor': double.tryParse(field('model_1_resize_factor_before_upscale') ?? ''),
        'preUpscaleResizeHeight': int.tryParse(field('model_1_resize_height_before_upscale') ?? ''),
        'rife': flag('rife'),
        'rifeModel': _rifeSelector(field('rife_model') ?? '426'),
        'rifeFactorNumerator': int.tryParse(field('rife_factor_numerator') ?? ''),
        'rifeFactorDenominator': int.tryParse(field('rife_factor_denominator') ?? ''),
        'rifeSceneDetectThreshold': double.tryParse(field('rife_scene_detect_threshold') ?? ''),
        'rifeSceneDetectEnhanced': flag('rife_scene_detect_enhanced'),
        'rifeEnsemble': flag('rife_ensemble'),
        'rifeBeforeUpscale': flag('rife_before_upscale'),
      }));
    }
    return CustomEnhancementSlot(
      id: preset.name,
      name: preset.displayName,
      chains: chains,
      isExperimental: inspection.slots.any(
        (slot) => slot.slotIndex == slotIndex && slot.isExperimental,
      ),
    );
  }

  static bool? _iniFlag(String? value) => switch (value?.toLowerCase()) {
    'yes' || 'true' => true,
    'no' || 'false' => false,
    _ => null,
  };

  /// Applies the source envelope after a media open.
  ///
  /// Out-of-range sources (short side < 540 / > 1080 or > 31 fps) hot-switch
  /// back to S0 and report [EnhancementStatus.sourceOutOfRangeMessage]; an
  /// `unknown` probe never bypasses early and is retried by the controller.
  Future<EnhancementStatus> handleMediaOpened({
    required int width,
    required int height,
    required double fps,
  }) async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    _mediaOpen = true;
    _rangeStatus = EnhancementRangePolicy.evaluate(
      width: width,
      height: height,
      fps: fps,
    );
    _noChainsLatch = false;
    return _refreshStatus(generation: generation, passiveRefresh: true);
  }

  /// Clears the media envelope when returning to the empty home state.
  Future<EnhancementStatus> handleMediaClosed() async {
    await _ensureLoaded();
    ++_opGeneration;
    _mediaOpen = false;
    _rangeStatus = EnhancementRangeStatus.unknown;
    _noChainsLatch = false;
    if (_effectiveCustomSlotId != null) await _safeSwitchTo(0);
    _status = _computeStatus();
    return _status;
  }

  /// Marks the active open media as out-of-range, converges the engine to S0,
  /// and recomputes [status] from the single source of truth.
  Future<EnhancementStatus> bypassOutOfRange() async {
    await _ensureLoaded();
    final generation = ++_opGeneration;
    _mediaOpen = true;
    _rangeStatus = EnhancementRangeStatus.outOfRange;
    _noChainsLatch = false;
    return _refreshStatus(generation: generation, passiveRefresh: true);
  }

  /// Reacts to mpv/aji logs. `No Chains Activated` means the mounted profile
  /// has no chain matching the source; the safe reaction is a visible
  /// fail-open to S0 that flows through [status] to the capsule / i-T page /
  /// diagnostics summary.
  Future<EnhancementStatus> handleBackendLog(BackendLogEntry entry) async {
    // A late aji line must never flip a closed session or an already
    // bypassed source into `blocked`.
    if (!_mediaOpen || _isBypassedByRange()) return _status;
    if (!_isNoChainsLog(entry.message)) return _status;
    if (_noChainsLatch ||
        !(_preferences.activeCustomSlot?.requiresAiRuntime ??
            (_preferences.enabled && _preferences.preset.requiresRuntime))) {
      return _status;
    }
    final generation = ++_opGeneration;
    _noChainsLatch = true;
    await _safeSwitchTo(0);
    if (_isStale(generation)) return _status;
    _lastError =
        'AnimeJaNai：No Chains Activated（当前档位未命中推理链，已回退原画直通）';
    _status = _computeStatus();
    return _status;
  }

  Future<EnhancementStatus> handleCustomFilterFailure() async {
    if (_preferences.activeCustomSlot?.requiresAiRuntime != true) return _status;
    final generation = ++_opGeneration;
    _noChainsLatch = true;
    await _serializeRuntime(() async {
      if (_isStale(generation)) return;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return;
      _lastError = '自定义增强滤镜失效，已回退原画直通。';
      _status = _computeStatus();
    });
    return _status;
  }

  /// Replaces BYOR and managed absolute paths with redacted placeholders for
  /// diagnostics copies.
  String sanitizeForDiagnostics(String value) {
    if (value.isEmpty) return value;
    var out = value;
    final byorRoot = _preferences.byorRoot.trim();
    if (byorRoot.isNotEmpty) {
      out = _replacePathVariants(out, byorRoot, '<BYOR>');
    }
    final managedDisplay = _preferences.hasCustomManagedRuntimeRoot
        ? '<自定义目录>'
        : '${VelaDataDir.current().displayPath}\\enhancement_runtime';
    final managedActive = _managedStore?.activeReleasePath?.trim() ?? '';
    if (managedActive.isNotEmpty) {
      out = _replacePathVariants(out, managedActive, managedDisplay);
    }
    final managedRoot = _managedStore?.rootDir.trim() ?? '';
    if (managedRoot.isNotEmpty) {
      out = _replacePathVariants(out, managedRoot, managedDisplay);
    }
    final configuredRoot = _preferences.managedRuntimeRoot.trim();
    if (configuredRoot.isNotEmpty) {
      out = _replacePathVariants(out, configuredRoot, '<自定义目录>');
    }
    return out;
  }

  static String _replacePathVariants(
    String input,
    String rawPath,
    String replacement,
  ) {
    final variants = <String>{
      rawPath,
      rawPath.replaceAll('/', '\\'),
      rawPath.replaceAll('\\', '/'),
    }.where((variant) => variant.isNotEmpty).toList(growable: false);
    if (variants.isEmpty) return input;
    final pattern = RegExp(
      variants.map(RegExp.escape).join('|'),
      caseSensitive: false,
    );
    return input.replaceAll(pattern, replacement);
  }

  Future<EnhancementStatus> _refreshStatus({
    required int generation,
    required bool passiveRefresh,
    bool writeOverlay = false,
    bool workshopChange = false,
  }) async {
    final barrier = passiveRefresh ? refreshBarrier : null;
    if (barrier != null) {
      await barrier();
      if (_isStale(generation)) return _status;
    }
    await _inspect();
    return _serializeRuntime(
      () => _applyRefresh(
        generation: generation,
        passiveRefresh: passiveRefresh,
        writeOverlay: writeOverlay,
        workshopChange: workshopChange,
      ),
    );
  }

  Future<EnhancementStatus> _applyRefresh({
    required int generation,
    required bool passiveRefresh,
    required bool writeOverlay,
    required bool workshopChange,
  }) async {
    if (_isStale(generation)) return _status;
    final enabled = _preferences.enabled;
    final preset = _preferences.preset;
    final custom = _preferences.activeCustomSlot;

    String? overlayError;
    if (!_isRuntimeBound) {
      try {
        await _reloadLegacyOverlay(generation, force: writeOverlay);
      } catch (_) {
        overlayError = '无法更新增强配置，已回退原画直通。';
      }
      if (_isStale(generation)) return _status;
    }

    if (custom?.requiresAiRuntime == true) {
      if (overlayError == null) {
        await _activateCustomAiSlot(custom!, generation, writeOverlay: writeOverlay);
      } else {
        _lastError = overlayError;
        await _safeSwitchTo(0);
      }
      if (!_isStale(generation)) _status = _computeStatus();
      return _status;
    }
    final slot = _configurableSlot(preset);
    final missingBinding = slot != null &&
        _preferences.slotBindings.optionIdFor(slot) != null &&
        !_boundChains.containsKey(slot);
    final preflight = evaluateEnhancementPreflight(_preflightInput(preset));
    final shouldActivate = enabled &&
        preset.requiresRuntime &&
        !_isBypassedByRange() &&
        preflight.ready && custom == null;

    final inspection = _inspection;
    if ((writeOverlay || missingBinding) &&
        !shouldActivate &&
        inspection != null &&
        inspection.confContent != null) {
      try {
        final overlay = await _buildOverlay(inspection);
        if (_isStale(generation)) return _status;
        final config = _activeRuntimeConfig;
        if (config != null && config.ajiDllPath == inspection.resolvedAjiDllPath) {
          final currentSlot = qualityEngine.activeSlot;
          final engine = qualityEngine;
          final priorSignature = _mountedRuntimeSignature ?? _preparedRuntimeSignature;
          final signature = AnimeJaNaiQualityEngine.profileSignature(config, overlay.content);
          final slots = await _loadEngineProfile(config, overlay);
          if (_isStale(generation)) return _status;
          if (workshopChange && engine is! AnimeJaNaiQualityEngine &&
              engine.isFilterAttached && signature != priorSignature) {
            final result = await engine.rebuildFilterChain(currentSlot);
            if (_isStale(generation)) return _status;
            if (!result.succeeded) {
              overlayError = '无法更新增强配置，已回退原画直通。';
            }
          }
          if (engine.isFilterAttached) _mountedRuntimeSignature = signature;
          if (writeOverlay &&
              (!enabled || !preset.requiresRuntime) &&
              currentSlot != 0 &&
              !_isBypassedByRange()) {
            // Legacy OSD slots can be active independently of the saved preset.
            final unavailable = isUnavailablePhysicalSlot(currentSlot);
            final available = slots.any((spec) => spec.slotIndex == currentSlot);
            if (unavailable ||
                !available ||
                !(await qualityEngine.switchSlot(currentSlot)).succeeded) {
              overlayError =
                  '当前增强链不可用，已回退${QualityTierLabels.passthrough}。';
            }
          }
        }
      } catch (_) {
        overlayError = '无法更新增强配置，已回退${QualityTierLabels.passthrough}。';
      }
      if (_isStale(generation)) return _status;
    }

    if (custom != null) {
      if (qualityEngine.activeSlot != 0 || qualityEngine.isFilterFailed) {
        await _safeSwitchTo(0);
      }
      if (_isStale(generation)) return _status;
      _lastError = null;
      _effectiveCustomSlotId = custom.id;
      _status = _computeStatus();
      return _status;
    }

    if (!enabled || preset == EnhancementPreset.s0Passthrough) {
      _lastError = overlayError;
      // Passive probes (media open / one-click re-check) must not clobber the
      // legacy `vela_runtime.json` resume slot or a hand-picked OSD slot when
      // this service never mounted an enhancement session.
      final mustConverge = overlayError != null ||
          (!writeOverlay &&
              (!passiveRefresh || _hasActivatedEnhancement || enabled));
      if (mustConverge) {
        await _safeSwitchTo(0);
        if (_isStale(generation)) return _status;
      }
      _status = _computeStatus(
        legacyOverlayFailed: !_isRuntimeBound &&
            _legacySourceConfig != null && overlayError != null,
      );
      return _status;
    }

    if (_isBypassedByRange()) {
      _lastError = overlayError;
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }

    if (!preflight.ready) {
      // Missing files / unsupported GPU / missing slot: 100% fail-open S0
      // with the structured missing list carried by the status.
      _lastError = overlayError ?? (missingBinding
          ? '所选增强链在当前运行时不可用，已回退${QualityTierLabels.passthrough}。'
          : null);
      await _safeSwitchTo(0);
      if (_isStale(generation)) return _status;
      _status = _computeStatus();
      return _status;
    }

    await _activate(preset: preset, generation: generation);
    if (_isStale(generation)) return _status;
    _status = _computeStatus();
    return _status;
  }

  Future<void> _activate({
    required EnhancementPreset preset,
    required int generation,
  }) async {
    if (_isStale(generation)) return;
    _lastError = null;
    final inspection = _inspection;
    if (inspection == null ||
        !inspection.confPresent ||
        inspection.confContent == null) {
      _lastError = '未找到可读取的 animejanai.conf';
      if (_isStale(generation)) return;
      await _safeSwitchTo(0);
      return;
    }

    QualityRuntimeConfig config;
    EnhancementConfOverlayResult overlay;
    try {
      overlay = await _buildOverlay(inspection);
      if (_isStale(generation)) return;
      config = _runtimeConfigFor(inspection, overlay.overlayPath);
    } catch (_) {
      if (_isStale(generation)) return;
      _lastError = '无法生成增强配置，已回退${QualityTierLabels.passthrough}。';
      await _safeSwitchTo(0);
      return;
    }
    if (_isStale(generation)) return;
    _activeRuntimeConfig = config;

    List<QualitySlotSpec> slots;
    try {
      slots = await _loadEngineProfile(config, overlay);
    } catch (error) {
      if (_isStale(generation)) return;
      _lastError = '加载增强配置失败：$error';
      await _safeSwitchTo(0);
      return;
    }
    if (_isStale(generation)) return;

    final slot = _resolveSlot(preset);
    if (slot == null || !slots.any((spec) => spec.slotIndex == slot)) {
      // preflight-ready guarantees a slot from the conf text; a mismatch here
      // means the engine parsed a different profile. Fail open.
      if (_isStale(generation)) return;
      await _safeSwitchTo(0);
      return;
    }
    if (_isStale(generation)) return;

    final signature = AnimeJaNaiQualityEngine.profileSignature(config, overlay.content);
    final engine = qualityEngine;
    final preparedSameConfig =
        _mountedRuntimeSignature == null &&
        engine.isFilterAttached &&
        _preparedRuntimeSignature == signature;
    // A different (or unknown) config is already mounted on the shared `@aji`
    // chain: sending `vf-command aji slot` would keep the stale lib/conf/model
    // paths, so rebuild from the latest `_runtimeConfig` instead.
    final needsRebuild = engine is! AnimeJaNaiQualityEngine && !preparedSameConfig &&
        engine.isFilterAttached &&
        signature != _mountedRuntimeSignature;

    final QualitySwitchResult result;
    if (needsRebuild) {
      result = await engine.rebuildFilterChain(slot);
    } else {
      result = await engine.switchSlot(slot);
    }
    if (_isStale(generation)) return;
    if (!result.succeeded) {
      _lastError = result.errorMessage ?? '增强槽位热切失败';
      _mountedRuntimeSignature = null;
      await _safeSwitchTo(0);
    } else {
      _mountedRuntimeSignature = signature;
      if (slot != 0) {
        _hasActivatedEnhancement = true;
      }
    }
  }

  Future<void> _activateCustomAiSlot(
    CustomEnhancementSlot custom,
    int generation, {
    required bool writeOverlay,
  }) async {
    if (!_noChainsLatch) _lastError = null;
    final inspection = _inspection;
    final canActivate = !_isBypassedByRange() &&
        !_noChainsLatch &&
        _customPreflight(custom).ready;
    if (!canActivate) {
      await _safeSwitchTo(0);
      if (_isStale(generation)) return;
    }
    final hasConf = inspection != null && inspection.confContent != null;
    if (!canActivate && (!writeOverlay || !hasConf)) return;
    final engine = qualityEngine;
    try {
      final List<QualitySlotSpec> slots;
      String? signature;
      if (hasConf) {
        final overlay = await _buildOverlay(inspection);
        if (_isStale(generation)) return;
        final config = _runtimeConfigFor(inspection, overlay.overlayPath);
        slots = await _loadEngineProfile(config, overlay);
        if (_isStale(generation)) return;
        _activeRuntimeConfig = config;
        signature = AnimeJaNaiQualityEngine.profileSignature(config, overlay.content);
      } else {
        slots = engine.availableSlots;
      }
      if (!canActivate) return;
      final index = _customSlotPhysicalIndices[custom.id];
      if (index == null || !slots.any((slot) =>
          slot.slotIndex == index && slot.customSlotId == custom.id)) {
        throw StateError('未找到自定义增强槽位');
      }
      final result = signature != null && engine is! AnimeJaNaiQualityEngine &&
              engine.isFilterAttached && signature != _mountedRuntimeSignature
          ? await engine.rebuildFilterChain(index)
          : await engine.switchSlot(index);
      if (_isStale(generation)) return;
      if (!result.succeeded) throw StateError('自定义增强槽位切换失败');
      _mountedRuntimeSignature = signature;
      _effectiveCustomSlotId = custom.id;
      _hasActivatedEnhancement = true;
    } catch (_) {
      if (_isStale(generation)) return;
      _lastError = '无法应用自定义增强配置，已回退原画直通。';
      _mountedRuntimeSignature = null;
      await _safeSwitchTo(0);
    }
  }

  Future<List<QualitySlotSpec>> _loadEngineProfile(
    QualityRuntimeConfig config,
    EnhancementConfOverlayResult overlay,
  ) async {
    final engine = qualityEngine;
    if (engine is! AnimeJaNaiQualityEngine) return engine.loadProfile(config);
    final overrides = _preferences.globalEngineOverrides;
    final slots = await engine.loadOverlayProfile(
      config,
      overlay.content,
      rebuildAttached: _loadedGlobalOverrides.reuseHeldFrames != overrides.reuseHeldFrames ||
          _loadedGlobalOverrides.logging != overrides.logging,
    );
    _loadedGlobalOverrides = overrides;
    return slots;
  }

  Future<void> _reloadLegacyOverlay(int generation, {required bool force}) async {
    final engine = qualityEngine;
    if (engine is! AnimeJaNaiQualityEngine) return;
    final overrides = _preferences.globalEngineOverrides;
    final customSlots = _preferences.customSlots;
    final aiSlots = customSlots.where((slot) => slot.requiresAiRuntime).toList();
    if (_legacySourceConfig == null && !overrides.hasOverrides && aiSlots.isEmpty) {
      return;
    }
    final loaded = _loadedLegacyOverlay;
    if (!force &&
        loaded != null &&
        identical(engine.runtimeConfig, loaded.config) &&
        identical(_activeRuntimeConfig, loaded.config) &&
        identical(overrides, loaded.overrides) &&
        listEquals(aiSlots, loaded.aiSlots)) {
      return;
    }
    final source = _legacySourceConfig ?? engine.runtimeConfig;
    // A failed startup may have supplied the destination itself as source.
    // Let the path guard reject it again instead of clearing the diagnostic.
    if (source == null || (_legacySourceConfig == null &&
        source.animejanaiConfPath == normalizeRuntimePath(_overlayPath))) {
      return;
    }
    await _loadLegacySource(source, generation);
  }

  Future<QualityRuntimeConfig?> _loadLegacySource(
    QualityRuntimeConfig source,
    int generation, {
    String? startupContent,
  }) async {
    final overrides = _preferences.globalEngineOverrides;
    final customSlots = _preferences.customSlots;
    final roots = [p.dirname(source.animejanaiConfPath), _preferences.byorRoot];
    await _checkRuntimeWritePath(_overlayPath, roots);
    await _checkRuntimeWritePath(_statsLogPath, roots);
    if (_isStale(generation)) return null;
    final overlay = await EnhancementConfOverlay.build(
      sourceConfPath: source.animejanaiConfPath,
      sourceContent: startupContent,
      overlayPath: _overlayPath,
      customSlots: customSlots,
      globalEngineOverrides: overrides,
      nativeFirst: false,
      persistToDisk: persistToDisk,
    );
    if (_isStale(generation)) return null;
    final config = QualityRuntimeConfig(
      ajiDllPath: source.ajiDllPath,
      animejanaiConfPath: normalizeRuntimePath(overlay.overlayPath),
      modelDir: source.modelDir,
      rifeModelDir: source.rifeModelDir,
      statsLogPath: normalizeRuntimePath(_statsLogPath),
    );
    // Keep the original source even if loading is superseded by a refresh.
    _legacySourceConfig = source;
    if (startupContent == null) {
      await _loadEngineProfile(config, overlay);
      if (_isStale(generation)) return null;
    } else {
      // The coordinator loads this profile once, before attaching S0.
      _loadedGlobalOverrides = overrides;
    }
    final aiSlots = customSlots.where((slot) => slot.requiresAiRuntime).toList();
    _loadedLegacyOverlay = (config: config, aiSlots: aiSlots, overrides: overrides);
    _customSlotPhysicalIndices = overlay.customSlotPhysicalIndices;
    _activeRuntimeConfig = config;
    return config;
  }

  Future<T> _serializeRuntime<T>(Future<T> Function() action) {
    final work = _pendingRuntimeWork.then((_) => action());
    _pendingRuntimeWork = work.then<void>((_) {}, onError: (Object _) {});
    return work;
  }

  Future<EnhancementConfOverlayResult> _buildOverlay(
    EnhancementRuntimeInspection inspection, {
    bool preview = false,
  }) async {
    final roots = <String>[inspection.rootPath, _preferences.byorRoot];
    final bindings = _boundChains;
    final targets = _slotTargets;
    if (!preview) {
      await _checkRuntimeWritePath(_overlayPath, roots);
      await _checkRuntimeWritePath(_statsLogPath, roots);
    }
    final result = await EnhancementConfOverlay.build(
      sourceConfPath: inspection.confPath,
      sourceContent: inspection.confContent,
      verifiedManagedPerformance: inspection.verifiedManagedPerformance,
      verifiedManagedBalanced: inspection.verifiedManagedBalanced,
      managedModelDir: _preferences.runtimeSource == EnhancementRuntimeSource.managed
          ? inspection.resolvedModelDir
          : null,
      overlayPath: _overlayPath,
      bindings: bindings,
      targets: targets,
      customSlots: _preferences.customSlots,
      globalEngineOverrides: _preferences.globalEngineOverrides,
      persistToDisk: !preview && persistToDisk,
    );
    if (!preview) _customSlotPhysicalIndices = result.customSlotPhysicalIndices;
    return result;
  }

  static Future<void> _checkRuntimeWritePath(
    String path,
    List<String> runtimeRoots,
  ) async {
    Future<String> physicalPath(String path) async {
      final absolute = p.normalize(p.absolute(path));
      try {
        return await File(absolute).resolveSymbolicLinks();
      } on FileSystemException {
        final parent = p.dirname(absolute);
        if (parent == absolute) return absolute;
        return p.join(await physicalPath(parent), p.basename(absolute));
      }
    }

    bool isInside(String root, String target) =>
        p.equals(root, target) || p.isWithin(root, target);

    final absolutePath = p.normalize(p.absolute(path));
    final resolvedPath = await physicalPath(absolutePath);
    for (final root in runtimeRoots.where((root) => root.isNotEmpty)) {
      if (isInside(p.normalize(p.absolute(root)), absolutePath) ||
          isInside(await physicalPath(root), resolvedPath)) {
        throw FileSystemException('Enhancement output overlaps a runtime.');
      }
    }
  }

  bool _isStale(int generation) => generation != _opGeneration;

  bool _isBypassedByRange() =>
      _mediaOpen && _rangeStatus == EnhancementRangeStatus.outOfRange &&
      _preferences.activeCustomSlot?.unlockRangeEnvelope != true &&
      _preferences.activeCustomSlot?.isPurePostProcess != true;

  Future<void> _safeSwitchTo(int slot) async {
    _effectiveCustomSlotId = null;
    try {
      await qualityEngine.switchSlot(slot);
    } catch (_) {
      // Fail-open must never throw into the playback path.
    }
  }

  Future<void> _inspect({bool includeManaged = true}) async {
    final generation = _opGeneration;
    final byorRoot = _preferences.byorRoot.trim();
    final managedFuture =
        includeManaged ? _managedStore?.inspectActiveRelease() : null;
    final byorFuture = byorRoot.isEmpty
        ? null
        : inspectEnhancementRuntime(byorRoot);
    final (managed, byor) = await (
      managedFuture ?? Future<EnhancementRuntimeInspection?>.value(),
      byorFuture ?? Future<EnhancementRuntimeInspection?>.value(),
    ).wait;
    if (_isStale(generation)) return;
    final active = switch (_preferences.runtimeSource) {
      EnhancementRuntimeSource.managed => managed,
      EnhancementRuntimeSource.byor => byor,
      EnhancementRuntimeSource.none => null,
    };
    final (upscaleModels, rifeModels) = active == null
        ? (const <String>[], const <String>[])
        : await (
            _discoverModels(active.resolvedModelDir, rife: false),
            _discoverModels(active.resolvedRifeModelDir, rife: true),
          ).wait;
    if (_isStale(generation)) return;
    final rejected = active?.rejectedUpscaleModels ?? const <String>{};
    _upscaleModels = rejected.isEmpty
        ? upscaleModels
        : List.unmodifiable(upscaleModels.where((name) => !rejected.contains(name.toLowerCase())));
    _rifeModels = active?.rejectedManagedRife426 == true
        ? List.unmodifiable(rifeModels.where((name) => name != '426'))
        : rifeModels;
    _inspection = active;
    final optionsById = <String, EnhancementChainOption>{
      for (final option in active?.chainOptions ?? const <EnhancementChainOption>[])
        option.id: option,
    };
    final bindings = _preferences.slotBindings;
    _boundChains = <EnhancementConfigurableSlot, EnhancementChainOption>{
      for (final slot in EnhancementConfigurableSlot.values)
        if (optionsById[bindings.optionIdFor(slot)] case final EnhancementChainOption option)
          slot: option,
    };
    final content = active?.confContent;
    if (active != null && content != null) {
      _slotTargets = EnhancementConfOverlay.resolveTargets(
        content,
        active.slots,
      );
    } else {
      _slotTargets = const {};
    }
    _availableChainOptions.value = List<EnhancementChainOption>.unmodifiable(
      <EnhancementChainOption>[...?managed?.chainOptions, ...?byor?.chainOptions],
    );
  }

  static Future<List<String>> _discoverModels(String root, {required bool rife}) async {
    if (root.isEmpty) return const [];
    final names = <String>{};
    Future<void> scan(Directory directory, int depth) async {
      try {
        await for (final entry in directory.list(followLinks: false)) {
          if (entry is Directory && depth > 0) {
            await scan(entry, depth - 1);
          } else if (entry is File) {
            final ext = p.extension(entry.path).toLowerCase();
            if (!const {'.onnx', '.engine', '.trt'}.contains(ext)) continue;
            if (await entry.length() == 0) continue;
            final stem = p.basenameWithoutExtension(entry.path);
            final name = rife ? _rifeSelector(stem) : stem;
            if (name != null && !RegExp(r'[:/\\\x00-\x1f]').hasMatch(name)) {
              names.add(name);
            }
          }
        }
      } on FileSystemException {
        // An absent or unreadable model directory contributes no models.
      }
    }
    await scan(Directory(root), rife ? 0 : 2);
    return List.unmodifiable(names.toList()..sort());
  }

  static String? _rifeSelector(String value) {
    if (RegExp(r'^\d{2,3}$').hasMatch(value)) return value;
    final version = RegExp(r'^(?:rife_v)?(\d)\.(\d{1,2})(?:\.onnx)?$',
      caseSensitive: false,
    ).firstMatch(value);
    return version == null ? null : '${version.group(1)}${version.group(2)}';
  }

  EnhancementPreset _presetForCustomSlot(CustomEnhancementSlot slot) =>
      switch ((slot.usesUpscale, slot.usesRife)) {
        (true, true) => EnhancementPreset.s1UpscaleRife,
        (true, false) => EnhancementPreset.s2AjiBalanced,
        (false, true) => EnhancementPreset.s3RifeOnly,
        (false, false) => EnhancementPreset.s0Passthrough,
      };

  EnhancementRuntimeFiles _filesForCustomSlot(CustomEnhancementSlot slot) {
    final files = _inspection?.files ?? EnhancementRuntimeFiles.none;
    final fields = AnimeJaNaiQualityEngine.readConfSections(
      '[slot_1]\n${slot.toSlotIniLines().join('\n')}',
    )['slot_1']!;
    final models = _upscaleModels.map((name) => name.toLowerCase()).toSet();
    final chains = fields.keys.map(AnimeJaNaiQualityEngine.chainKeyPattern.firstMatch)
        .whereType<RegExpMatch>().map((match) => match.group(1)!).toSet();
    var upscaleAvailable = true;
    var rifeAvailable = true;
    for (final chain in chains) {
      if (_iniFlag(fields['${chain}_upscale']) == true) {
        final names = fields.entries.where((field) =>
            RegExp('^${chain}_model_\\d+_name\$').hasMatch(field.key));
        upscaleAvailable = upscaleAvailable &&
            fields['${chain}_model_1_name']?.isNotEmpty == true &&
            names.every((entry) => models.contains(entry.value.toLowerCase()) ||
                models.contains(p.basenameWithoutExtension(entry.value).toLowerCase()));
      }
      if (_iniFlag(fields['${chain}_rife']) == true) {
        rifeAvailable = rifeAvailable &&
            _rifeModels.contains(_rifeSelector(fields['${chain}_rife_model'] ?? '426'));
      }
    }
    return EnhancementRuntimeFiles(
      ajiDllPresent: files.ajiDllPresent,
      nvinferPresent: files.nvinferPresent,
      confPresent: files.confPresent,
      upscaleModelPresent: upscaleAvailable,
      rifeModelDirPresent: files.rifeModelDirPresent,
      rife426ModelPresent: rifeAvailable,
    );
  }

  EnhancementPreflightResult _customPreflight(CustomEnhancementSlot slot) {
    final engine = qualityEngine;
    final legacyConfig = _loadedLegacyOverlay?.config;
    final index = _customSlotPhysicalIndices[slot.id];
    // The legacy runtime is configured externally. The loaded slot and DLL
    // are the prerequisites for letting the engine attempt activation.
    if (!_isRuntimeBound &&
        engine is AnimeJaNaiQualityEngine &&
        legacyConfig != null &&
        identical(engine.runtimeConfig, legacyConfig) &&
        identical(_activeRuntimeConfig, legacyConfig) &&
        index != null &&
        engine.slotByIndex(index)?.customSlotId == slot.id &&
        File(legacyConfig.ajiDllPath).existsSync()) {
      return EnhancementPreflightResult(
        gpuTier: classifyEnhancementGpu(_gpuInfo()),
        items: const [],
      );
    }
    return evaluateEnhancementPreflight(EnhancementPreflightInput(
      gpu: _gpuInfo(),
      files: _filesForCustomSlot(slot),
      preset: _presetForCustomSlot(slot),
      byorBound: _isRuntimeBound,
      byorVerified: _inspection?.verified ?? false,
      presetSlotAvailable: true,
      runtimeSource: _preferences.runtimeSource,
    ));
  }

  static EnhancementConfigurableSlot? _configurableSlot(EnhancementPreset preset) =>
      switch (preset) {
        EnhancementPreset.s0Passthrough => null,
        EnhancementPreset.s1UpscaleRife => EnhancementConfigurableSlot.dualEngine,
        EnhancementPreset.s2AjiBalanced => EnhancementConfigurableSlot.upscale,
        EnhancementPreset.s3RifeOnly => EnhancementConfigurableSlot.interpolate,
      };

  int? _resolveSlot(EnhancementPreset preset) {
    final slot = _configurableSlot(preset);
    if (slot == null) return 0;
    if (_preferences.slotBindings.optionIdFor(slot) != null) {
      return _boundChains.containsKey(slot) ? _slotTargets[slot] : null;
    }
    return EnhancementPresetResolver.resolveSlot(
      preset: preset,
      slots: _inspection?.slots ?? const <QualitySlotSpec>[],
    );
  }

  EnhancementRuntimeFiles _filesForPreset(EnhancementPreset preset) {
    final inspection = _inspection;
    if (inspection == null) return EnhancementRuntimeFiles.none;
    final files = inspection.files;
    final slot = _configurableSlot(preset);
    final rebound = _boundChains.containsKey(slot);
    if (!rebound && !preset.usesRife) return files;
    // A binding replaces the original chains with one verified chain. An
    // unbound slot can use several RIFE versions depending on source size.
    final target = _slotTargets[slot];
    final rifeReady = rebound ||
        (!inspection.unavailableRifeSlots.contains(target) &&
            (files.rife426ModelPresent || inspection.chainOptions.any(
              (option) => option.sourceSlot == target && option.usesRife,
            )));
    return EnhancementRuntimeFiles(
      ajiDllPresent: files.ajiDllPresent,
      nvinferPresent: files.nvinferPresent,
      confPresent: files.confPresent,
      upscaleModelPresent: rebound || files.upscaleModelPresent,
      rifeModelDirPresent: rebound || files.rifeModelDirPresent,
      rife426ModelPresent: rifeReady,
    );
  }

  EnhancementPreflightInput _preflightInput(EnhancementPreset preset) {
    final resolved = _resolveSlot(preset);
    final bound = _isRuntimeBound;
    return EnhancementPreflightInput(
      gpu: _gpuInfo(),
      files: _filesForPreset(preset),
      preset: preset,
      byorBound: bound,
      byorVerified: _inspection?.verified ?? false,
      // Without a bound runtime there is no conf to inspect, so "slot missing"
      // must not be claimed on top of the byorNotBound blocker.
      presetSlotAvailable: preset == EnhancementPreset.s0Passthrough ||
          !bound ||
          resolved != null,
      runtimeSource: _preferences.runtimeSource,
    );
  }

  EnhancementStatus _computeStatus({bool legacyOverlayFailed = false}) {
    final custom = _preferences.activeCustomSlot;
    if (custom != null) {
      final preset = _presetForCustomSlot(custom);
      final preflight = _customPreflight(custom);
      final active = _effectiveCustomSlotId == custom.id;
      final bypassed = !active && _isBypassedByRange();
      return EnhancementStatus(
        enabled: true,
        requestedPreset: preset,
        effectivePreset: active ? preset : EnhancementPreset.s0Passthrough,
        activation: active ? EnhancementActivation.active
            : bypassed ? EnhancementActivation.bypassed
            : EnhancementActivation.blocked,
        gpuTier: preflight.gpuTier,
        preflight: preflight,
        runtimeSource: _preferences.runtimeSource,
        gpuLabel: _gpuInfo().name,
        runtimeRootDisplay: runtimeRootDisplay,
        resolvedSlot: active ? _customSlotPhysicalIndices[custom.id] ?? 0 : 0,
        bypassReason: bypassed ? EnhancementBypassReason.sourceOutOfRange : null,
        lastError: _lastError,
      );
    }
    final preset = _preferences.preset;
    // A legacy profile can be used independently of the global toggle.
    // Surface this failure even when the normal disabled/S0 state would
    // hide the cause. Keep the actual preference and the output at S0.
    if (legacyOverlayFailed) {
      final preflight = evaluateEnhancementPreflight(_preflightInput(preset));
      return EnhancementStatus(
        enabled: _preferences.enabled,
        requestedPreset: preset,
        effectivePreset: EnhancementPreset.s0Passthrough,
        activation: EnhancementActivation.blocked,
        gpuTier: preflight.gpuTier,
        preflight: preflight,
        runtimeSource: _preferences.runtimeSource,
        gpuLabel: _gpuInfo().name,
        runtimeRootDisplay: runtimeRootDisplay,
        resolvedSlot: 0,
        lastError: _lastError,
      );
    }
    final slot = _resolveSlot(preset);
    final hasError = _lastError != null && _lastError!.trim().isNotEmpty;
    final effectiveResolvedSlot =
        (_isBypassedByRange() || !_preferences.enabled || hasError) &&
                slot != null
            ? 0
            : slot;
    return resolveEnhancementStatus(
      EnhancementSessionInput(
        enabled: _preferences.enabled,
        requestedPreset: preset,
        gpu: _gpuInfo(),
        files: _filesForPreset(preset),
        byorBound: _isRuntimeBound,
        byorVerified: _inspection?.verified ?? false,
        resolvedSlot: effectiveResolvedSlot,
        rangeStatus: _mediaOpen
            ? _rangeStatus
            : EnhancementRangeStatus.unknown,
        runtimeSource: _preferences.runtimeSource,
        gpuLabel: _gpuInfo().name,
        runtimeRootDisplay: runtimeRootDisplay,
        lastError: _lastError,
      ),
    );
  }

  EnhancementGpuInfo _gpuInfo() {
    final adapter = selectEnhancementAdapter(_gpuAdapters);
    return adapter == null ? unknownEnhancementGpu : toEnhancementGpuInfo(adapter);
  }

  QualityRuntimeConfig _runtimeConfigFor(
    EnhancementRuntimeInspection inspection,
    String overlayPath,
  ) {
    return QualityRuntimeConfig(
      ajiDllPath: inspection.resolvedAjiDllPath,
      animejanaiConfPath: normalizeRuntimePath(overlayPath),
      modelDir: inspection.resolvedModelDir,
      rifeModelDir: inspection.resolvedRifeModelDir,
      // Always Vela-owned: never `inspection.resolvedStatsLogPath`, which lives
      // inside the (possibly read-only) BYOR tree or an immutable
      // `releases/<installId>/` directory.
      statsLogPath: normalizeRuntimePath(_statsLogPath),
    );
  }

  static bool _isNoChainsLog(String message) {
    if (message.isEmpty) return false;
    return message.contains('No Chains Activated') ||
        message.toLowerCase().contains('no chains activated');
  }
}
