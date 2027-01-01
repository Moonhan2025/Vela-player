import 'dart:async';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import '../playback/libmpv_plan_b_player_backend.dart';

/// [QualityProfileEngine] implementation managing AnimeJaNai TensorRT / RIFE
/// slots, zero-rebuild `vf-command aji slot <N>` switching, `vf` failure
/// self-healing, and [RifeSyncPolicy] coupling.
class AnimeJaNaiQualityEngine implements QualityProfileEngine {
  AnimeJaNaiQualityEngine({
    required this._backend,
  }) {
    _logSub = _backend.logStream.listen(_onBackendLog);
    _telemetrySub = _backend.telemetryStream.listen((t) {
      _latestTelemetry = t;
    });
  }

  final PlayerBackend _backend;
  final StreamController<int> _activeSlotController =
      StreamController<int>.broadcast();

  StreamSubscription<BackendLogEntry>? _logSub;
  StreamSubscription<PlaybackTelemetry>? _telemetrySub;
  PlaybackTelemetry? _latestTelemetry;
  QualityRuntimeConfig? _runtimeConfig;
  String? _profileSignature;
  String? _profileContent;
  String? _attachedSignature;
  List<QualitySlotSpec> _slots = <QualitySlotSpec>[passthroughSlot];
  int _activeSlot = 0;
  bool _filterAttached = false;
  bool _filterFailed = false;
  bool _cudaContextLost = false;
  static const restartMessage = '显卡处理异常，请完全退出并重新打开 Vela 后再启用画质增强';

  // Only a driver fault reported by the decoder or renderer establishes
  // context loss. AJI disable/timeout and allocation failures can recover.
  static bool reportsLostCudaContext(BackendLogEntry entry) =>
      LibmpvPlanBPlayerBackend.reportsLostCudaContext(entry);
  bool? _lastRife;
  bool? _dllAvailable;

  Future<bool> _hasRuntime(QualityRuntimeConfig config) async =>
      _dllAvailable ??= await File(config.ajiDllPath).exists();

  bool _disposed = false;
  Future<void> _pendingEngineWork = Future<void>.value();
  // Native command completion precedes the renderer consuming the new
  // frames. Give the previous transition time to settle before the next one.
  static const _minimumSwitchGap = Duration(milliseconds: 350);
  final _sinceSwitch = Stopwatch();
  Completer<bool>? _settling;

  bool get _liveMpv =>
      _backend is LibmpvPlanBPlayerBackend && _backend.currentState.hasMedia;

  void _recordSwitch() {
    _sinceSwitch
      ..reset()
      ..start();
  }

  Future<void> _waitForPreviousSwitch() async {
    while (_sinceSwitch.isRunning && _liveMpv) {
      final remaining = _minimumSwitchGap - _sinceSwitch.elapsed;
      if (remaining <= Duration.zero) return;
      final gate = _settling = Completer<bool>();
      final timer = Timer(
        Duration(milliseconds: remaining.inMilliseconds + 1),
        () => gate.complete(true),
      );
      final ready = await gate.future;
      timer.cancel();
      _settling = null;
      if (!ready) throw StateError('AnimeJaNai switch interrupted.');
    }
  }

  void _interruptWait() {
    final gate = _settling;
    if (gate != null && !gate.isCompleted) gate.complete(false);
  }

  static const QualitySlotSpec passthroughSlot = QualitySlotSpec(
    slotIndex: 0,
    name: QualityTierLabels.passthrough,
    tier: QualityTier.passthrough,
    backend: QualityBackendKind.passthrough,
  );

  @override
  List<QualitySlotSpec> get availableSlots => List<QualitySlotSpec>.unmodifiable(_slots);

  @override
  int get activeSlot => _activeSlot;

  QualityRuntimeConfig? get runtimeConfig => _runtimeConfig;

  @override
  bool get isFilterAttached => _filterAttached;

  @override
  bool get isFilterFailed => _filterFailed;

  @override
  Stream<int> get activeSlotStream => _activeSlotController.stream;

