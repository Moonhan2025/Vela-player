import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../playback/gpu_compat.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/mpv_post_process_manager.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/windows_proxy_resolver.dart';
import '../startup/session_events.dart';
import '../ui/slot_labels.dart';
import '../ui/vela_toast.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import '../media/local_file_media_source_provider.dart';

/// Whether `openRecentEntry` must toast that an
/// experimental slot was skipped during resume.
///
/// [resolveResumeSlot] returns null for experimental profiles; the resume path
/// then keeps whatever slot is currently active. Staying silent is correct
/// when the recorded slot is the one the user hand-picked this session, so
/// only a genuine skip (the active slot differs from the recorded one) is
/// announced.
bool shouldAnnounceExperimentalResumeFallback({
  required int? resolvedSlot,
  required int requestedSlot,
  required int activeSlot,
}) {
  if (resolvedSlot != null) return false;
  return activeSlot != requestedSlot;
}

/// Whether `openRecentEntry` must toast that a persisted
/// slot no longer exists in the loaded profile and resume converged to S0.
///
/// Mirrors the experimental-fallback rule (dd2dd06): only a genuine change of
/// the active slot is announced; staying on the resolved slot is silent.
bool shouldAnnounceUnknownResumeFallback({
  required int? resolvedSlot,
  required int requestedSlot,
  required int activeSlot,
}) {
  if (resolvedSlot == null || resolvedSlot == requestedSlot) return false;
  return activeSlot != resolvedSlot;
}

/// Owns enhancement operations and publishes their state to dedicated
/// listenables. Playback supplies its media lifecycle and decoder policy.
class EnhancementCoordinator {
  EnhancementCoordinator({
    required this.qualityEngine,
    required this._playerBackend,
    VelaEnhancementService? enhancementService,
    EnhancementInstallerService? enhancementInstaller,
    required this._readMediaSession,
    required this._applyHwdecPolicy,
    required this._restoreHwdecPolicy,
    required this._prepareManualSwitch,
    required this._persistWatchProgress,
    required this._enforceSpeedLock,
    required this._setStatusMessage,
    required this._publishToast,
  }) : _enhancementService = enhancementService,
       _enhancementInstaller = enhancementInstaller,
       _postProcess = MpvPostProcessManager(_playerBackend),
       statusNotifier = ValueNotifier(
         enhancementService?.status ?? EnhancementStatus.initial,
       ),
       downloadStateNotifier = ValueNotifier(
         enhancementInstaller?.downloadState.value ?? EnhancementDownloadTaskState.idle,
       ),
       managedRuntimeNotifier = ValueNotifier(
         enhancementInstaller?.runtimeState.value ?? ManagedRuntimeSnapshot.initial,
       ) {
    _enhancementInstaller?.downloadState.addListener(_syncEnhancementDownloadState);
    _enhancementInstaller?.runtimeState.addListener(_syncManagedRuntimeState);
    _enhancementService?.availableChainOptionsNotifier.addListener(_syncChainOptions);
    _enhancementService?.slotBindingsNotifier.addListener(_syncSlotBindings);
    _syncChainOptions();
    _syncSlotBindings();
    _syncCustomPreferences();
  }

  final QualityProfileEngine qualityEngine;
  final PlayerBackend _playerBackend;
  final MpvPostProcessManager _postProcess;
  final VelaEnhancementService? _enhancementService;
  final EnhancementInstallerService? _enhancementInstaller;
  final ({int generation, MediaItem? item, bool visible}) Function() _readMediaSession;
  final Future<void> Function() _applyHwdecPolicy;
  final Future<void> Function() _restoreHwdecPolicy;
  final Future<void> Function() _prepareManualSwitch;
  final Future<void> Function() _persistWatchProgress;
  final void Function({bool announce}) _enforceSpeedLock;
  final void Function(String) _setStatusMessage;
  final void Function(
    String, {
    String? subtitle,
    VelaToastKind kind,
    Duration duration,
  }) _publishToast;

  // These three retain the mutable type of the existing controller API.
  final ValueNotifier<EnhancementStatus> statusNotifier;
  final ValueNotifier<EnhancementDownloadTaskState> downloadStateNotifier;
  final ValueNotifier<ManagedRuntimeSnapshot> managedRuntimeNotifier;
  final _chainOptions = ValueNotifier<List<EnhancementChainOption>>(const []);
  final _slotBindings = ValueNotifier(EnhancementSlotBindings.defaults);
  final _customSlots = ValueNotifier<List<CustomEnhancementSlot>>(const []);
  final _activeCustomSlotId = ValueNotifier<String?>(null);
  final _globalEngineOverrides = ValueNotifier(GlobalEngineOverrides.defaults);
  final _qualitySlots = ValueNotifier<List<QualitySlotSpec>>(
    const [AnimeJaNaiQualityEngine.passthroughSlot],
  );
  final _activeSlotState = ValueNotifier(0);
  final _filterFailed = ValueNotifier(false);
  final _busyState = ValueNotifier(false);

  ValueListenable<List<EnhancementChainOption>> get availableChainOptionsNotifier =>
      _chainOptions;
  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier => _slotBindings;
  ValueListenable<List<CustomEnhancementSlot>> get customSlotsNotifier => _customSlots;
  ValueListenable<String?> get activeCustomSlotIdNotifier => _activeCustomSlotId;
  ValueListenable<GlobalEngineOverrides> get globalEngineOverridesNotifier =>
      _globalEngineOverrides;
  ValueListenable<List<QualitySlotSpec>> get qualitySlotsNotifier => _qualitySlots;
  ValueListenable<int> get activeSlotNotifier => _activeSlotState;
  ValueListenable<bool> get filterFailedNotifier => _filterFailed;
  ValueListenable<bool> get busyNotifier => _busyState;

  List<QualitySlotSpec> get qualitySlots => _qualitySlots.value;
  int get activeSlot => _activeSlotState.value;
  bool get busy => _busyState.value;
  int? get lastSwitchMs => _lastSwitchMs;
  AutoTuneRecommendation? get recommendation => _recommendation;
  VelaEnhancementService? get enhancementService => _enhancementService;
  DiagnosticProxyMode? get proxyMode => _enhancementInstaller?.lastResolvedProxyMode;

  bool _disposed = false;
  int? _lastSwitchMs;
  int? _lastRequestedSlot;
  int _disabledEvents = 0;
  int _failedSwitches = 0;
  int _rebuiltSwitches = 0;
  String _lastGpuError = 'none';
  bool _restartWarningShown = false;

  /// Session-only counters. Never include driver messages, paths or models.
  String get filterDiagnostics =>
      'AJI last=${_lastRequestedSlot ?? '-'} active=${qualityEngine.activeSlot} '
      'attached=${qualityEngine.isFilterAttached} failed=${qualityEngine.isFilterFailed} '
      'disabled=$_disabledEvents switchErrors=$_failedSwitches '
      'rebuilt=$_rebuiltSwitches lastGpuError=$_lastGpuError';

  static final _gpuMemory = RegExp(
    r'out[ _-]?of[ _-]?memory|cudaerrormemoryallocation|'
    r'cuda_error_out_of_memory|insufficient (?:gpu |device )?memory',
    caseSensitive: false,
  );

  void _recordGpuError(String prefix, String message, {bool contextLost = false}) {
    if (contextLost) {
      SessionEvents.gpu(GpuIncident.illegalAddress);
      _lastGpuError = 'illegal_address';
      return;
    }
    final context = '$prefix $message'.toLowerCase();
    if (!context.contains('cuda') && !context.contains('tensorrt') &&
        !context.contains('trt') && !context.contains('aji') &&
        !context.contains('animejanai')) {
      return;
    }
    if (_gpuMemory.hasMatch(context)) {
      SessionEvents.gpu(GpuIncident.outOfMemory);
      _lastGpuError = 'out_of_memory';
    } else if (context.contains('pipeline lost sync') &&
        context.contains('rendering synchronously')) {
      SessionEvents.gpu(GpuIncident.synchronousFallback);
    }
  }
  AutoTuneRecommendation? _recommendation;
  StreamSubscription<int>? _slotSubscription;
  Timer? _enhancementRangeRetry;
  int _enhancementRangeRetryAttempt = 0;
  int _enhancementHwdecLocks = 0;
  int _qualityTransitions = 0;
  final _customDisplayIndices = <String, int>{};
  int _nextCustomDisplayIndex = 0x10000;
  CustomEnhancementSlot? _appliedCustomSlot;
  String? _seriesSlotOverrideRef;
  int _globalBaselineSlot = 0;
  bool _needsGlobalSlotRestore = false;
  bool _comparingOriginal = false;
  Future<void>? _pendingQualityWork;
  // A manual selection owns the navigation barrier until its queue drains.
  // A standalone profile edit, installer or preflight does not acquire it.
  Future<void>? _pendingManualSwitch;
  Future<void>? get pendingManualSwitch => _pendingManualSwitch;
  int _manualSelection = 0;
  Stopwatch? _lastManualInput;

  bool get requiresHwdecLock =>
      _enhancementHwdecLocks > 0 || qualityEngine.activeSlot != 0;

  QualitySlotSpec get activeSlotSpec {
    for (final slot in qualitySlots) {
      if (slot.slotIndex == activeSlot) return slot;
    }
    return AnimeJaNaiQualityEngine.passthroughSlot;
  }

  void attach() {
    if (_disposed) return;
    _slotSubscription ??= qualityEngine.activeSlotStream.listen((slot) {
      if (_disposed) return;
      final backend = _playerBackend;
      if (backend is PlaybackTelemetryControl && backend.currentState.hasMedia) {
        unawaited(backend.pollTelemetry());
      }
      if (slot == 0 && qualityEngine.activeSlot == 0 &&
          qualityEngine.isFilterFailed && _appliedCustomSlot?.requiresAiRuntime == true) {
        // A late native disable can arrive after a series override succeeded.
        // Clear ownership synchronously and serialize the restore with writes.
        unawaited(_restorePostProcess());
      }
      _publishActiveSlot(slot);
      _syncFilterFailure(checkForFailure: slot == 0 && statusNotifier.value.isActive);
      if (_qualityTransitions == 0) unawaited(_restoreHwdecPolicy());
    });
  }

  void _syncChainOptions() {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    _chainOptions.value = service.availableChainOptionsNotifier.value;
  }

  void _syncSlotBindings() {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    _slotBindings.value = service.slotBindingsNotifier.value;
  }

  void _syncCustomPreferences() {
    final preferences = _enhancementService?.preferences;
    if (preferences == null) return;
    if (!listEquals(_customSlots.value, preferences.customSlots)) {
      _customSlots.value = List.unmodifiable(preferences.customSlots);
    }
    _globalEngineOverrides.value = preferences.globalEngineOverrides;
  }

