import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../playback/gpu_compat.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/mpv_post_process_manager.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/windows_proxy_resolver.dart';
import '../ui/slot_labels.dart';
import '../ui/vela_toast.dart';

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
  AutoTuneRecommendation? _recommendation;
  StreamSubscription<int>? _slotSubscription;
  Timer? _enhancementRangeRetry;
  int _enhancementRangeRetryAttempt = 0;
  int _enhancementHwdecLocks = 0;
  int _qualityTransitions = 0;
  final _customDisplayIndices = <String, int>{};
  int _nextCustomDisplayIndex = 0x10000;
  CustomEnhancementSlot? _appliedCustomSlot;
  bool _comparingOriginal = false;
  Future<void>? _pendingQualityWork;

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
      _publishActiveSlot(slot);
      _syncFilterFailure();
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
        service?.effectiveCustomSlotId == applied.id &&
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
    if (slot == 0) await _restorePostProcess();
    final result = await _withEnhancementHwdec(
      slot != 0,
      () => qualityEngine.switchSlot(slot),
      isCurrent: isCurrent,
    );
    if (_disposed || isCurrent?.call() == false) return null;
    if (result != null && result.succeeded) {
      _lastSwitchMs = result.elapsedMs;
      _publishActiveSlot(result.targetSlot);
    }
    _syncFilterFailure(checkForFailure: result?.succeeded == false);
    return result;
  }

  bool get controlsMediaOpen {
    final service = _enhancementService;
    return service != null &&
        (_mayActivateEnhancement(service) || service.preferences.activeCustomSlot != null);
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
    if (MpvPostProcessManager.isShaderRendererFailure(entry)) return true;
    if (entry.prefix == 'vf' &&
        entry.message.startsWith('Disabling filter aji because it has failed')) {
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
      qualityConfig = await enhancement.prepareRuntimeConfig();
      if (_disposed) return;
    }
    qualityConfig ??= fallbackConfig;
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

  Future<void> switchQualitySlot(int slotIndex, {bool shortcut = true}) async {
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
    await _runQualityWork<void>(() async {
      if (shortcut && slotIndex >= 1 && slotIndex <= 3) {
        final preset = EnhancementPreset.values[slotIndex];
        slotIndex = service?.physicalIndexForPreset(preset) ?? slotIndex;
      }
      _setStatusMessage('正在切换画质槽位 $slotIndex…');
      await _prepareManualSwitch();
      if (_disposed) return;
      if (service?.preferences.activeCustomSlotId != null) {
        await service!.setPreset(EnhancementPreset.s0Passthrough);
        if (_disposed) return;
        await _syncQualityStateFromEngine();
      }
      final generation = _readMediaSession().generation;
      bool isCurrent() => !_disposed && generation == _readMediaSession().generation;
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
      final result = await switchEngineSlot(slotIndex, isCurrent: isCurrent);
      if (result == null || !isCurrent()) return;
      _lastSwitchMs = result.elapsedMs;
      if (result.succeeded) {
        final spec = activeSlotSpec;
        final primaryLabel = qualitySlotPrimaryLabel(spec);
        _publishToast(
          '已切换画质：$primaryLabel',
          subtitle:
              '${result.elapsedMs} ms${result.rebuiltFilterChain ? " · 已自愈重建" : ""}',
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
          '画质槽位切换失败',
          subtitle: result.errorMessage ?? '未知错误',
          kind: VelaToastKind.error,
        );
      }
      final backend = _playerBackend;
      if (backend is LibmpvPlanBPlayerBackend) {
        await backend.pollTelemetry();
      }
    });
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
    final session = _readMediaSession();
    CustomEnhancementSlot? slot;
    EnhancementRangeStatus? sourceRange;
    bool isCurrent() => !_disposed && _readMediaSession().generation == session.generation;
    await _runWorkshop(
      (service) => service.selectCustomSlot(id, sourceRange: sourceRange),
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
    });
  }

  Future<T?> _runQualityWork<T>(Future<T?> Function() action) {
    final previous = _pendingQualityWork ?? Future<void>.value();
    final work = previous.then((_) async {
      if (_disposed) return null;
      return action();
    });
    final tail = work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _pendingQualityWork = tail;
    _busyState.value = true;
    return work.whenComplete(() {
      if (identical(_pendingQualityWork, tail)) {
        _pendingQualityWork = null;
        if (!_disposed) _busyState.value = false;
      }
    });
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
    if (_disposed || busy || service == null) return;
    _busyState.value = true;
    try {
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
      _publishEnhancementStatus(status);
      await _syncQualityStateFromEngine();
      _setStatusMessage(enabled ? status.headline : '增强已关闭 · 原画直通');
      _enforceSpeedLock(announce: status.isActive);
    } finally {
      if (!_disposed) {
        _busyState.value = false;
      }
    }
  }

  /// Selects S0–S3 and hot-switches through the quality engine.
  Future<void> setEnhancementPreset(EnhancementPreset preset) async {
    final service = _enhancementService;
    if (_disposed || busy || service == null) return;
    _busyState.value = true;
    try {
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
    } finally {
      if (!_disposed) {
        _busyState.value = false;
      }
    }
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
    _enhancementRangeRetry = Timer(Duration(milliseconds: delayMs), () {
      _enhancementRangeRetry = null;
      if (!_isStaleEnhancementProbe(generation, item)) {
        unawaited(_applyMediaRange(retry: true));
      }
    });
  }

  Future<void> _applyMediaRange({required bool retry}) async {
    final service = _enhancementService;
    if (service == null || _disposed) return;
    final item = _readMediaSession().item;
    if (item == null) return;
    final generation = _readMediaSession().generation;
    final range = await _readSourceRange();
    if (_isStaleEnhancementProbe(generation, item)) return;
    if (retry && range.unknown) {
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

  Future<void> _handleAjiFilterDisabled() async {
    final service = _enhancementService;
    if (_disposed || !_readMediaSession().visible || service == null) return;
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
    final service = _enhancementService;
    if (service == null || _disposed) return;
    final status = await service.handleMediaClosed();
    if (_disposed) return;
    _publishEnhancementStatus(status);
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

    var width = parseInt(await _playerBackend.getEngineProperty('width'));
    var height = parseInt(await _playerBackend.getEngineProperty('height'));
    var fps = parseDouble(
      await _playerBackend.getEngineProperty('container-fps'),
    );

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
