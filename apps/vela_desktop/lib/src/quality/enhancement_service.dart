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
  List<GpuAdapterInfo> _gpuAdapters = const <GpuAdapterInfo>[];
  EnhancementStatus _status = EnhancementStatus.initial;
  EnhancementRangeStatus _rangeStatus = EnhancementRangeStatus.unknown;
  QualityRuntimeConfig? _activeRuntimeConfig;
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

  ValueListenable<List<EnhancementChainOption>>
      get availableChainOptionsNotifier => _availableChainOptions;

  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier =>
      _slotBindings;

  EnhancementRuntimeInspection? get inspection => _inspection;

  /// Sanitized runtime label for UI / diagnostics.
  String get runtimeRootDisplay => switch (_preferences.runtimeSource) {
    EnhancementRuntimeSource.managed =>
      _isRuntimeBound
          ? '${VelaDataDir.current().displayPath}\\enhancement_runtime'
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

  Future<void> _load() async {
    await _store.load();
    await _managedStore?.load();
    _preferences = _store.preferences;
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
  /// Returns `null` when no runtime is bound or its conf is unreadable;
  /// the controller then keeps the legacy `vela_runtime.json` config path.
  Future<QualityRuntimeConfig?> prepareRuntimeConfig() async {
    await _ensureLoaded();
    if (!_isRuntimeBound) return null;
    final generation = _opGeneration;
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
    if (_preferences.enabled == enabled) return _status;
    _preferences = _preferences.copyWith(enabled: enabled);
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
    _preferences = _preferences.copyWith(preset: preset);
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
    if (!_preferences.enabled ||
        !_preferences.preset.requiresRuntime ||
        _noChainsLatch) {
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

  /// Replaces BYOR and managed absolute paths with redacted placeholders for
  /// diagnostics copies.
  String sanitizeForDiagnostics(String value) {
    if (value.isEmpty) return value;
    var out = value;
    final byorRoot = _preferences.byorRoot.trim();
    if (byorRoot.isNotEmpty) {
      out = _replacePathVariants(out, byorRoot, '<BYOR>');
    }
    final managedDisplay = '${VelaDataDir.current().displayPath}\\enhancement_runtime';
    final managedActive = _managedStore?.activeReleasePath?.trim() ?? '';
    if (managedActive.isNotEmpty) {
      out = _replacePathVariants(out, managedActive, managedDisplay);
    }
    final managedRoot = _managedStore?.rootDir.trim() ?? '';
    if (managedRoot.isNotEmpty) {
      out = _replacePathVariants(out, managedRoot, managedDisplay);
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
      ),
    );
  }

  Future<EnhancementStatus> _applyRefresh({
    required int generation,
    required bool passiveRefresh,
    required bool writeOverlay,
  }) async {
    if (_isStale(generation)) return _status;
    final enabled = _preferences.enabled;
    final preset = _preferences.preset;
    final slot = _configurableSlot(preset);
    final missingBinding = slot != null &&
        _preferences.slotBindings.optionIdFor(slot) != null &&
        !_boundChains.containsKey(slot);
    final preflight = evaluateEnhancementPreflight(_preflightInput(preset));
    final shouldActivate = enabled &&
        preset.requiresRuntime &&
        !_isBypassedByRange() &&
        preflight.ready;

    String? overlayError;
    final inspection = _inspection;
    if ((writeOverlay || missingBinding) &&
        !shouldActivate &&
        inspection != null &&
        inspection.confContent != null) {
      try {
        await _buildOverlay(inspection);
        if (_isStale(generation)) return _status;
        final config = _activeRuntimeConfig;
        if (config != null && config.ajiDllPath == inspection.resolvedAjiDllPath) {
          final currentSlot = qualityEngine.activeSlot;
          final slots = await qualityEngine.loadProfile(config);
          if (_isStale(generation)) return _status;
          if (writeOverlay &&
              (!enabled || !preset.requiresRuntime) &&
              currentSlot != 0 &&
              !_isBypassedByRange()) {
            // Legacy OSD slots can be active independently of the saved preset.
            final unavailable = _slotTargets.entries.any((entry) =>
                entry.value == currentSlot &&
                _preferences.slotBindings.optionIdFor(entry.key) != null &&
                !_boundChains.containsKey(entry.key));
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
      _status = _computeStatus();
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
    String overlayContent;
    try {
      final overlay = await _buildOverlay(inspection);
      if (_isStale(generation)) return;
      overlayContent = overlay.content;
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
      slots = await qualityEngine.loadProfile(config);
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

    final signature = AnimeJaNaiQualityEngine.profileSignature(config, overlayContent);
    final engine = qualityEngine;
    final preparedSameConfig =
        _mountedRuntimeSignature == null &&
        engine.isFilterAttached &&
        _preparedRuntimeSignature == signature;
    // A different (or unknown) config is already mounted on the shared `@aji`
    // chain: sending `vf-command aji slot` would keep the stale lib/conf/model
    // paths, so rebuild from the latest `_runtimeConfig` instead.
    final needsRebuild = !preparedSameConfig &&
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

  Future<T> _serializeRuntime<T>(Future<T> Function() action) {
    final work = _pendingRuntimeWork.then((_) => action());
    _pendingRuntimeWork = work.then<void>((_) {}, onError: (Object _) {});
    return work;
  }

  Future<EnhancementConfOverlayResult> _buildOverlay(
    EnhancementRuntimeInspection inspection,
  ) async {
    final roots = <String>[inspection.rootPath, _preferences.byorRoot];
    final bindings = _boundChains;
    final targets = _slotTargets;
    await _checkRuntimeWritePath(_overlayPath, roots);
    await _checkRuntimeWritePath(_statsLogPath, roots);
    return EnhancementConfOverlay.build(
      sourceConfPath: inspection.confPath,
      sourceContent: inspection.confContent,
      overlayPath: _overlayPath,
      bindings: bindings,
      targets: targets,
      persistToDisk: persistToDisk,
    );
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
      _mediaOpen && _rangeStatus == EnhancementRangeStatus.outOfRange;

  Future<void> _safeSwitchTo(int slot) async {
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
    final files = _inspection?.files ?? EnhancementRuntimeFiles.none;
    if (!_boundChains.containsKey(_configurableSlot(preset))) return files;
    // The scanner already verified the exact selected chain's model files.
    // Core preflight's preset-specific checks describe the default chains.
    return EnhancementRuntimeFiles(
      ajiDllPresent: files.ajiDllPresent,
      nvinferPresent: files.nvinferPresent,
      confPresent: files.confPresent,
      upscaleModelPresent: true,
      rifeModelDirPresent: true,
      rife426ModelPresent: true,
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

  EnhancementStatus _computeStatus() {
    final preset = _preferences.preset;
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