  void _publishQualitySlots(List<QualitySlotSpec> slots) {
    final custom = _customSlots.value;
    final service = _enhancementService;
    final published = <QualitySlotSpec>[
      ...slots.where((slot) => slot.customSlotId == null),
    ];
    final occupied = slots.map((slot) => slot.slotIndex).toSet();
    _customDisplayIndices.removeWhere((id, index) =>
        !custom.any((slot) => slot.id == id) || occupied.contains(index));
    for (final slot in custom) {
      final physicalIndex = service?.physicalIndexForCustomSlot(slot.id);
      final engineSpec = slots.where((spec) =>
          spec.slotIndex == physicalIndex && spec.customSlotId == slot.id).firstOrNull;
      final displayIndex = _customDisplayIndices.putIfAbsent(slot.id, () {
        while (occupied.contains(_nextCustomDisplayIndex)) {
          _nextCustomDisplayIndex++;
        }
        return _nextCustomDisplayIndex++;
      });
      published.add(QualitySlotSpec(
        slotIndex: displayIndex,
        name: slot.name,
        tier: QualityTier.custom,
        backend: slot.isPurePostProcess ? QualityBackendKind.glsl : QualityBackendKind.tensorRt,
        usesUpscale: engineSpec?.usesUpscale ?? slot.usesUpscale,
        usesRife: engineSpec?.usesRife ?? slot.usesRife,
        rifeFactor: engineSpec?.rifeFactor ?? slot.maxRifeFactor,
        minResolution: engineSpec?.minResolution,
        maxResolution: engineSpec?.maxResolution,
        isExperimental: slot.isExperimental || (engineSpec?.isExperimental ?? false),
        customSlotId: slot.id,
        isPurePostProcess: slot.isPurePostProcess,
        speedPolicy: slot.speedPolicy,
      ));
    }
    if (!listEquals(qualitySlots, published)) {
      _qualitySlots.value = List.unmodifiable(published);
    }
  }

  void _publishActiveSlot([int? observedSlot]) {
    final applied = _appliedCustomSlot;
    final service = _enhancementService;
    final engineSlot = observedSlot ?? qualityEngine.activeSlot;
    final customActive = !_comparingOriginal && applied != null &&
        (_seriesSlotOverrideRef == applied.id || service?.effectiveCustomSlotId == applied.id) &&
        (applied.isPurePostProcess
            ? engineSlot == 0 : service?.physicalIndexForCustomSlot(applied.id) == engineSlot);
    _activeCustomSlotId.value = customActive ? applied.id : null;
    _activeSlotState.value = customActive
        ? _customDisplayIndices[applied.id] ?? 0
        : _comparingOriginal || qualityEngine.availableSlots.any(
            (slot) => slot.slotIndex == engineSlot && slot.customSlotId != null,
          ) ? 0 : engineSlot;
  }

  Future<void> _restorePostProcess() async {
    if (_appliedCustomSlot == null) return;
    _appliedCustomSlot = null;
    await _postProcess.restoreBaseline();
  }

  Future<void> _syncCustomPlayback() async {
    final service = _enhancementService;
    final custom = service?.preferences.activeCustomSlot;
    if (!_comparingOriginal && custom != null &&
        service?.effectiveCustomSlotId == custom.id &&
        (custom.isPurePostProcess
            ? qualityEngine.activeSlot == 0
            : service?.physicalIndexForCustomSlot(custom.id) == qualityEngine.activeSlot)) {
      if (!identical(custom, _appliedCustomSlot)) {
        await _postProcess.apply(custom.postProcess);
        if (_disposed) return;
        _appliedCustomSlot = custom;
      }
    } else {
      await _restorePostProcess();
    }
    if (!_disposed) _publishActiveSlot();
  }

  void _syncFilterFailure({bool checkForFailure = false}) {
    if (!_disposed && (checkForFailure || _filterFailed.value)) {
      _filterFailed.value = qualityEngine.isFilterFailed;
      if (_filterFailed.value && qualityEngine.activeSlot == 0 &&
          _appliedCustomSlot?.isPurePostProcess != true && !_comparingOriginal) {
        _publishActiveSlot(0);
        final target = _lastRequestedSlot;
        statusNotifier.value = _buildUpdatedEnhancementStatus(
          activation: EnhancementActivation.blocked,
          requestedPreset: target != null && target > 0
              ? _presetForSlotSpec(_slotSpec(target))
              : statusNotifier.value.requestedPreset,
          effectivePreset: EnhancementPreset.s0Passthrough,
          resolvedSlot: 0,
        );
      }
    }
  }

  void resetRangeRetry() {
    _enhancementRangeRetry?.cancel();
    _enhancementRangeRetry = null;
    _enhancementRangeRetryAttempt = 0;
  }

  // Hold nvdec before a slot command or filter rebuild can start using CUDA.
  Future<T?> _withEnhancementHwdec<T>(
    bool mayActivate,
    Future<T> Function() action, {
    bool Function()? isCurrent,
  }) async {
    if (_disposed) return null;
    _qualityTransitions++;
    if (mayActivate) _enhancementHwdecLocks++;
    try {
      if (mayActivate) await _applyHwdecPolicy();
      if (_disposed || isCurrent?.call() == false) return null;
      return await action();
    } finally {
      if (mayActivate) _enhancementHwdecLocks--;
      try {
        if (!_disposed) await _restoreHwdecPolicy();
      } finally {
        _qualityTransitions--;
      }
    }
  }

  Future<QualitySwitchResult?> switchEngineSlot(
    int slot, {
    bool Function()? isCurrent,
  }) async {
    if (_enhancementService?.isUnavailablePhysicalSlot(slot) == true) {
      return QualitySwitchResult(targetSlot: slot, succeeded: false, elapsedMs: 0);
    }
    if (slot == 0) await _restorePostProcess();
    var result = await _withEnhancementHwdec(
      slot != 0,
      () {
        _lastRequestedSlot = slot;
        SessionEvents.request(slot);
        final engine = qualityEngine;
        if (engine is AnimeJaNaiQualityEngine && isCurrent != null) {
          return engine.switchSlotIfCurrent(slot, isCurrent);
        }
        return engine.switchSlot(slot);
      },
      isCurrent: isCurrent,
    );
    if (_disposed || isCurrent?.call() == false) return null;
    // A disable can arrive while the hardware decode policy is restored.
    if (result != null && result.succeeded && slot != 0 &&
        qualityEngine.isFilterFailed) {
      result = QualitySwitchResult(
        targetSlot: slot,
        succeeded: false,
        elapsedMs: result.elapsedMs,
        errorMessage: 'AnimeJaNai filter disabled',
      );
    }
    if (result != null) {
      SessionEvents.switched(
        slot,
        ok: result.succeeded,
        rebuilt: result.rebuiltFilterChain,
        elapsedMs: result.elapsedMs,
      );
    }
    if (result != null && result.succeeded) {
      _lastSwitchMs = result.elapsedMs;
      if (result.rebuiltFilterChain) _rebuiltSwitches++;
      _publishActiveSlot(result.targetSlot);
    } else if (result != null) {
      _failedSwitches++;
      _recordGpuError('aji', result.errorMessage ?? '');
    }
    _syncFilterFailure(checkForFailure: result?.succeeded == false);
    return result;
  }

  bool get hasSeriesSlotOverride => _seriesSlotOverrideRef != null;

  bool get controlsMediaOpen {
    if (_seriesSlotOverrideRef != null) return true;
    final preferences = _enhancementService?.preferences;
    return preferences != null &&
        (_needsGlobalSlotRestore || preferences.enabled || preferences.activeCustomSlot != null);
  }

  /// Ephemerally applies a per-series [slotRef] override for the active media
  /// session without modifying global `VelaEnhancementStore` preferences.
  Future<void> applySeriesSlotOverride(
    String? slotRef,
    int generation, {
    bool applyNow = true,
  }) async {
    if (_disposed) return;
    final normalized = slotRef?.trim();
    final next = (normalized == null || normalized.isEmpty) ? null : normalized;
    final previous = _seriesSlotOverrideRef;
    _seriesSlotOverrideRef = next;
    if (next != null) {
      _needsGlobalSlotRestore = false;
    } else if (previous != null) {
      _needsGlobalSlotRestore = true;
    }
    if (!applyNow) return;
    final session = _readMediaSession();
    if (session.generation != generation || !session.visible || session.item == null) {
      return;
    }
    if (next == null) {
      if (_needsGlobalSlotRestore) {
        _needsGlobalSlotRestore = false;
        await _restoreGlobalSlotAfterSeriesOverride(generation, session.item!);
      }
      return;
    }
    await _applySeriesSlotOverrideRange(
      overrideRef: next,
      generation: generation,
      item: session.item!,
      retry: false,
    );
  }

  /// Clears any active per-series slot override, optionally restoring the
  /// global baseline slot when media is still open.
  Future<void> clearSeriesSlotOverride({bool restoreGlobal = false}) async {
    final hadOverride = _seriesSlotOverrideRef != null;
    _seriesSlotOverrideRef = null;
    if (_disposed || !hadOverride || !restoreGlobal) return;
    final session = _readMediaSession();
    if (!session.visible || session.item == null) return;
    await _restoreGlobalSlotAfterSeriesOverride(session.generation, session.item!);
  }

  Future<void> _restoreGlobalSlotAfterSeriesOverride(
    int generation,
    MediaItem item,
  ) async {
    if (_isStaleEnhancementProbe(generation, item)) return;
    await _restorePostProcess();
    if (_isStaleEnhancementProbe(generation, item)) return;
    final service = _enhancementService;
    if (service != null) {
      _needsGlobalSlotRestore = true;
      await _applyMediaRange(retry: false);
      return;
    }
    if (activeSlot != _globalBaselineSlot) {
      await switchEngineSlot(
        _globalBaselineSlot,
        isCurrent: () => !_isStaleEnhancementProbe(generation, item),
      );
      if (!_isStaleEnhancementProbe(generation, item)) {
        _enforceSpeedLock();
      }
    }
  }

  void clearFilterFailure() {
    final engine = qualityEngine;
    if (engine is AnimeJaNaiQualityEngine) engine.clearFilterFailure();
    _syncFilterFailure();
  }

  Future<void> restoreLegacySlotAfterOpen(int? slot, int generation) async {
    bool isCurrent() => !_disposed && _readMediaSession().generation == generation;
    final target = slot ?? activeSlot;
    if (target != 0) {
      final range = await _readSourceRange();
      if (!isCurrent()) return;
      if (!range.unknown &&
          EnhancementRangePolicy.evaluate(
            width: range.width,
            height: range.height,
            fps: range.fps,
          ) == EnhancementRangeStatus.outOfRange) {
        await _bypassOutOfRangeEnhancement(
          requestedPreset: slot == null ? null : _presetForSlotSpec(_slotSpec(target)),
        );
        return;
      }
    }
    if (slot != null && slot != activeSlot) {
      await switchEngineSlot(slot, isCurrent: isCurrent);
    } else {
      final engine = qualityEngine;
      if (engine is AnimeJaNaiQualityEngine) await engine.reassertAfterMediaOpen();
    }
  }

  QualitySlotSpec _slotSpec(int index) => qualitySlots.firstWhere(
    (slot) => slot.slotIndex == index,
    orElse: () => activeSlotSpec,
  );

  bool handleBackendLog(BackendLogEntry entry) {
    if (_disposed) return false;
    final lost = AnimeJaNaiQualityEngine.reportsLostCudaContext(entry);
    _recordGpuError(entry.prefix, entry.message, contextLost: lost);
    if (!_restartWarningShown && lost) {
      _restartWarningShown = true;
      _publishToast(
        '画质增强已暂停',
        subtitle: AnimeJaNaiQualityEngine.restartMessage,
        duration: const Duration(seconds: 8),
        kind: VelaToastKind.error,
      );
    }
    if (MpvPostProcessManager.isShaderRendererFailure(entry)) return true;
    if (entry.prefix == 'vf' &&
        entry.message.startsWith('Disabling filter aji because it has failed')) {
      _disabledEvents++;
      _syncFilterFailure(checkForFailure: true);
      unawaited(_handleAjiFilterDisabled());
      return true;
    }
    if (_enhancementService != null &&
        entry.message.toLowerCase().contains('no chains activated')) {
      unawaited(_handleEnhancementLog(entry));
      return true;
    }
    return false;
  }