  QualitySlotSpec? slotByIndex(int slotIndex) {
    for (final slot in _slots) {
      if (slot.slotIndex == slotIndex) return slot;
    }
    return null;
  }

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) =>
      _serializeEngine(() => _loadProfile(config));

  /// Loads the exact content produced by the overlay writer.
  Future<List<QualitySlotSpec>> loadOverlayProfile(
    QualityRuntimeConfig config,
    String content, {
    bool rebuildAttached = false,
  }) => _serializeEngine(() => _loadProfile(
    config, content: content, rebuildAttached: rebuildAttached,
  ));

  Future<List<QualitySlotSpec>> _loadProfile(
    QualityRuntimeConfig config, {
    String? content,
    bool rebuildAttached = false,
  }) async {
    final parsed = <QualitySlotSpec>[passthroughSlot];
    final file = File(config.animejanaiConfPath);
    final raw = content ?? (await file.exists() ? await file.readAsString() : '');
    parsed.addAll(parseAnimeJaNaiConf(raw));
    final activeSpec = slotByIndex(_activeSlot);
    final contentChanged = _profileContent != raw;
    _dllAvailable = null;
    _runtimeConfig = config;
    _profileContent = raw;
    _profileSignature = profileSignature(config, raw);
    _slots = parsed;
    if (_filterAttached &&
        (rebuildAttached || (contentChanged && _attachedSignature != _profileSignature))) {
      final customId = activeSpec?.customSlotId;
      final target = customId == null
          ? slotByIndex(_activeSlot)
          : parsed.where((slot) => slot.customSlotId == customId).firstOrNull;
      final result = await _rebuildFilterChain(target?.slotIndex ?? 0);
      if (!result.succeeded) await _switchSlot(0);
    }
    return availableSlots;
  }

  static String profileSignature(QualityRuntimeConfig config, String content) =>
      '${MpvOptionCodec.buildAnimeJaNaiVfSpec(config, slot: 0)}\u0000$content';

  /// Attaches `@aji:animejanai` at [initialSlot] (defaults to `0` passthrough)
  /// without disturbing an active slot if already mounted.
  Future<void> attachInitialFilter({int initialSlot = 0}) =>
      _serializeEngine(() => _attachInitialFilter(initialSlot));

  Future<void> _attachInitialFilter(int initialSlot) async {
    if (_runtimeConfig == null || _cudaContextLost) return;
    await _attachFilter(initialSlot);
    _activeSlot = initialSlot;
    await _applyRifeSync(initialSlot);
    _emitSlot(initialSlot);
  }

  /// Reasserts the active slot and [RifeSyncPolicy] after opening a new file.
  Future<void> reassertAfterMediaOpen() =>
      _serializeEngine(_reassertAfterMediaOpen);

  Future<void> _reassertAfterMediaOpen() async {
    if (_runtimeConfig == null || !_backend.currentState.hasMedia) return;
    _lastRife = null;
    if (_filterFailed && _activeSlot == 0) {
      await _switchSlot(0);
      return;
    }
    final currentVf = await _readVf();
    if ((currentVf != null && !_hasAji(currentVf)) ||
        !_filterAttached ||
        _filterFailed ||
        _attachedSignature != _profileSignature) {
      await _rebuildFilterChain(_activeSlot);
      return;
    }
    await _switchSlot(_activeSlot);
  }

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) =>
      _serializeEngine(() => _switchSlot(slotIndex));

  Future<QualitySwitchResult?> switchSlotIfCurrent(
    int slot,
    bool Function() isCurrent,
  ) => _serializeEngine(() => _switchSlotIfCurrent(slot, isCurrent));

  Future<QualitySwitchResult> _switchSlot(int slotIndex) async =>
      (await _switchSlotIfCurrent(slotIndex, () => true))!;

  Future<QualitySwitchResult?> _switchSlotIfCurrent(
    int slotIndex,
    bool Function() isCurrent,
  ) async {
    final stopwatch = Stopwatch()..start();
    if (!isCurrent()) return null;
    if (_disposed) {
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: stopwatch.elapsedMilliseconds,
        errorMessage: 'QualityProfileEngine is disposed.',
      );
    }

    final config = _runtimeConfig;
    final runtimeAvailable =
        config != null && await _hasRuntime(config);
    if ((_cudaContextLost || !runtimeAvailable) && slotIndex != 0) {
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: stopwatch.elapsedMilliseconds,
        errorMessage: _cudaContextLost
            ? restartMessage
            : 'AnimeJaNai runtime (aji.dll) not configured or missing.',
      );
    }

    var rebuilt = false;
    var transitioned = false;
    try {
      final clearOnly = slotIndex == 0 &&
          (!runtimeAvailable || !_filterAttached || _filterFailed ||
              _attachedSignature != _profileSignature);
      if (!clearOnly && _liveMpv && _sinceSwitch.isRunning) {
        await _waitForPreviousSwitch();
      }
      if (!isCurrent()) return null;
      if (_disposed) throw StateError('QualityProfileEngine is disposed.');
      // Allow passthrough slot 0 cleanly even when AnimeJaNai DLL is absent.
      if (clearOnly) {
        if (_attachedSignature != null) await _clearFilter();
      } else if (!_filterAttached ||
          _filterFailed ||
          _attachedSignature != _profileSignature) {
        transitioned = _liveMpv;
        if (_attachedSignature != null || _filterFailed) await _clearFilter();
        await _attachFilter(slotIndex);
        rebuilt = true;
      } else if (_backend.currentState.hasMedia) {
        // A cold S0 reassertion does not switch into or out of a chain.
        transitioned = _liveMpv && (_activeSlot != 0 || slotIndex != 0);
        await _backend.sendEngineCommand(<String>[
          'vf-command',
          'aji',
          'slot',
          '$slotIndex',
        ]);
        // A native command can complete without throwing when the labelled
        // filter has gone away. Only retry a confirmed loss, at most once.
        // An explicit disable log takes precedence and requires a new request.
        final vf = await _readVf();
        if (!_filterFailed && vf != null && !_hasAji(vf)) {
          await _clearFilter();
          if (slotIndex != 0) {
            if (transitioned) {
              _recordSwitch();
              transitioned = false;
              await _waitForPreviousSwitch();
              if (_disposed || _filterFailed) {
                throw StateError('AnimeJaNai reattachment interrupted.');
              }
              if (!isCurrent()) {
                // The old chain is already gone. Restore its sync policy
                // without ever mounting the superseded target.
                await _applyRifeSync(0);
                _activeSlot = 0;
                _emitSlot(0);
                return null;
              }
              transitioned = _liveMpv;
            }
            rebuilt = true;
            await _attachFilter(slotIndex);
          }
        }
      }

      await _applyRifeSync(slotIndex);
      if (slotIndex != 0 && _filterFailed) {
        throw StateError('AnimeJaNai filter failed while switching slots.');
      }
      final playback = _backend.currentState;
      // An intervening hotkey may have superseded this command during native
      // work. Only the final selection needs to re-decode the paused frame.
      if (playback.status == PlaybackStatus.paused && playback.hasMedia &&
          isCurrent()) {
        // Allow decoding to skip pre-roll only for this exact paused redraw.
        // Keep the user's ordinary seek and frame-step policy unchanged.
        const option = 'hr-seek-framedrop';
        final previous = await _backend.getEngineProperty(option);
        try {
          if (previous == 'no') await _backend.setEngineProperty(option, 'yes');
          if (isCurrent() && (slotIndex == 0 || !_filterFailed) &&
              _backend.currentState.status == PlaybackStatus.paused) {
            await _backend.sendEngineCommand(<String>['no-osd', 'seek', '0', 'exact']);
          }
        } finally {
          if (previous == 'no') await _backend.setEngineProperty(option, previous!);
        }
        if (slotIndex != 0 && _filterFailed) {
          throw StateError('AnimeJaNai filter failed during paused refresh.');
        }
      }

      _activeSlot = slotIndex;
      _emitSlot(slotIndex);
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: stopwatch.elapsedMilliseconds,
        rebuiltFilterChain: rebuilt,
        appliedRifeSync: true,
      );
    } catch (error) {
      if (!_disposed) await _recoverFailedSwitch();
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: stopwatch.elapsedMilliseconds,
        rebuiltFilterChain: rebuilt,
        errorMessage: error.toString(),
      );
    } finally {
      if (transitioned) _recordSwitch();
    }
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      _serializeEngine(() => _rebuildFilterChain(slotIndex));

  Future<QualitySwitchResult> _rebuildFilterChain(int slotIndex) async {
    final stopwatch = Stopwatch()..start();
    final config = _runtimeConfig;
    if (_cudaContextLost) return _switchSlot(slotIndex);
    if (config == null || !await _hasRuntime(config)) {
      if (slotIndex == 0) return _switchSlot(0);
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: stopwatch.elapsedMilliseconds,
        errorMessage: 'AnimeJaNai runtime not configured.',
      );
    }
    if (_filterFailed && slotIndex == 0) return _switchSlot(0);
    var transitioned = false;
    try {
      if (_liveMpv && _sinceSwitch.isRunning) await _waitForPreviousSwitch();
      if (_disposed) throw StateError('QualityProfileEngine is disposed.');
      transitioned = _liveMpv && (_activeSlot != 0 || slotIndex != 0);
      await _clearFilter();
      await _attachFilter(slotIndex);
      await _applyRifeSync(slotIndex);
      if (slotIndex != 0 && _filterFailed) {
        throw StateError('AnimeJaNai filter failed after reattachment.');
      }
      _activeSlot = slotIndex;
      _emitSlot(slotIndex);
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: stopwatch.elapsedMilliseconds,
        rebuiltFilterChain: true,
        appliedRifeSync: true,
      );
    } catch (error) {
      if (!_disposed) await _recoverFailedSwitch();
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: stopwatch.elapsedMilliseconds,
        rebuiltFilterChain: true,
        errorMessage: error.toString(),
      );
    } finally {
      if (transitioned) _recordSwitch();
    }
  }

  @override
  void markFilterFailed() {
    _interruptWait();
    _dllAvailable = null;
    _lastRife = null;
    _filterFailed = true;
    _filterAttached = false;
  }

  // Run inside the current serialized operation. An in-flight S0 -> RIFE
  // failure can leave the old slot at zero but the new sync policy applied.
  Future<void> _recoverFailedSwitch() async {
    markFilterFailed();
    try {
      if (_attachedSignature != null) await _clearFilter();
    } catch (_) {
      // Keep the signature for the next clear attempt. A failed vf write
      // must not prevent restoring the independent sync properties.
    }
    try {
      await _applyRifeSync(0);
    } catch (_) {
      // Preserve the original error and keep the chain invalid for retry.
      markFilterFailed();
    }
    _activeSlot = 0;
    _emitSlot(0);
  }

  /// Clears the previous media's warning when a new session starts at S0.
  void clearFilterFailure() {
    if (_activeSlot == 0 && !_cudaContextLost) _filterFailed = false;
  }

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async {
    if (_slots.isEmpty) return null;
    final drops = _latestTelemetry?.frameDropCount ?? 0;
    final decDrops = _latestTelemetry?.decoderFrameDropCount ?? 0;

    // Conservative heuristic until Stage 2 frame-time Auto-Tuner benchmark:
    // If drops are climbing, drop down from flagship (RIFE) to upscale-only or passthrough.
    if (drops > 8 || decDrops > 2) {
      final upscale = _slots.where((s) => s.tier == QualityTier.upscaleOnly).firstOrNull;
      if (upscale != null && _activeSlot != upscale.slotIndex) {
        return AutoTuneRecommendation(
          recommendedSlot: upscale.slotIndex,
          tier: upscale.tier,
          reason: '检测到掉帧（frameDrops=$drops），建议切换纯超分保留 ${targetOverlayFps.toInt()}Hz 弹幕余量',
          estimatedHeadroomMs: 4.5,
        );
      }
      return const AutoTuneRecommendation(
        recommendedSlot: 0,
        tier: QualityTier.passthrough,
        reason: '检测到持续掉帧，建议切回直通档位',
        estimatedHeadroomMs: 8.0,
      );
    }

    if (sourceWidth <= 1920 && sourceHeight <= 1080 && sourceFps <= 31.0) {
      final flagship = _slots.where((s) => s.tier == QualityTier.flagship).firstOrNull;
      if (flagship != null) {
        return AutoTuneRecommendation(
          recommendedSlot: flagship.slotIndex,
          tier: flagship.tier,
          reason: '1080p ≤30fps 番剧片源可开启超分 + RIFE 2x 补帧',
          estimatedHeadroomMs: 3.2,
        );
      }
    }

    final upscale = _slots.where((s) => s.tier == QualityTier.upscaleOnly).firstOrNull;
    if (upscale != null) {
      return AutoTuneRecommendation(
        recommendedSlot: upscale.slotIndex,
        tier: upscale.tier,
        reason: '高分辨率或高帧率片源优先使用纯超分保证零掉帧',
        estimatedHeadroomMs: 4.0,
      );
    }
    return null;
  }

  // mpv serializes enabled filters as @aji:animejanai=... and disabled
  // ones as @aji:!animejanai=... . The original spec uses ':' before options.
  static final _enabledAji = RegExp(r'(?:^|,)\s*@aji:animejanai(?=[:=,]|$)');

  static bool _hasAji(String vf) => _enabledAji.hasMatch(vf);

  Future<String?> _readVf() async {
    try {
      return await _backend.getEngineProperty('vf');
    } catch (_) {
      // Match backends that return null when the property cannot be read.
      return null;
    }
  }

  Future<void> _attachFilter(int slotIndex) async {
    if (_cudaContextLost) throw StateError(restartMessage);
    final config = _runtimeConfig;
    if (config == null) return;
    final vfSpec = MpvOptionCodec.buildAnimeJaNaiVfSpec(config, slot: slotIndex);
    _attachedSignature = _profileSignature;
    _filterFailed = false;
    await _backend.setEngineProperty('vf', vfSpec);
    if (slotIndex != 0) {
      final vf = await _readVf();
      if (vf != null && !_hasAji(vf) && _backend.currentState.hasMedia) {
        throw StateError('mpv did not attach the AnimeJaNai filter.');
      }
    }
    if (_filterFailed) throw StateError('AnimeJaNai filter failed to attach.');
    _filterAttached = true;
  }

  Future<void> _clearFilter() async {
    await _backend.setEngineProperty('vf', '');
    _filterAttached = false;
    _attachedSignature = null;
  }

  Future<void> _applyRifeSync(int slotIndex) async {
    final spec = slotByIndex(slotIndex);
    final isRife = spec?.usesRife ?? false;
    if (_lastRife == isRife) return;
    _lastRife = null;
    final props = RifeSyncPolicy.propertiesFor(isRifeEnabled: isRife);
    for (final entry in props.entries) {
      await _backend.setEngineProperty(entry.key, entry.value);
    }
    _lastRife = isRife;
  }

  void _onBackendLog(BackendLogEntry entry) {
    final lost = reportsLostCudaContext(entry);
    if (lost && _cudaContextLost) return;
    if (lost) _cudaContextLost = true;
    if (lost || (entry.prefix == 'vf' &&
        entry.message.startsWith('Disabling filter aji because it has failed'))) {
      markFilterFailed();
      unawaited(_serializeEngine(() async {
        if (_filterFailed &&
            (_activeSlot != 0 || _attachedSignature != null) &&
            !_disposed) {
          await _switchSlot(0);
        }
      }));
    }
  }

  Future<T> _serializeEngine<T>(Future<T> Function() action) {
    final work = _pendingEngineWork.then((_) => action());
    _pendingEngineWork = work.then<void>((_) {}, onError: (Object _) {});
    return work;
  }

  void _emitSlot(int slot) {
    if (!_activeSlotController.isClosed) {
      _activeSlotController.add(slot);
    }
  }

  static final slotHeaderPattern = RegExp(r'^slot_(\d+)$');
  static final chainKeyPattern = RegExp(r'^(chain_\d+)_');
  static const semanticSlotComment = '# vela_slot=';
  static const experimentalSlotComment = '# vela-custom-experimental=';
  static const speedPolicyComment = '# vela-custom-speed-policy=';

  /// Shared INI reader for engine slots and the read-only chain inventory.
  static Map<String, Map<String, String>> readConfSections(String rawContent) {
    final sections = <String, Map<String, String>>{};
    String? currentSection;

    for (final rawLine in rawContent.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (currentSection != null && line.startsWith('#')) {
        for (final marker in const [
          semanticSlotComment,
          kCustomSlotMarkerPrefix,
          experimentalSlotComment,
          speedPolicyComment,
        ]) {
          if (line.startsWith(marker)) {
            sections[currentSection]![marker] = line.substring(marker.length);
            break;
          }
        }
      }
      if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
        continue;
      }
      if (line.startsWith('[') && line.endsWith(']')) {
        currentSection = line.substring(1, line.length - 1).trim();
        sections.putIfAbsent(currentSection, () => <String, String>{});
        continue;
      }
      final eq = line.indexOf('=');
      if (eq <= 0 || currentSection == null) continue;
      final key = line.substring(0, eq).trim();
      final value = line.substring(eq + 1).trim();
      sections[currentSection]![key] = value;
    }
    return sections;
  }

  /// Pure parser for `animejanai.conf` (`config_version=3`).
  static List<QualitySlotSpec> parseAnimeJaNaiConf(String rawContent) {
    final sections = readConfSections(rawContent);
    final globalBackendRaw =
        (sections['global']?['backend'] ?? 'tensorrt').toLowerCase();
    final defaultBackend = switch (globalBackendRaw) {
      'directml' || 'dml' => QualityBackendKind.directMl,
      'glsl' => QualityBackendKind.glsl,
      _ => QualityBackendKind.tensorRt,
    };

    final specs = <QualitySlotSpec>[];

    for (final entry in sections.entries) {
      final match = slotHeaderPattern.firstMatch(entry.key);
      if (match == null) continue;
      final slotIndex = int.parse(match.group(1)!);
      final map = entry.value;
      final customId = _nonEmptyOrNull(map[kCustomSlotMarkerPrefix]);

      // Enumerate every chain index present in this slot (chain_1, chain_2,
      // chain_7, ...), mirroring `animejanai_rife_sync.lua` which matches
      // `^chain_%d+_rife=` for any chain number.
      final chainNumbers = <int>{};
      for (final key in map.keys) {
        final chainMatch = chainKeyPattern.firstMatch(key);
        if (chainMatch != null) {
          chainNumbers.add(int.parse(chainMatch.group(1)!.substring(6)));
        }
      }
      final orderedChains = chainNumbers.toList()..sort();

      var usesUpscale = false;
      var usesRife = false;
      var anyModelName = false;
      var experimentalModel = false;
      int? rifeChain;
      String? minResolution;
      String? maxResolution;
      var minArea = -1;
      var maxArea = -1;

      for (final chain in orderedChains) {
        final prefix = 'chain_${chain}_';
        final chainUpscale = _isYes(map['${prefix}upscale']);
        final chainRife = _isYes(map['${prefix}rife']);
        final modelName = (map['${prefix}model_1_name'] ?? '').trim();
        usesUpscale = usesUpscale || chainUpscale;
        usesRife = usesRife || chainRife;
        anyModelName = anyModelName || modelName.isNotEmpty;
        experimentalModel = experimentalModel || _isTestOnlyName(modelName);
        // RIFE factor comes from the first chain that actually enables RIFE.
        if (chainRife && rifeChain == null) rifeChain = chain;

        // Cross-chain resolution aggregation keeps the raw `WxH` strings:
        // the smallest declared lower bound and the largest declared upper
        // bound win. Missing/empty bounds never participate; on the max side
        // malformed or `0x0` upper bounds count as unset too, so an unset
        // chain can never beat a real bound. Single-chain slots with real
        // bounds keep the exact same values as before.
        final minRaw = _nonEmptyOrNull(map['${prefix}min_resolution']);
        final maxRaw = _nonEmptyOrNull(map['${prefix}max_resolution']);
        final chainMinArea = _resolutionArea(minRaw);
        final chainMaxArea = _resolutionArea(maxRaw);
        if (minRaw != null && (minResolution == null || chainMinArea < minArea)) {
          minResolution = minRaw;
          minArea = chainMinArea;
        }
        if (maxRaw != null &&
            chainMaxArea != _unsetResolutionArea &&
            (maxResolution == null || chainMaxArea > maxArea)) {
          maxResolution = maxRaw;
          maxArea = chainMaxArea;
        }
      }

      final rawName = (map['profile_name'] ?? '').trim();

      // Skip unconfigured placeholder slots such as `profile_name=New Profile`
      // that define no chain at all, or neither an upscale model nor RIFE.
      if (orderedChains.isEmpty ||
          (!usesUpscale && !usesRife && !anyModelName)) {
        continue;
      }

      final rifePrefix = rifeChain == null ? '' : 'chain_${rifeChain}_';
      final num =
          double.tryParse(map['${rifePrefix}rife_factor_numerator'] ?? '') ?? 2.0;
      final den =
          double.tryParse(map['${rifePrefix}rife_factor_denominator'] ?? '') ??
              1.0;
      final rifeFactor = usesRife && den > 0 ? num / den : 1.0;

      final tier = customId != null ? QualityTier.custom : switch (map[semanticSlotComment]) {
        'dualEngine' => QualityTier.flagship,
        'upscale' => QualityTier.upscaleOnly,
        'interpolate' => QualityTier.interpolationOnly,
        _ => switch ((usesUpscale, usesRife)) {
          (true, true) => QualityTier.flagship,
          (true, false) => QualityTier.upscaleOnly,
          (false, true) => QualityTier.interpolationOnly,
          (false, false) => QualityTier.custom,
        },
      };

      specs.add(
        QualitySlotSpec(
          slotIndex: slotIndex,
          name: rawName.isEmpty ? '槽位 $slotIndex' : rawName,
          tier: tier,
          backend: defaultBackend,
          usesUpscale: usesUpscale,
          usesRife: usesRife,
          rifeFactor: rifeFactor,
          minResolution: minResolution,
          maxResolution: maxResolution,
          isExperimental: experimentalModel || _isTestOnlyName(rawName) ||
              (customId != null && _isYes(map[experimentalSlotComment])),
          customSlotId: customId,
          speedPolicy: customId == null
              ? CustomSlotSpeedPolicy.followGlobalLock
              : CustomSlotSpeedPolicy.values
                    .where((policy) => policy.name == map[speedPolicyComment])
                    .firstOrNull ?? CustomSlotSpeedPolicy.followGlobalLock,
        ),
      );
    }

    specs.sort((a, b) => a.slotIndex.compareTo(b.slotIndex));
    return specs;
  }

  /// Sentinel area for missing, malformed, or `0x0` bounds. It sorts after
  /// every real bound so min-aggregation never picks it over a real lower
  /// bound; max-aggregation skips sentinel areas entirely (an unset upper
  /// bound does not participate, mirroring how min skips missing bounds).
  static const int _unsetResolutionArea = 1 << 62;

  /// Pixel area of a `WxH` constraint; missing, malformed, or `0x0` bounds
  /// return the [_unsetResolutionArea] sentinel.
  static int _resolutionArea(String? raw) {
    if (raw == null) return _unsetResolutionArea;
    final match = RegExp(r'^(\d+)x(\d+)$').firstMatch(raw);
    if (match == null) return _unsetResolutionArea;
    final w = int.parse(match.group(1)!);
    final h = int.parse(match.group(2)!);
    if (w == 0 || h == 0) return _unsetResolutionArea;
    return w * h;
  }

  /// Mirrors `animejanai_rife_sync.lua`: only `yes`/`true` (case-insensitive)
  /// enable a chain flag; `1` is deliberately not accepted.
  static bool _isYes(String? raw) {
    final norm = raw?.trim().toLowerCase();
    return norm == 'yes' || norm == 'true';
  }

  static bool _isTestOnlyName(String raw) {
    final norm = raw.toLowerCase();
    return norm.contains('test_only') || norm.contains('test-only');
  }

  static String? _nonEmptyOrNull(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _interruptWait();
    await _logSub?.cancel();
    await _telemetrySub?.cancel();
    await _pendingEngineWork;
    await _activeSlotController.close();
  }
}