  Future<void> reloadPreferences() async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    await service.reloadPreferences();
    if (_disposed) return;
    // Menu slots are derived from the newly published custom preferences.
    _publishEnhancementStatus(service.status);
    await _syncQualityStateFromEngine();
  }

  Future<void> refreshAfterManagedInstall() async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      service.refreshAfterManagedInstall,
    );
    if (_disposed) return;
    await _syncQualityStateFromEngine();
    _publishEnhancementStatus(service.status);
  }

  Future<void> prepareForManagedUninstall() async {
    if (_disposed) return;
    await _withEnhancementHwdec(false, () async {
      await _enhancementService?.prepareForManagedUninstall();
    });
  }

  Future<void> refreshRecommendation(PlaybackTelemetry telemetry) async {
    final recommendation = await qualityEngine.recommendSlotForDevice(
      sourceWidth: telemetry.outputWidth > 0 ? telemetry.outputWidth : 1920,
      sourceHeight: telemetry.outputHeight > 0 ? telemetry.outputHeight : 1080,
      sourceFps: 23.976,
    );
    if (!_disposed) _recommendation = recommendation;
  }

  Future<void> initialize(
    QualityRuntimeConfig? fallbackConfig,
    List<GpuAdapterInfo> gpuAdapters,
  ) async {
    if (_disposed) return;
    final enhancement = _enhancementService;
    QualityRuntimeConfig? qualityConfig;
    if (enhancement != null) {
      await enhancement.load();
      if (_disposed) return;
      _syncCustomPreferences();
      // `queryGpuAdapters` only exists on the real Win32 host; keep any
      // adapter list injected before `initialize` (tests / headless).
      if (gpuAdapters.isNotEmpty) {
        enhancement.updateGpuAdapters(gpuAdapters);
      }
      // BYOR-bound runtime wins over the legacy `vela_runtime.json` root;
      // the old config stays untouched and keeps serving danmu_api.
      qualityConfig = await enhancement.prepareRuntimeConfig(
        fallbackConfig: fallbackConfig,
      );
      if (_disposed) return;
    } else {
      qualityConfig = fallbackConfig;
    }
    if (qualityConfig != null) {
      final slots = await qualityEngine.loadProfile(qualityConfig);
      if (_disposed) return;
      _publishQualitySlots(slots);
      final engine = qualityEngine;
      if (engine is AnimeJaNaiQualityEngine &&
          qualityConfig.ajiDllPath.isNotEmpty &&
          File(qualityConfig.ajiDllPath).existsSync()) {
        await engine.attachInitialFilter(initialSlot: 0);
        if (_disposed) return;
      }
    }
    if (enhancement != null) {
      await _withEnhancementHwdec(
        _mayActivateEnhancement(enhancement),
        enhancement.refreshPreflight,
      );
      if (_disposed) return;
      _publishEnhancementStatus(enhancement.status);
      await _syncQualityStateFromEngine();
    }
    final installer = _enhancementInstaller;
    if (installer != null) {
      await installer.initialize();
      if (_disposed) return;
      _syncEnhancementDownloadState();
      _syncManagedRuntimeState();
    }
    _syncFilterFailure();
  }

  Future<void> switchQualitySlot(int slotIndex, {bool shortcut = true}) =>
      _switchQualitySlot(slotIndex, shortcut: shortcut);

  Future<void> _switchQualitySlot(
    int slotIndex, {
    required bool shortcut,
    bool temporary = false,
  }) async {
    final service = _enhancementService;
    if (shortcut && slotIndex >= 4 && slotIndex <= 8 &&
        slotIndex - 4 < _customSlots.value.length) {
      await selectCustomSlot(_customSlots.value[slotIndex - 4].id);
      return;
    }
    final customId = _customDisplayIndices.keys
        .where((id) => _customDisplayIndices[id] == slotIndex).firstOrNull;
    if (customId != null) {
      await selectCustomSlot(customId);
      return;
    }
    if (_disposed || (busy && _pendingQualityWork == null)) return;
    // A queued hot switch may complete long after the next key arrives.
    // Keep the first isolated action immediate. Within a burst let the
    // latest target settle before issuing another native command.
    final generation = _readMediaSession().generation;
    final selection = ++_manualSelection;
    bool isCurrent() => !_disposed && selection == _manualSelection &&
        generation == _readMediaSession().generation;
    const quiet = Duration(milliseconds: 175);
    final previous = _lastManualInput;
    final repeated = previous != null && previous.elapsed < quiet;
    final input = _lastManualInput = Stopwatch()..start();
    // The existing busy indicator is driven immediately by _runQualityWork.
    _setStatusMessage('正在切换画质…');
    await _runQualityWork<void>(() async {
      if (!isCurrent()) return;
      if (repeated && qualityEngine is AnimeJaNaiQualityEngine) {
        final remaining = quiet - input.elapsed;
        if (remaining > Duration.zero) await Future<void>.delayed(remaining);
        if (!isCurrent()) return;
      }
      final requested = shortcut && slotIndex >= 1 && slotIndex <= 3
          ? EnhancementPreset.values[slotIndex] : null;
      if (requested != null) {
        slotIndex = service?.physicalIndexForPreset(requested) ?? slotIndex;
      }
      if (service != null &&
          ((requested != null && service.isUnavailablePreset(requested)) ||
              service.isUnavailablePhysicalSlot(slotIndex))) {
        const text = '所选模型不可用，请检查档位绑定或修复增强组件';
        _setStatusMessage(text);
        _publishToast('无法切换画质', subtitle: text, kind: VelaToastKind.warning);
        return;
      }
      if (!temporary && service == null && _seriesSlotOverrideRef == null) {
        _globalBaselineSlot = slotIndex;
      }
      await _prepareManualSwitch();
      if (!isCurrent()) return;
      if (!temporary && service?.preferences.activeCustomSlotId != null) {
        await service!.setPreset(EnhancementPreset.s0Passthrough);
        if (_disposed) return;
        await _syncQualityStateFromEngine();
      }
      if (!isCurrent()) return;
      if (slotIndex != 0) {
        final range = await _readSourceRange();
        if (!isCurrent()) return;
        if (!range.unknown) {
          final rangeStatus = EnhancementRangePolicy.evaluate(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (rangeStatus == EnhancementRangeStatus.outOfRange) {
            final requestedPreset = _presetForSlotSpec(_slotSpec(slotIndex));
            await _bypassOutOfRangeEnhancement(
              requestedPreset: requestedPreset,
            );
            if (!isCurrent()) return;
            _publishToast(
              EnhancementStatus.sourceOutOfRangeMessage,
              subtitle:
                  '${range.width}×${range.height} @ ${range.fps.toStringAsFixed(1)} fps（支持短边 540–1080 且 ≤31 fps）',
              kind: VelaToastKind.warning,
            );
            _enforceSpeedLock();
            final bypassBackend = _playerBackend;
            if (bypassBackend is LibmpvPlanBPlayerBackend) {
              await bypassBackend.pollTelemetry();
            }
            return;
          }
        }
      }
      // A failed command may keep the original workshop slot mounted. Reconcile
      // post-processing with the actual slot, never the unconfirmed target.
      final reconcileWorkshop = _appliedCustomSlot != null;
      final QualitySwitchResult? result;
      try {
        result = await switchEngineSlot(slotIndex, isCurrent: isCurrent);
      } finally {
        if (reconcileWorkshop && isCurrent()) await _syncCustomPlayback();
      }
      if (result == null || !isCurrent()) return;
      _lastSwitchMs = result.elapsedMs;
      if (result.succeeded) {
        final spec = activeSlotSpec;
        final primaryLabel = qualitySlotPrimaryLabel(spec);
        _publishToast(
          '已切换画质：$primaryLabel',
          subtitle:
              '${input.elapsedMilliseconds} ms${result.rebuiltFilterChain ? " · 已自愈重建" : ""}',
          kind: VelaToastKind.success,
        );
        if (activeSlot != 0) {
          final preset = _presetForSlotSpec(spec);
          statusNotifier.value = _buildUpdatedEnhancementStatus(
            activation: EnhancementActivation.active,
            requestedPreset: preset,
            effectivePreset: preset,
            resolvedSlot: activeSlot,
          );
        } else {
          statusNotifier.value = _buildUpdatedEnhancementStatus(
            activation: EnhancementActivation.ready,
            requestedPreset: EnhancementPreset.s0Passthrough,
            effectivePreset: EnhancementPreset.s0Passthrough,
            resolvedSlot: 0,
          );
        }
        // Explicit user switch: converge to 1.0x if the new slot locks speed
        // and announce once (the lock toast supersedes the switch toast).
        _enforceSpeedLock(announce: true);
        await _persistWatchProgress();
      } else {
        _publishToast(
          '无法切换画质',
          subtitle: result.errorMessage == AnimeJaNaiQualityEngine.restartMessage
              ? AnimeJaNaiQualityEngine.restartMessage
              : '请检查画质增强组件后重试',
          kind: VelaToastKind.error,
        );
      }
      final backend = _playerBackend;
      if (backend is LibmpvPlanBPlayerBackend) {
        await backend.pollTelemetry();
      }
    }, manualSwitch: true);
  }

  Future<void> saveCustomSlot(CustomEnhancementSlot slot) =>
      _runWorkshop((service) => service.saveCustomSlot(slot),
        mayActivate: (service) => slot.id == service.preferences.activeCustomSlotId
            ? _mayActivateCustomAiSlot(slot, service.rangeStatus)
            : _mayActivateEnhancement(service));

  Future<CustomEnhancementSlot?> cloneToCustomSlot({
    String? fromCustomSlotId,
    EnhancementPreset? fromBuiltInPreset,
  }) => _runWorkshop<CustomEnhancementSlot?>((service) => service.cloneToCustomSlot(
    fromCustomSlotId: fromCustomSlotId,
    fromBuiltInPreset: fromBuiltInPreset,
  ));

  Future<void> reorderCustomSlots(int oldIndex, int newIndex) =>
      _runWorkshop((service) => service.reorderCustomSlots(oldIndex, newIndex));

  Future<void> deleteCustomSlot(String id) =>
      _runWorkshop((service) async {
        if (service.preferences.activeCustomSlotId == id) await _prepareManualSwitch();
        if (!_disposed) await service.deleteCustomSlot(id);
      },
        mayActivate: (service) => service.preferences.activeCustomSlotId != id &&
            _mayActivateEnhancement(service));

  Future<void> updateGlobalEngineOverrides(GlobalEngineOverrides overrides) =>
      _runWorkshop((service) => service.updateGlobalEngineOverrides(overrides));

  List<String> discoverAvailableUpscaleModels() =>
      _enhancementService?.discoverAvailableUpscaleModels() ?? const [];

  List<String> discoverAvailableRifeModels() =>
      _enhancementService?.discoverAvailableRifeModels() ?? const [];

  Future<void> selectCustomSlot(String id) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    resetRangeRetry();
    final selection = ++_manualSelection;
    final session = _readMediaSession();
    CustomEnhancementSlot? slot;
    EnhancementRangeStatus? sourceRange;
    bool isCurrent() => !_disposed && selection == _manualSelection &&
        _readMediaSession().generation == session.generation;
    await _runWorkshop(
      (service) => service.selectCustomSlot(id, sourceRange: sourceRange),
      manualSwitch: true,
      prepare: () async {
        if (!isCurrent()) return false;
        await _prepareManualSwitch();
        if (!isCurrent()) return false;
        slot = service.preferences.customSlots.where((slot) => slot.id == id).firstOrNull;
        if (session.visible && slot?.requiresAiRuntime == true) {
          final range = await _readSourceRange();
          sourceRange = EnhancementRangePolicy.evaluate(
            width: range.width, height: range.height, fps: range.fps,
          );
        }
        return isCurrent();
      },
      mayActivate: (service) => _mayActivateCustomAiSlot(slot, sourceRange ?? service.rangeStatus),
    );
    if (!isCurrent()) return;
    final item = session.item;
    if (slot?.requiresAiRuntime == true && slot?.unlockRangeEnvelope != true &&
        sourceRange == EnhancementRangeStatus.unknown && item != null) {
      _scheduleEnhancementRangeRetry(session.generation, item);
    }
    if (_activeCustomSlotId.value == id) await _persistWatchProgress();
  }

  Future<T?> _runWorkshop<T>(
    Future<T> Function(VelaEnhancementService) action, {
    bool manualSwitch = false,
    Future<bool> Function()? prepare,
    bool Function(VelaEnhancementService)? mayActivate,
  }) {
    final service = _enhancementService;
    if (_disposed || service == null) return Future<T?>.value();
    return _runQualityWork<T>(() async {
      if (prepare != null && !await prepare()) return null;
      final result = await _withEnhancementHwdec(
        mayActivate?.call(service) ?? _mayActivateEnhancement(service),
        () => action(service),
      );
      if (_disposed) return result;
      _publishEnhancementStatus(service.status);
      await _syncQualityStateFromEngine();
      if (!_disposed) _enforceSpeedLock(announce: true);
      return result;
    }, manualSwitch: manualSwitch);
  }

  Future<T?> _runQualityWork<T>(Future<T?> Function() action, {
    bool manualSwitch = false,
  }) {
    final previous = _pendingQualityWork ?? Future<void>.value();
    final work = previous.then((_) async {
      if (_disposed) return null;
      return action();
    });
    final tail = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _pendingQualityWork = tail;
    final done = work.whenComplete(() {
      if (identical(_pendingQualityWork, tail)) {
        _pendingQualityWork = null;
        _pendingManualSwitch = null;
        if (!_disposed) _busyState.value = false;
      }
    });
    if (manualSwitch || _pendingManualSwitch != null) {
      _pendingManualSwitch = done.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    }
    _busyState.value = true;
    return done;
  }

  Future<QualitySwitchResult?> compareWithOriginal() async {
    _comparingOriginal = true;
    final result = await switchEngineSlot(0);
    if (result?.succeeded != true) _comparingOriginal = false;
    return result;
  }

  void cancelComparisonForSelection() {
    _comparingOriginal = false;
  }

  Future<QualitySwitchResult?> restoreAfterCompare(int target) async {
    final service = _enhancementService;
    final custom = service?.preferences.activeCustomSlot;
    final isCustomTarget = _customDisplayIndices.containsValue(target);
    _comparingOriginal = false;
    final series = _seriesSlotOverrideRef;
    if (series != null) {
      final resolved = _resolveSeriesSlotRef(series);
      final display = resolved.customSlot == null
          ? resolved.physicalSlot : _customDisplayIndices[series];
      if (display == target) {
        await applySeriesSlotOverride(series, _readMediaSession().generation);
        return null;
      }
    }
    if (isCustomTarget && custom != null &&
        target == _customDisplayIndices[custom.id] &&
        custom.id == service?.effectiveCustomSlotId) {
      final physical = custom.isPurePostProcess
          ? 0 : service?.physicalIndexForCustomSlot(custom.id);
      if (physical != null) {
        final result = await switchEngineSlot(physical);
        if (result?.succeeded == true) {
          await _syncCustomPlayback();
        } else if (!_disposed) {
          await service?.handleCustomFilterFailure();
          if (!_disposed && service != null) {
            _publishEnhancementStatus(service.status);
            await _syncQualityStateFromEngine();
          }
        }
        return result;
      }
    }
    if (isCustomTarget || target >= 0x10000 || custom != null) {
      _publishActiveSlot();
      return null;
    }
    return switchEngineSlot(target);
  }

  // ---------------------------------------------------------------------------
  // M5a enhancement runtime (BYOR / NVIDIA native-first)
  // ---------------------------------------------------------------------------

  /// Toggles enhancement. Disabling always converges the engine to S0.
  Future<void> setEnhancementEnabled(bool enabled) async {
    final service = _enhancementService;
    if (_disposed || service == null || (busy && _pendingManualSwitch == null)) return;
    resetRangeRetry();
    _manualSelection++;
    await _runQualityWork<void>(() async {
      if (enabled &&
          _readMediaSession().visible &&
          service.rangeStatus == EnhancementRangeStatus.unknown) {
        final range = await _readSourceRange();
        if (_disposed) return;
        if (!range.unknown) {
          await service.handleMediaOpened(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (_disposed) return;
        }
      }
      final status = await _withEnhancementHwdec(
        enabled &&
            service.preferences.preset.requiresRuntime &&
            service.rangeStatus != EnhancementRangeStatus.outOfRange,
        () => service.setEnabled(enabled),
      );
      if (_disposed || status == null) return;
      // The global preference can already be off while a legacy slot is
      // active. In that case setEnabled(false) is a no-op in the service.
      if (!enabled && qualityEngine.activeSlot != 0) {
        await switchEngineSlot(0);
        if (_disposed) return;
      }
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      _setStatusMessage(enabled ? status.headline : '增强已关闭 · 原画直通');
      _enforceSpeedLock(announce: status.isActive);
    }, manualSwitch: true);
  }

  /// Selects S0–S3 and hot-switches through the quality engine.
  Future<void> setEnhancementPreset(EnhancementPreset preset) async {
    final service = _enhancementService;
    if (_disposed || service == null || (busy && _pendingManualSwitch == null)) return;
    resetRangeRetry();
    _manualSelection++;
    await _runQualityWork<void>(() async {
      if (service.preferences.enabled &&
          preset.requiresRuntime &&
          _readMediaSession().visible &&
          service.rangeStatus == EnhancementRangeStatus.unknown) {
        final range = await _readSourceRange();
        if (_disposed) return;
        if (!range.unknown) {
          await service.handleMediaOpened(
            width: range.width,
            height: range.height,
            fps: range.fps,
          );
          if (_disposed) return;
        }
      }
      final status = await _withEnhancementHwdec(
        service.preferences.enabled &&
            preset.requiresRuntime &&
            service.rangeStatus != EnhancementRangeStatus.outOfRange,
        () => service.setPreset(preset),
      );
      if (_disposed || status == null) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      if (status.isActive) {
        _publishToast(
          '${preset.displayName} 已启用',
          subtitle: status.detail,
          kind: VelaToastKind.success,
        );
      } else if (status.isBypassed || status.needsSetup) {
        _publishToast(
          status.headline,
          subtitle: status.detail,
          kind: VelaToastKind.warning,
          duration: const Duration(seconds: 6),
        );
      }
      _enforceSpeedLock(announce: status.isActive);
    }, manualSwitch: true);
  }

  /// Opens the BYOR directory picker, binds the runtime and re-runs preflight.
  Future<void> importEnhancementRuntime() async {
    final service = _enhancementService;
    if (_disposed || busy || service == null) return;
    _busyState.value = true;
    try {
      final status = await _withEnhancementHwdec(
        _mayActivateEnhancement(service),
        service.pickAndImportRuntime,
      );
      if (_disposed || status == null) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      await _enhancementInstaller?.refreshState();
      if (_disposed) return;
      if (status.preflight.blockingItems.isEmpty) {
        _publishToast(
          '增强运行时已导入',
          subtitle: status.runtimeRootDisplay,
          kind: VelaToastKind.success,
        );
      } else {
        _publishToast(
          '增强运行时已绑定，但仍有缺件',
          subtitle: status.detail,
          kind: VelaToastKind.warning,
          duration: const Duration(seconds: 6),
        );
      }
    } finally {
      if (!_disposed) {
        _busyState.value = false;
      }
    }
  }

  /// Removes the BYOR binding and restores S0 passthrough.
  Future<void> removeEnhancementRuntime() async {
    final service = _enhancementService;
    if (_disposed || busy || service == null) return;
    _busyState.value = true;
    try {
      final status = await service.removeRuntime();
      if (_disposed) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      await _enhancementInstaller?.refreshState();
      if (_disposed) return;
      _publishToast(
        '已移除增强运行时绑定',
        subtitle: '已恢复 S0 原画直通',
        kind: VelaToastKind.info,
      );
    } finally {
      if (!_disposed) {
        _busyState.value = false;
      }
    }
  }

  /// 「一键重新检测」: re-inspects the BYOR runtime and returns the structured
  /// preflight report. Publishes through the enhancement listenables.
  Future<EnhancementPreflightResult> refreshEnhancementPreflight() async {
    final service = _enhancementService;
    if (_disposed || service == null) {
      return service?.status.preflight ?? EnhancementStatus.initial.preflight;
    }
    final result = await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      service.refreshPreflight,
    );
    if (_disposed || result == null) return service.status.preflight;
    _publishEnhancementStatus(service.status);
    await _syncQualityStateFromEngine();
    return result;
  }

  // ---------------------------------------------------------------------------
  // M5b managed runtime download, versioned store & source switching
  // ---------------------------------------------------------------------------

  Future<void> startManagedRuntimeInstall({required bool includeRife}) async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.startInstall(includeRife: includeRife);
    await _syncAfterManagedMutation(installer);
  }

  Future<void> installManagedRifeAddon() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.installRifeAddon();
    await _syncAfterManagedMutation(installer);
  }

  Future<void> pauseManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.pause();
  }

  Future<void> resumeManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.resume();
    await _syncAfterManagedMutation(installer);
  }

  Future<void> cancelManagedRuntimeDownload() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.cancel();
  }

  Future<void> switchEnhancementRuntimeSource(
    EnhancementRuntimeSource source,
  ) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    final status = await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      () => service.switchRuntimeSource(source),
    );
    if (_disposed || status == null) return;
    _publishEnhancementStatus(status);
    await _syncQualityStateFromEngine();
    _enforceSpeedLock(announce: status.isActive);
    await _enhancementInstaller?.refreshState();
  }

  Future<void> uninstallManagedRuntime() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    if (installer.onBeforeUninstall == null) {
      await prepareForManagedUninstall();
    }
    if (_disposed) return;
    await installer.uninstall();
    if (_disposed) return;
    final service = _enhancementService;
    if (service != null) {
      _publishEnhancementStatus(service.status);
      await _syncQualityStateFromEngine();
    }
  }

  Future<void> clearEnhancementDownloadCache() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return;
    await installer.clearCache();
  }

  Future<ManagedRootChangeResult?> changeManagedRuntimeRoot() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return null;
    final result = await installer.pickAndChangeManagedRoot();
    if (_disposed || result.cancelled) return result;
    await _syncAfterManagedRootChange(result);
    return result;
  }

  Future<ManagedRootChangeResult?> resetManagedRuntimeRootToDefault() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return null;
    final result = await installer.resetManagedRootToDefault();
    if (_disposed) return result;
    await _syncAfterManagedRootChange(result);
    return result;
  }

  Future<ManagedRootChangeResult?> uninstallPreviousManagedRuntime() async {
    final installer = _enhancementInstaller;
    if (_disposed || installer == null) return null;
    final result = await installer.uninstallPreviousManagedRoot();
    if (_disposed) return result;
    _publishToast(
      result.changed ? '已清理旧目录官方组件' : '旧目录清理提示',
      subtitle: result.message,
      kind: result.changed ? VelaToastKind.success : VelaToastKind.info,
    );
    return result;
  }

  Future<void> _syncAfterManagedRootChange(ManagedRootChangeResult result) async {
    if (_disposed) return;
    final service = _enhancementService;
    if (service != null) {
      _publishEnhancementStatus(service.status);
      await _syncQualityStateFromEngine();
      _enforceSpeedLock(announce: service.status.isActive);
    }
    if (result.changed) {
      _publishToast(
        result.reusedExistingInstall
            ? '已切换官方组件保存位置'
            : '已更改官方组件保存位置',
        subtitle: result.message,
        kind: VelaToastKind.success,
      );
    } else if (result.message.isNotEmpty) {
      _publishToast(
        '无法更改保存位置',
        subtitle: result.message,
        kind: VelaToastKind.warning,
      );
    }
  }

  Future<void> setEnhancementProxyOverride(String rawProxy) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    final status = await service.setProxyOverride(rawProxy);
    if (_disposed) return;
    _publishEnhancementStatus(status);
    await _enhancementInstaller?.refreshState();
  }

  /// Binds a configurable enhancement card ([slot]) to [optionId] (`null`
  /// restores the runtime default) without rebuilding the playback stage.
  Future<void> setSlotBinding(
    EnhancementConfigurableSlot slot,
    String? optionId,
  ) async {
    final service = _enhancementService;
    if (_disposed || service == null) return;
    await _withEnhancementHwdec(
      _mayActivateEnhancement(service),
      () => service.setSlotBinding(slot, optionId),
    );
    if (_disposed) return;
    await _syncQualityStateFromEngine();
    final status = service.status;
    _publishEnhancementStatus(status);
    _enforceSpeedLock(announce: status.isActive);
  }

  Future<void> _syncAfterManagedMutation(
    EnhancementInstallerService installer,
  ) async {
    if (_disposed) return;
    final service = _enhancementService;
    if (service == null) return;
    if (installer.downloadState.value.phase ==
            EnhancementDownloadPhase.completed &&
        installer.onInstallActivated == null) {
      await _withEnhancementHwdec(
        _mayActivateEnhancement(service),
        service.refreshAfterManagedInstall,
      );
    }
    if (_disposed) return;
    _publishEnhancementStatus(service.status);
    await _syncQualityStateFromEngine();
    await installer.refreshState();
  }

  void _syncEnhancementDownloadState() {
    if (_disposed) return;
    final installer = _enhancementInstaller;
    if (installer != null) {
      downloadStateNotifier.value = installer.downloadState.value;
    }
  }

  void _syncManagedRuntimeState() {
    if (_disposed) return;
    final installer = _enhancementInstaller;
    if (installer != null) {
      managedRuntimeNotifier.value = installer.runtimeState.value;
    }
  }

  void _publishEnhancementStatus(EnhancementStatus status) {
    if (_disposed) return;
    _syncCustomPreferences();
    statusNotifier.value = status;
  }

  Future<void> _syncQualityStateFromEngine() async {
    if (_disposed) return;
    _publishQualitySlots(qualityEngine.availableSlots);
    await _syncCustomPlayback();
    _syncFilterFailure();
  }

  bool _mayActivateEnhancement(VelaEnhancementService service) {
    final preferences = service.preferences;
    final custom = preferences.activeCustomSlot;
    return custom == null
        ? preferences.enabled && preferences.preset.requiresRuntime
        : _mayActivateCustomAiSlot(custom, service.rangeStatus);
  }

  bool _mayActivateCustomAiSlot(
    CustomEnhancementSlot? slot,
    EnhancementRangeStatus range,
  ) => slot != null && slot.requiresAiRuntime &&
      (slot.unlockRangeEnvelope || range != EnhancementRangeStatus.outOfRange);

  /// Maps a slot's semantic tier (falling back to capability flags for custom
  /// slots) to the equivalent [EnhancementPreset].
  EnhancementPreset _presetForSlotSpec(QualitySlotSpec spec) {
    if (spec.slotIndex == 0 || (!spec.usesUpscale && !spec.usesRife)) {
      return EnhancementPreset.s0Passthrough;
    }
    return switch (spec.tier) {
      QualityTier.flagship => EnhancementPreset.s1UpscaleRife,
      QualityTier.upscaleOnly => EnhancementPreset.s2AjiBalanced,
      QualityTier.interpolationOnly => EnhancementPreset.s3RifeOnly,
      _ when spec.usesUpscale && spec.usesRife =>
        EnhancementPreset.s1UpscaleRife,
      _ when spec.usesRife => EnhancementPreset.s3RifeOnly,
      _ => EnhancementPreset.s2AjiBalanced,
    };
  }

  /// Builds an updated [EnhancementStatus] preserving the runtime/preflight
  /// facts of the current status while overriding the activation outcome.
  EnhancementStatus _buildUpdatedEnhancementStatus({
    required EnhancementActivation activation,
    required EnhancementPreset requestedPreset,
    required EnhancementPreset effectivePreset,
    required int resolvedSlot,
    EnhancementBypassReason? bypassReason,
  }) {
    final current = statusNotifier.value;
    return EnhancementStatus(
      enabled: activation != EnhancementActivation.disabled,
      requestedPreset: requestedPreset,
      effectivePreset: effectivePreset,
      activation: activation,
      gpuTier: current.gpuTier,
      runtimeSource: current.runtimeSource,
      gpuLabel: current.gpuLabel,
      runtimeRootDisplay: current.runtimeRootDisplay,
      preflight: current.preflight,
      resolvedSlot: resolvedSlot,
      bypassReason: bypassReason,
    );
  }

  /// Converges the engine to S0 and publishes a bypassed status when an active
  /// enhancement slot cannot be supported by an out-of-range source.
  Future<void> _bypassOutOfRangeEnhancement({
    EnhancementPreset? requestedPreset,
  }) async {
    final service = _enhancementService;
    if (service != null && _mayActivateEnhancement(service)) {
      final status = await _withEnhancementHwdec(
        false,
        service.bypassOutOfRange,
      );
      if (_disposed || status == null) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      return;
    }
    final preset = requestedPreset ?? _presetForSlotSpec(activeSlotSpec);
    await switchEngineSlot(0);
    if (_disposed) return;
    statusNotifier.value = _buildUpdatedEnhancementStatus(
      activation: EnhancementActivation.bypassed,
      requestedPreset: preset,
      effectivePreset: EnhancementPreset.s0Passthrough,
      resolvedSlot: 0,
      bypassReason: EnhancementBypassReason.sourceOutOfRange,
    );
  }

  /// Applies the source envelope right after `open` and hot-mounts the
  /// requested preset when the source fits. Silent: no toasts on any open
  /// path, and status flips only touch the enhancement ValueNotifier.
  Future<void> applyAfterOpen() => _applyMediaRange(retry: false);

  bool _isStaleEnhancementProbe(int generation, MediaItem item) {
    return _disposed ||
        generation != _readMediaSession().generation ||
        !identical(_readMediaSession().item, item);
  }

  static const List<int> _rangeRetryDelaysMs = <int>[600, 800, 1000, 1500];

  void _scheduleEnhancementRangeRetry(int generation, MediaItem item) {
    _enhancementRangeRetry?.cancel();
    if (_disposed || _enhancementRangeRetryAttempt >= _rangeRetryDelaysMs.length) return;
    final delayMs = _rangeRetryDelaysMs[_enhancementRangeRetryAttempt++];
    final selection = _manualSelection;
    final series = _seriesSlotOverrideRef;
    _enhancementRangeRetry = Timer(Duration(milliseconds: delayMs), () {
      _enhancementRangeRetry = null;
      if (selection == _manualSelection && series == _seriesSlotOverrideRef &&
          !_isStaleEnhancementProbe(generation, item)) {
        unawaited(_applyMediaRange(retry: true));
      }
    });
  }

  Future<void> _applyMediaRange({required bool retry}) async {
    final service = _enhancementService;
    if (_disposed) return;
    final item = _readMediaSession().item;
    if (item == null) return;
    final generation = _readMediaSession().generation;
    final seriesOverride = _seriesSlotOverrideRef;
    if (seriesOverride != null) {
      _needsGlobalSlotRestore = false;
      await _applySeriesSlotOverrideRange(
        overrideRef: seriesOverride,
        generation: generation,
        item: item,
        retry: retry,
      );
      return;
    }
    if (service == null) {
      if (_needsGlobalSlotRestore) {
        _needsGlobalSlotRestore = false;
        await _restoreGlobalSlotAfterSeriesOverride(generation, item);
      }
      return;
    }
    final hadSeriesRestore = _needsGlobalSlotRestore;
    _needsGlobalSlotRestore = false;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    if (retry && range.unknown) {
      if (hadSeriesRestore) _needsGlobalSlotRestore = true;
      _scheduleEnhancementRangeRetry(generation, item);
      return;
    }
    final evaluatedRange = EnhancementRangePolicy.evaluate(
      width: range.width,
      height: range.height,
      fps: range.fps,
    );
    final custom = service.preferences.activeCustomSlot;
    final mayActivate = custom != null
        ? _mayActivateCustomAiSlot(custom, evaluatedRange)
        : _mayActivateEnhancement(service) && evaluatedRange != EnhancementRangeStatus.outOfRange;
    final status = await _withEnhancementHwdec(
      mayActivate,
      () => service.handleMediaOpened(
        width: range.width,
        height: range.height,
        fps: range.fps,
      ),
      isCurrent: () => !_isStaleEnhancementProbe(generation, item),
    );
    if (status == null || _isStaleEnhancementProbe(generation, item)) return;
    _publishEnhancementStatus(status);
    final targetSlot = status.isActive ? (status.resolvedSlot ?? 0) : 0;
    // A disabled service passively probes the source. It does not own a
    // legacy or OSD slot restored just before this call. Explicit disable
    // already clears the slot in setEnabled, and series overrides must end.
    final legacy = !hadSeriesRestore && !controlsMediaOpen &&
        !qualityEngine.isFilterFailed && qualityEngine.activeSlot != 0 &&
        evaluatedRange != EnhancementRangeStatus.outOfRange
        ? qualityEngine.availableSlots.where((spec) =>
            spec.slotIndex == qualityEngine.activeSlot &&
            spec.customSlotId == null && !spec.isExperimental).firstOrNull
        : null;
    if (legacy != null) {
      final preset = _presetForSlotSpec(legacy);
      statusNotifier.value = _buildUpdatedEnhancementStatus(
        activation: EnhancementActivation.active,
        requestedPreset: preset,
        effectivePreset: preset,
        resolvedSlot: legacy.slotIndex,
      );
    } else if ((hadSeriesRestore || (!mayActivate && qualityEngine.activeSlot != 0)) &&
        qualityEngine.activeSlot != targetSlot) {
      await switchEngineSlot(
        targetSlot,
        isCurrent: () => !_isStaleEnhancementProbe(generation, item),
      );
      if (_isStaleEnhancementProbe(generation, item)) return;
    }
    await _syncQualityStateFromEngine();
    if (custom == null && evaluatedRange == EnhancementRangeStatus.outOfRange &&
        (activeSlot != 0 || !status.isBypassed)) {
      await _bypassOutOfRangeEnhancement();
    }
    if (_isStaleEnhancementProbe(generation, item)) return;
    _enforceSpeedLock();
    if (range.unknown &&
        (custom == null || (custom.requiresAiRuntime && !custom.unlockRangeEnvelope))) {
      _scheduleEnhancementRangeRetry(generation, item);
    }
  }

  ({int? physicalSlot, CustomEnhancementSlot? customSlot}) _resolveSeriesSlotRef(
    String slotRef,
  ) {
    final service = _enhancementService;
    final customSlots = service?.preferences.customSlots ?? _customSlots.value;
    final customMatch = customSlots
        .where((slot) => slot.id == slotRef)
        .firstOrNull;
    if (customMatch != null) {
      final physical = customMatch.isPurePostProcess
          ? 0
          : service?.physicalIndexForCustomSlot(customMatch.id);
      return (physicalSlot: physical ?? 0, customSlot: customMatch);
    }
    final parsedInt = int.tryParse(slotRef);
    if (parsedInt != null && parsedInt >= 0) {
      final exists = parsedInt == 0 ||
          qualityEngine.availableSlots.any(
            (slot) => slot.slotIndex == parsedInt && !slot.isExperimental,
          );
      return (physicalSlot: exists ? parsedInt : 0, customSlot: null);
    }
    final lower = slotRef.toLowerCase();
    for (final preset in EnhancementPreset.values) {
      if (preset.name.toLowerCase() == lower ||
          preset.shortLabel.toLowerCase() == lower) {
        final resolved = service?.physicalIndexForPreset(preset) ??
            EnhancementPresetResolver.resolveSlot(
              preset: preset,
              slots: qualityEngine.availableSlots,
            ) ??
            (preset == EnhancementPreset.s0Passthrough ? 0 : null);
        return (physicalSlot: resolved ?? 0, customSlot: null);
      }
    }
    return (physicalSlot: 0, customSlot: null);
  }

  Future<void> _applySeriesSlotOverrideRange({
    required String overrideRef,
    required int generation,
    required MediaItem item,
    required bool retry,
  }) async {
    final selection = _manualSelection;
    bool current() => !_isStaleEnhancementProbe(generation, item) &&
        _seriesSlotOverrideRef == overrideRef && selection == _manualSelection;
    final resolved = _resolveSeriesSlotRef(overrideRef);
    final custom = resolved.customSlot;
    final targetSlot = resolved.physicalSlot ?? 0;
    final needsAi = custom?.requiresAiRuntime ?? (targetSlot != 0);
    final unlockEnvelope = custom?.unlockRangeEnvelope ?? false;

    final range = needsAi
        ? await _readSourceRange()
        : (width: 0, height: 0, fps: 0.0, unknown: true);
    if (!current()) return;
    if (retry && needsAi && range.unknown) {
      _scheduleEnhancementRangeRetry(generation, item);
      return;
    }

    final evaluatedRange = needsAi
        ? EnhancementRangePolicy.evaluate(
            width: range.width,
            height: range.height,
            fps: range.fps,
          )
        : EnhancementRangeStatus.unknown;
    final outOfRange =
        needsAi && !unlockEnvelope && evaluatedRange == EnhancementRangeStatus.outOfRange;

    final unavailable = _enhancementService?.isUnavailablePhysicalSlot(targetSlot) == true ||
        (custom?.requiresAiRuntime == true && targetSlot == 0);
    if (outOfRange || unavailable || targetSlot == 0 && custom == null) {
      await _restorePostProcess();
      if (!current()) return;
      if (qualityEngine.activeSlot != 0) {
        await switchEngineSlot(0, isCurrent: current);
      }
      if (!current()) return;
      _publishActiveSlot();
      final preset = outOfRange
          ? _presetForSlotSpec(_slotSpec(targetSlot))
          : EnhancementPreset.s0Passthrough;
      if (unavailable) {
        _publishToast('本剧的增强方案不可用', subtitle: '请检查模型和档位绑定，已保留原方案',
            kind: VelaToastKind.warning);
      }
      statusNotifier.value = _buildUpdatedEnhancementStatus(
        activation: unavailable ? EnhancementActivation.blocked : outOfRange
            ? EnhancementActivation.bypassed
            : EnhancementActivation.ready,
        requestedPreset: preset,
        effectivePreset: EnhancementPreset.s0Passthrough,
        resolvedSlot: 0,
        bypassReason: outOfRange ? EnhancementBypassReason.sourceOutOfRange : null,
      );
      _enforceSpeedLock();
      return;
    }

    if (qualityEngine.activeSlot != targetSlot) {
      final switched = await switchEngineSlot(targetSlot, isCurrent: current);
      if (!current()) return;
      if (switched?.succeeded != true || qualityEngine.activeSlot != targetSlot) {
        if (qualityEngine.activeSlot == 0) {
          await _restorePostProcess();
          if (current()) _publishActiveSlot();
        }
        return;
      }
    }
    if (custom != null) {
      // The manager serializes apply/restore. Publish ownership before awaiting
      // so a new media session can queue a restore behind this in-flight write.
      _appliedCustomSlot = custom;
      await _postProcess.apply(custom.postProcess);
      if (!current()) return;
      if (qualityEngine.activeSlot != targetSlot) {
        await _restorePostProcess();
        if (current()) _publishActiveSlot();
        return;
      }
      _activeCustomSlotId.value = custom.id;
      _activeSlotState.value = _customDisplayIndices[custom.id] ?? targetSlot;
      _enforceSpeedLock();
    } else {
      await _restorePostProcess();
      if (!current()) return;
      final preset = _presetForSlotSpec(_slotSpec(targetSlot));
      statusNotifier.value = _buildUpdatedEnhancementStatus(
        activation: EnhancementActivation.active,
        requestedPreset: preset,
        effectivePreset: preset,
        resolvedSlot: activeSlot,
      );
      _enforceSpeedLock();
    }

    if (needsAi && !unlockEnvelope && range.unknown) {
      _scheduleEnhancementRangeRetry(generation, item);
    }
  }

  Future<void> _handleAjiFilterDisabled() async {
    final service = _enhancementService;
    if (_disposed || !_readMediaSession().visible || service == null) return;
    // Series selection does not own or invalidate global workshop preferences.
    if (_seriesSlotOverrideRef != null &&
        _appliedCustomSlot?.id == _seriesSlotOverrideRef) {
      return;
    }
    final custom = service.preferences.activeCustomSlot;
    if (custom != null) {
      if (custom.isPurePostProcess) return;
      final status = await service.handleCustomFilterFailure();
      if (_disposed) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      return;
    }
    final item = _readMediaSession().item;
    if (item == null) return;
    final generation = _readMediaSession().generation;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    if (!range.unknown &&
        EnhancementRangePolicy.evaluate(
              width: range.width,
              height: range.height,
              fps: range.fps,
            ) ==
            EnhancementRangeStatus.outOfRange) {
      await _bypassOutOfRangeEnhancement();
      if (_isStaleEnhancementProbe(generation, item)) return;
      _enforceSpeedLock();
    }
  }

  Future<void> _handleEnhancementLog(BackendLogEntry entry) async {
    final service = _enhancementService;
    if (_disposed) return;
    if (service != null) {
      if (service.preferences.activeCustomSlot?.isPurePostProcess == true) return;
      final status = await service.handleBackendLog(entry);
      if (_disposed) return;
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      if (service.preferences.activeCustomSlot != null) return;
    }
    if (activeSlot != 0 && !statusNotifier.value.isBypassed) {
      await _bypassOutOfRangeEnhancement();
      if (_disposed) return;
      _publishToast(
        EnhancementStatus.sourceOutOfRangeMessage,
        subtitle: '检测到超分滤镜未激活链，已安全回落原画',
        kind: VelaToastKind.warning,
      );
    }
    _enforceSpeedLock();
  }

  Future<void> handleMediaClosed() async {
    final hadSeriesOverride =
        _seriesSlotOverrideRef != null || _needsGlobalSlotRestore;
    _seriesSlotOverrideRef = null;
    _needsGlobalSlotRestore = false;
    await _restorePostProcess();
    if (_disposed) return;
    final service = _enhancementService;
    if (service == null) {
      if (hadSeriesOverride && activeSlot != _globalBaselineSlot) {
        await switchEngineSlot(_globalBaselineSlot);
      }
      return;
    }
    final status = await service.handleMediaClosed();
    if (_disposed) return;
    _publishEnhancementStatus(status);
    final targetSlot = status.isActive ? (status.resolvedSlot ?? 0) : 0;
    if (hadSeriesOverride && qualityEngine.activeSlot != targetSlot) {
      await switchEngineSlot(targetSlot);
      if (_disposed) return;
      await _syncQualityStateFromEngine();
      if (_disposed) return;
      _enforceSpeedLock();
      return;
    }
    await _syncQualityStateFromEngine();
  }

  /// Reads the source envelope from mpv: `width` / `height` / `container-fps`
  /// first, then `video-params/*` / `video-params` JSON / `fps` as fallbacks.
  /// Returns `unknown: true` when the metadata is not available yet.
  Future<({int width, int height, double fps, bool unknown})>
  _readSourceRange() async {
    int parseInt(String? raw) => int.tryParse((raw ?? '').trim()) ?? 0;
    double parseDouble(String? raw) =>
        double.tryParse((raw ?? '').trim()) ?? 0;

    // Submit independent reads together. A stream may change its format
    // without a new open, so do not reuse an earlier slot's envelope.
    final source = await Future.wait([
      _playerBackend.getEngineProperty('width'),
      _playerBackend.getEngineProperty('height'),
      _playerBackend.getEngineProperty('container-fps'),
    ]);
    var width = parseInt(source[0]);
    var height = parseInt(source[1]);
    var fps = parseDouble(source[2]);

    if (width <= 0) {
      width = parseInt(await _playerBackend.getEngineProperty('video-params/w'));
    }
    if (height <= 0) {
      height = parseInt(await _playerBackend.getEngineProperty('video-params/h'));
    }

    if (width <= 0 || height <= 0 || fps <= 0) {
      final raw = await _playerBackend.getEngineProperty('video-params');
      if (raw != null && raw.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            if (width <= 0) width = _jsonNumber(decoded['w']).toInt();
            if (height <= 0) height = _jsonNumber(decoded['h']).toInt();
            if (fps <= 0) {
              fps = _jsonNumber(decoded['container-fps']);
              if (fps <= 0) fps = _jsonNumber(decoded['fps']);
            }
          }
        } catch (_) {
          // Malformed video-params: treat as unknown below.
        }
      }
    }

    if (fps <= 0) {
      fps = parseDouble(await _playerBackend.getEngineProperty('fps'));
    }
    if (fps <= 0 && qualityEngine.activeSlot == 0) {
      fps = parseDouble(
        await _playerBackend.getEngineProperty('estimated-vf-fps'),
      );
    }

    return (
      width: width,
      height: height,
      fps: fps,
      unknown: width <= 0 || height <= 0 || fps <= 0,
    );
  }

  static double _jsonNumber(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim()) ?? 0;
    return 0;
  }

  String redactDiagnostics(String raw) {
    final service = _enhancementService;
    if (service == null) return raw;
    return service.sanitizeForDiagnostics(raw);
  }

  String formatDiagnostics() {
    final status = statusNotifier.value;
    final service = _enhancementService;
    final overlay = service == null
        ? 'n/a'
        : '${VelaDataDir.current().displayPath}/vela_enhancement.conf';
    final buf = StringBuffer()
      ..writeln(filterDiagnostics)
      ..writeln('enhancementEnabled: ${status.enabled}')
      ..writeln(
        'enhancementPreset: ${status.requestedPreset.name} '
        '(${status.requestedPreset.shortLabel})',
      )
      ..writeln('enhancementActivation: ${status.activation.name}')
      ..writeln(
        'enhancementEffective: ${status.effectivePreset.shortLabel} · '
        'slot=${status.resolvedSlot ?? 'n/a'}',
      )
      ..writeln(
        'enhancementGpu: '
        '${status.gpuLabel.isEmpty ? 'n/a' : status.gpuLabel} · '
        'tier=${status.gpuTier.name}',
      )
      ..writeln(
        'enhancementRuntime: '
        '${status.runtimeRootDisplay.isEmpty ? '未绑定' : status.runtimeRootDisplay}',
      )
      ..writeln('enhancementSource: ${status.runtimeSource.name}')
      ..writeln('enhancementOverlay: $overlay')
      ..writeln(
        'enhancementPreflight: '
        '${redactDiagnostics(status.preflight.summary)}',
      )
      ..writeln('enhancementDetail: ${redactDiagnostics(status.detail)}');
    for (final warning in _postProcess.warnings) {
      buf.writeln('postProcessWarning: ${warning.property} ${warning.reason}'
          '${warning.shaderIndex == null ? '' : ' index=${warning.shaderIndex}'}');
    }
    final installer = _enhancementInstaller;
    if (installer != null) {
      buf
        ..writeln(
          'enhancementProxyMode: ${installer.lastResolvedProxyMode.name}',
        )
        ..writeln(
          'managedRuntimeKind: ${managedRuntimeNotifier.value.kind.name}',
        );
    }
    return buf.toString();
  }

  int? resumeSlotFor(RecentWatchEntry entry) {
    final requestedSlot = entry.lastSlot;
    final resumeSlot = resolveResumeSlot(
      requestedSlot,
      qualityEngine.availableSlots,
    );
    if (shouldAnnounceExperimentalResumeFallback(
      resolvedSlot: resumeSlot,
      requestedSlot: requestedSlot,
      activeSlot: qualityEngine.activeSlot,
    )) {
      _publishToast(
        '实验槽位不会自动恢复',
        subtitle: '保持当前画质档位',
        kind: VelaToastKind.info,
      );
    }
    if (shouldAnnounceUnknownResumeFallback(
      resolvedSlot: resumeSlot,
      requestedSlot: requestedSlot,
      activeSlot: qualityEngine.activeSlot,
    )) {
      _publishToast(
        '记录的画质槽位不可用',
        subtitle: '已回落 S0 原画直通',
        kind: VelaToastKind.info,
      );
    }
    return resumeSlot;
  }

  /// Restores progress and the recorded quality slot from the unique exact
  /// episode match when the opened path has no history of its own. Runs only
  /// until the user seeks, so a fast manual seek always wins over inheritance.
  Future<void> restoreInheritedSlot(RecentWatchEntry entry, int generation) async {
    final slot = resumeSlotFor(entry);
    if (slot != null && slot != activeSlot && !controlsMediaOpen) {
      await restoreLegacySlotAfterOpen(slot, generation);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    resetRangeRetry();
    unawaited(_slotSubscription?.cancel());
    _enhancementService?.availableChainOptionsNotifier.removeListener(_syncChainOptions);
    _enhancementService?.slotBindingsNotifier.removeListener(_syncSlotBindings);
    _enhancementInstaller?.downloadState.removeListener(_syncEnhancementDownloadState);
    _enhancementInstaller?.runtimeState.removeListener(_syncManagedRuntimeState);
    _enhancementInstaller?.dispose();
    _postProcess.dispose();
    statusNotifier.dispose();
    downloadStateNotifier.dispose();
    managedRuntimeNotifier.dispose();
    _chainOptions.dispose();
    _slotBindings.dispose();
    _customSlots.dispose();
    _activeCustomSlotId.dispose();
    _globalEngineOverrides.dispose();
    _qualitySlots.dispose();
    _activeSlotState.dispose();
    _filterFailed.dispose();
    _busyState.dispose();
  }
}

/// Decoder policy, hold comparison and speed limits share the active slot.
class EnhancementPlaybackPolicy {
  EnhancementPlaybackPolicy({
    required this.enhancement,
    required this.playerBackend,
    required this.audioCoordinator,
    required this.settings,
    required this.preferences,
    required this.readPlayback,
    required this.blocked,
    required this.hasCurrentMedia,
    required this.minimized,
    required this.readGeneration,
    required this.serialize,
    required this.notifyListeners,
    required this.pushToast,
  });

  final EnhancementCoordinator enhancement;
  final PlayerBackend playerBackend;
  final AudioCoordinator audioCoordinator;
  final AppSettingsStore settings;
  final ValueListenable<PlaybackPreferences> preferences;
  final PlaybackState Function() readPlayback;
  final bool Function() blocked;
  final bool Function(int) hasCurrentMedia;
  final bool Function() minimized;
  final int Function() readGeneration;
  final Future<void> Function(Future<void> Function()) serialize;
  final VoidCallback notifyListeners;
  final void Function(
    String, {
    String? subtitle,
    VelaToastKind kind,
    Duration duration,
    List<({String label, VoidCallback onPressed})> actions,
  }) pushToast;

  List<GpuAdapterInfo> _gpuAdapters = const <GpuAdapterInfo>[];
  String _effectiveHwdec = '';
  static const _holdComparePolicy = HoldCompareStateMachine();
  final _holdCompare = ValueNotifier(HoldCompareState.initial);
  Timer? _holdCompareTimer;
  AppLifecycleListener? _holdCompareLifecycle;
  Future<void>? _holdCompareTransition;
  bool _holdCompareApplied = false;

  final _hwdecPolicy = ValueNotifier(resolvePlanBHwdecPolicy(
    hwdecEnabled: true,
    preferredMode: PlanBHwdecMode.auto,
    enhancementActive: false,
  ));
  Future<void>? _hwdecWrite;
  bool _allowSpeedWithEnhancement = false;
  bool _speedDropWarningShown = false;
  bool _normalDropWarningShown = false;
  ({Duration start, Duration last, PlaybackTelemetry first,
      PlaybackTelemetry latest, int samples})?
      _dropWindow;
  // The playback settings pane also reads the slot behind the decoder policy.
  // Forward slot updates to that pane even when the effective decoder matches.
  late final ValueListenable<ResolvedHwdecPolicy> hwdecPolicyNotifier =
      _PlaybackHwdecListenable(
        _hwdecPolicy,
        enhancement.activeSlotNotifier,
        enhancement.qualitySlotsNotifier,
      );
  /// Whether >1.0x playback stays unlocked while an enhancement slot is
  /// active. Persisted in `vela_settings.json`, defaults to locked.
  bool get allowSpeedWithEnhancement => _allowSpeedWithEnhancement;

  bool get speedLocked => SpeedLockPolicy.isLockedForSlot(
        activeSlot: activeSlot,
        allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
        isPurePostProcess: activeSlotSpec.isPurePostProcess,
        speedPolicy: activeSlotSpec.speedPolicy,
      );

  bool _disposed = false;
  int get activeSlot => enhancement.activeSlot;
  QualitySlotSpec get activeSlotSpec => enhancement.activeSlotSpec;
  List<QualitySlotSpec> get qualitySlots => enhancement.qualitySlots;
  List<GpuAdapterInfo> get adapters => _gpuAdapters;
  String get effectiveHwdec => _effectiveHwdec;
  ValueListenable<HoldCompareState> get comparison => _holdCompare;
  Future<void>? get comparisonTransition => _holdCompareTransition;

  void loadSpeedPreference() {
    _allowSpeedWithEnhancement = settings.allowSpeedWithEnhancement;
  }

  void onBackendReady(String hwdec) {
    _effectiveHwdec = hwdec;
  }

  void configureAdapters(List<GpuAdapterInfo> adapters) {
    if (adapters.isNotEmpty) {
      _gpuAdapters = adapters;
    }
    final preference = preferences.value;
    final policy = resolvePlanBHwdecPolicy(
      hwdecEnabled: preference.hwdecEnabled,
      preferredMode: preference.hwdecMode,
      enhancementActive: false,
      preferNvdecForAuto: _preferNvdecForAuto,
    );
    final decision = resolveHwdecForAdapters(policy.effectiveMpvHwdec, _gpuAdapters);
    if (decision.changed) {
      pushToast(
        '已启用软件解码',
        subtitle: decision.fallbackReason,
        kind: VelaToastKind.warning,
        duration: const Duration(seconds: 7),
      );
    }
  }

  bool get _preferNvdecForAuto =>
      _gpuAdapters.any((adapter) => adapter.active && adapter.isNvidia);

  ResolvedHwdecPolicy resolveHwdecPolicy() {
    final prefs = preferences.value;
    final policy = resolvePlanBHwdecPolicy(
      hwdecEnabled: prefs.hwdecEnabled,
      preferredMode: prefs.hwdecMode,
      enhancementActive: enhancement.requiresHwdecLock,
      preferNvdecForAuto: _preferNvdecForAuto,
    );
    if (policy.forcedByEnhancement) return policy;
    final decision = resolveHwdecForAdapters(policy.effectiveMpvHwdec, _gpuAdapters);
    return ResolvedHwdecPolicy(
      effectiveMpvHwdec: decision.hwdec,
      forcedByEnhancement: false,
    );
  }

  Future<void> applyHwdecPolicy() {
    Future<void> apply() async {
      if (_disposed) return;
      final policy = resolveHwdecPolicy();
      final value = policy.effectiveMpvHwdec;
      if (_effectiveHwdec.isNotEmpty && _effectiveHwdec != value) {
        final backend = playerBackend;
        if (backend is LibmpvPlanBPlayerBackend) {
          await backend.setHwdec(
            value,
            waitForDecoder: policy.forcedByEnhancement,
          );
        } else {
          await backend.setEngineProperty('hwdec', value);
        }
        _effectiveHwdec = value;
      }
      if (!_disposed &&
          (_hwdecPolicy.value.effectiveMpvHwdec != value ||
          _hwdecPolicy.value.forcedByEnhancement != policy.forcedByEnhancement)) {
        _hwdecPolicy.value = policy;
      }
    }

    final previous = _hwdecWrite;
    final write = previous == null ? apply() : previous.then((_) => apply());
    late final Future<void> settled;
    void clearWrite() {
      if (identical(_hwdecWrite, settled)) _hwdecWrite = null;
    }
    settled = write.then<void>((_) => clearWrite(), onError: (Object _) => clearWrite());
    _hwdecWrite = settled;
    return write;
  }

  Future<void> applyHwdecPolicyIfAvailable() async {
    try {
      await applyHwdecPolicy();
    } catch (_) {
      pushToast(
        '无法恢复硬件解码设置',
        kind: VelaToastKind.error,
      );
    }
  }

  Future<void> setAllowSpeedWithEnhancement(bool enabled) async {
    if (_disposed || _allowSpeedWithEnhancement == enabled) return;
    _allowSpeedWithEnhancement = enabled;
    notifyListeners();
    // Turning the permission off while >1x is running is an explicit user
    // action: converge immediately and announce once.
    enforceSpeedLock(announce: true);
    await settings.setAllowSpeedWithEnhancement(enabled);
  }

  /// Single synchronous gate converging playback to 1.0x while the speed lock
  /// is engaged. [announce] is only true for explicit user actions; silent
  /// auto-next / queue paths must never toast (seamless playback red line).
  void enforceSpeedLock({bool announce = false}) {
    if (_disposed || !speedLocked) return;
    final rate = readPlayback().rate;
    if ((rate - 1.0).abs() < 0.001) return;
    unawaited(audioCoordinator.setPlaybackRate(1.0));
    if (announce) announceSpeedLock();
  }

  bool get needsDropSamples => activeSlot != 0 && !activeSlotSpec.isPurePostProcess &&
      (readPlayback().rate == 1.0
          ? !_normalDropWarningShown
          : readPlayback().rate > 1.0 && !_speedDropWarningShown);

  int _dropRevision = 0;

  void resetDropWindow() {
    _dropWindow = null;
    _dropRevision++;
  }

  // Semantic presets need not have physical indices 2 and 3. Never offer
  // test-only or workshop chains as an automatic recommendation.
  int? _lighterSlot({required bool upscale}) {
    final preset = upscale
        ? EnhancementPreset.s2AjiBalanced
        : EnhancementPreset.s3RifeOnly;
    final service = enhancement._enhancementService;
    final bound = service?.physicalIndexForPreset(preset);
    if (bound == null && service != null &&
        service.preferences.runtimeSource != EnhancementRuntimeSource.none) {
      return null;
    }
    return qualitySlots.where((slot) =>
        slot.slotIndex > 0 && (bound == null || slot.slotIndex == bound) &&
        !slot.isExperimental && slot.customSlotId == null &&
        slot.usesUpscale == upscale && slot.usesRife != upscale &&
        slot.tier == (upscale ? QualityTier.upscaleOnly : QualityTier.interpolationOnly),
    ).firstOrNull?.slotIndex;
  }

  void _offerLighterPlayback() {
    final generation = readGeneration();
    final revision = _dropRevision;
    final selection = enhancement._manualSelection;
    final source = activeSlot;
    final dual = activeSlotSpec.usesRife && activeSlotSpec.usesUpscale;
    final upscale = dual ? _lighterSlot(upscale: true) : null;
    final rife = dual ? _lighterSlot(upscale: false) : null;
    var consumed = false;
    void choose(int? target) {
      if (consumed) return;
      consumed = true;
      if (target == null || _disposed || blocked() || minimized() ||
          revision != _dropRevision || selection != enhancement._manualSelection ||
          !hasCurrentMedia(generation) || activeSlot != source ||
          enhancement.qualityEngine.isFilterFailed || !readPlayback().isPlaying) {
        return;
      }
      if (target != 0 && _lighterSlot(upscale: target == upscale) != target) return;
      final change = enhancement._switchQualitySlot(target, shortcut: false, temporary: true);
      unawaited(change.catchError((Object _) {
        if (!_disposed && hasCurrentMedia(generation) &&
            enhancement._manualSelection == selection + 1) {
          pushToast('无法切换画质', kind: VelaToastKind.error);
        }
      }));
    }
    pushToast(
      '画质增强持续掉帧',
      subtitle: '切换到较轻的模式可减少卡顿',
      kind: VelaToastKind.warning,
      duration: const Duration(seconds: 8),
      actions: [
        if (upscale != null) (label: '仅超分', onPressed: () => choose(upscale)),
        if (rife != null) (label: '仅补帧', onPressed: () => choose(rife)),
        if (upscale == null && rife == null)
          (label: '切回原画', onPressed: () => choose(0)),
        (label: '保持当前', onPressed: () => choose(null)),
      ],
    );
  }

  // mpv reports cumulative counts. Start from a fresh baseline after each
  // transition and require repeated increases during continuous playback.
  void _checkNormalSpeedDrops(PlaybackTelemetry sample) {
    final position = readPlayback().position;
    final frames = sample.frameDropCount;
    final decoder = sample.decoderFrameDropCount;
    final prev = _dropWindow;
    if (prev == null || position < prev.last ||
        position - prev.last > const Duration(milliseconds: 1500) ||
        frames < prev.latest.frameDropCount ||
        decoder < prev.latest.decoderFrameDropCount ||
        (frames == prev.latest.frameDropCount &&
            decoder == prev.latest.decoderFrameDropCount)) {
      _dropWindow = (start: position, last: position, first: sample,
          latest: sample, samples: 0);
      return;
    }
    if (position == prev.last) return;
    final count = prev.samples + 1;
    _dropWindow = (start: prev.start, last: position, first: prev.first,
        latest: sample, samples: count);
    final elapsed = position - prev.start;
    if (elapsed < const Duration(seconds: 2) || count < 3) return;
    resetDropWindow();
    // Sum the increases across samples, not the lifetime counters.
    if (frames - prev.first.frameDropCount < SpeedLockPolicy.frameDropWarningThreshold &&
        decoder - prev.first.decoderFrameDropCount <
            SpeedLockPolicy.decoderFrameDropWarningThreshold) {
      return;
    }
    _normalDropWarningShown = true;
    _offerLighterPlayback();
  }

  void maybeWarnSpeedDrops(PlaybackTelemetry t) {
    if (!needsDropSamples || !readPlayback().isPlaying) return;
    if (readPlayback().rate == 1.0) {
      if (blocked() || minimized() || enhancement.qualityEngine.isFilterFailed) {
        resetDropWindow();
        return;
      }
      _checkNormalSpeedDrops(t);
      return;
    }
    if (!SpeedLockPolicy.shouldWarnSpeedDrops(
      activeSlot: activeSlot,
      allowSpeedWithEnhancement: _allowSpeedWithEnhancement,
      rate: readPlayback().rate,
      frameDropCount: t.frameDropCount,
      decoderFrameDropCount: t.decoderFrameDropCount,
      alreadyWarned: _speedDropWarningShown,
    )) {
      return;
    }
    _speedDropWarningShown = true;
    pushToast(
      '倍速 + 增强出现掉帧',
      subtitle: '建议降低倍速或切回纯超分/直通档位',
      kind: VelaToastKind.warning,
      duration: const Duration(seconds: 6),
    );
  }

  void handleHoldCompareKeyDown() {
    if (_disposed || blocked() || !hasCurrentMedia(readGeneration())) return;
    if (minimized()) return;
    _holdCompareLifecycle ??= AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) cancelHoldCompare();
      },
    );
    _applyHoldCompareStep(_holdComparePolicy.onKeyDown(
      _holdCompare.value,
      activeSlotIndex: activeSlot,
      now: DateTime.now(),
    ));
  }

  void handleHoldCompareKeyUp() {
    if (_disposed) return;
    _applyHoldCompareStep(_holdComparePolicy.onKeyUp(
      _holdCompare.value,
      now: DateTime.now(),
    ));
  }

  void cancelHoldCompare() {
    if (_disposed) return;
    _applyHoldCompareStep(_holdComparePolicy.onForceCancel(_holdCompare.value));
  }

  void cancelHoldCompareForMediaEnd() {
    cancelHoldCompare();
    _holdCompareLifecycle?.dispose();
    _holdCompareLifecycle = null;
  }

  Future<void> cancelHoldCompareForSelection() async {
    if (_disposed) return;
    _holdCompareTimer?.cancel();
    _holdCompare.value = HoldCompareState.initial;
    _holdCompareApplied = false;
    await _holdCompareTransition;
    if (_disposed) return;
    _holdCompareApplied = false;
    enhancement.cancelComparisonForSelection();
  }

  void _applyHoldCompareStep(HoldCompareStepResult step) {
    final delay = step.scheduleTimerDelay;
    if (identical(_holdCompare.value, step.state) && delay == null) return;
    _holdCompareTimer?.cancel();
    _holdCompare.value = step.state;
    if (delay != null) {
      final deadline = DateTime.now().add(delay);
      _holdCompareTimer = Timer(delay, () {
        _applyHoldCompareStep(_holdComparePolicy.onTimerFired(
          _holdCompare.value,
          now: deadline,
        ));
      });
    }

    final target = step.targetSlotIndex;
    if (target == null) return;
    final generation = readGeneration();
    // Queue the restore ahead of a subsequent media open or stop.
    final transition = serialize(() async {
      if (_disposed) return;
      if (step.command == HoldCompareCommand.switchToOriginal) {
        if (!hasCurrentMedia(generation) || !_holdCompare.value.isComparing) {
          return;
        }
      } else if (!_holdCompareApplied) {
        return;
      }
      try {
        final result = target == 0
            ? await enhancement.compareWithOriginal()
            : await enhancement.restoreAfterCompare(target);
        if (_disposed) return;
        _holdCompareApplied = target == 0 && (result?.succeeded ?? false);
        if (result?.succeeded ?? false) {
          enforceSpeedLock();
        }
      } catch (_) {
        // The quality engine owns filter recovery and convergence to S0.
      }
    });
    _holdCompareTransition = transition;
    unawaited(transition.whenComplete(() {
      if (identical(_holdCompareTransition, transition)) {
        _holdCompareTransition = null;
      }
    }));
  }

  Future<void> cycleQualitySlot() async {
    final slots = qualitySlots.map((slot) => slot.slotIndex).toList();
    if (slots.isEmpty) return;
    final active = _holdCompare.value.savedSlotIndex ?? activeSlot;
    final next = slots[(slots.indexOf(active) + 1) % slots.length];
    if (next != active) {
      await enhancement.switchQualitySlot(next, shortcut: false);
    }
  }

  void announceSpeedLock() {
    pushToast(
      '增强模式下倍速已锁定 1.0x',
      subtitle: '可在播放设置中允许增强时倍速',
      );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _hwdecPolicy.dispose();
    _holdCompareTimer?.cancel();
    _holdCompareLifecycle?.dispose();
    _holdCompare.dispose();
  }
}

class _PlaybackHwdecListenable implements ValueListenable<ResolvedHwdecPolicy> {
  _PlaybackHwdecListenable(
    this._policy,
    Listenable activeSlot,
    Listenable qualitySlots,
  ) : _changes = Listenable.merge([_policy, activeSlot, qualitySlots]);

  final ValueListenable<ResolvedHwdecPolicy> _policy;
  final Listenable _changes;

  @override
  ResolvedHwdecPolicy get value => _policy.value;

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => _changes.removeListener(listener);
}
