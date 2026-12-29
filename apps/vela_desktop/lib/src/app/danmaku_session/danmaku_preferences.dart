import 'dart:async';
import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/danmaku_style.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';

import 'binding_evidence.dart';
import 'session_lifecycle.dart';

/// Owns global and per-series style, filtering and relative source offsets.
final class DanmakuPreferences {
  DanmakuPreferences(this._session) {
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      _offlineArchiveMaxBytes = pipeline.offlineArchiveMaxBytes;
      pipeline.bindHiddenPosition(() =>
          _session.disposed || _danmakuVisible ? null : _session.readPosition());
    }
  }

  final SessionLifecycle _session;
  bool _danmakuVisible = true;
  bool _globalDanmakuVisible = true;
  int _globalDanmakuOffsetMs = 0;
  bool? _seriesDanmakuEnabled;
  int? _seriesDanmakuOffsetMs;
  DanmakuFilterConfig? _seriesDanmakuFilter;
  final Map<String, int> _sourceAdjustmentsMs = <String, int>{};
  final Set<String> _appliedExplicitOffsetSources = <String>{};
  final Map<String, int> _lastWrittenOffsetMs = <String, int>{};
  bool _syncingSourceOffsets = false;
  int? _offsetSessionGeneration;
  String? _offsetIdentityKey;
  DanmakuPresentationStyle _danmakuStyle = defaultDanmakuPresentationStyle;
  DanmakuPresentationExtension _presentationExtension = DanmakuPresentationExtension.defaults;
  int _offlineArchiveMaxBytes = kDefaultOfflineArchiveMaxBytes;
  DanmakuFilterConfig _globalDanmakuFilter = DanmakuFilterConfig.defaults;
  DanmakuFilterConfig _fallbackDanmakuFilter = DanmakuFilterConfig.defaults;
  Future<void>? _danmakuPreferencesLoad;

  void clearWrittenOffsets() => _lastWrittenOffsetMs.clear();

  void forgetSupplementOffset() {
    _sourceAdjustmentsMs.remove(VelaDanmakuPipeline.supplementalSourceId);
    _appliedExplicitOffsetSources.remove(VelaDanmakuPipeline.supplementalSourceId);
  }

  void onSourcesChanged() {
    if (!_syncingSourceOffsets) unawaited(syncAllSourceOffsets());
  }

  Future<void> loadPreferences() => _danmakuPreferencesLoad ??= _loadDanmakuPreferences();

  /// Keep a single load barrier while replacing memoized profile data.
  Future<void> reloadAfterProfileImport() async {
    await _danmakuPreferencesLoad;
    if (_session.disposed) return;
    await (_danmakuPreferencesLoad = _reloadImportedPreferences());
  }

  Future<void> _reloadImportedPreferences() async {
    final bindings = _session.bindings;
    if (bindings is DiskDanmakuBindingStore) await bindings.reload();
    if (_session.disposed) return;
    await _session.blockRules.reload();
    if (_session.disposed) return;
    _lastWrittenOffsetMs.clear();
    await _loadDanmakuPreferences(replaceSourceStates: true);
    if (_session.disposed) return;
    _session.settingsChanged();
    _session.onChanged();
  }

  bool get danmakuVisible => _danmakuVisible;
  double get danmakuOpacity => danmakuFilterConfig.opacity;
  double get danmakuDisplayArea => danmakuFilterConfig.displayArea;
  double get danmakuFontScale => danmakuFilterConfig.fontScale;
  double get danmakuScrollSpeed => _danmakuStyle.scrollSpeed;
  bool get danmakuScaleWithScreen => _danmakuStyle.scaleWithScreen;
  bool get danmakuAvoidSubtitles => _danmakuStyle.avoidSubtitles;
  String get danmakuFontFamily => _danmakuStyle.fontFamily;
  bool get danmakuBold => danmakuFilterConfig.fontWeightIndex == 2;
  DanmakuStrokeStyle get danmakuStrokeStyle =>
      danmakuFilterConfig.strokeEnabled ? _danmakuStyle.strokeStyle : DanmakuStrokeStyle.none;
  DanmakuFilterConfig get danmakuFilterConfig => _session.pipeline is VelaDanmakuPipeline
      ? (_session.pipeline as VelaDanmakuPipeline).filterConfig
      : _fallbackDanmakuFilter;

  /// Denoising aggressiveness for the three-layer danmaku deduplicator.
  ///
  /// This is the frozen entry point for the settings UI: it routes through
  /// [updateDanmakuFilter] so `DanmakuFilterConfig.deduplicate` and
  /// `dedupStrength` stay in sync via `copyWith`.
  Future<void> setDanmakuDedupStrength(DanmakuDedupStrength strength) async {
    await updateDanmakuFilter((config) => config.copyWith(dedupStrength: strength));
  }

  /// Currently effective deduplication aggressiveness.
  DanmakuDedupStrength get danmakuDedupStrength => danmakuFilterConfig.effectiveDedupStrength;

  bool get globalDanmakuVisible => _globalDanmakuVisible;
  int get globalDanmakuOffsetMs => _globalDanmakuOffsetMs;
  DanmakuFilterConfig get globalDanmakuFilterConfig => _globalDanmakuFilter;
  int? get activeSeriesDanmakuOffsetMs => _seriesDanmakuOffsetMs;

  bool get inlineInteractionEnabled => _presentationExtension.inlineInteractionEnabled;
  bool get hdrAdaptiveEnabled => _presentationExtension.hdrAdaptiveEnabled;
  double get hdrAdaptiveStrength => _presentationExtension.hdrAdaptiveStrength;
  int get offlineArchiveMaxBytes => _offlineArchiveMaxBytes;

  Future<void> setOfflineArchiveMaxBytes(int maxBytes) async {
    if (_session.disposed || maxBytes <= 0) return;
    final clamped = maxBytes > kMaxOfflineArchiveMaxBytes ? kMaxOfflineArchiveMaxBytes : maxBytes;
    _offlineArchiveMaxBytes = clamped;
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.setOfflineArchiveMaxBytes(clamped);
    }
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_session.disposed) _session.onChanged();
  }

  Future<void> setInlineInteractionEnabled(bool enabled) async {
    if (_session.disposed || _presentationExtension.inlineInteractionEnabled == enabled) {
      return;
    }
    _presentationExtension = _presentationExtension.copyWith(inlineInteractionEnabled: enabled);
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_session.disposed) _session.onChanged();
  }

  Future<void> setHdrAdaptiveEnabled(bool enabled) async {
    if (_session.disposed || _presentationExtension.hdrAdaptiveEnabled == enabled) {
      return;
    }
    _presentationExtension = _presentationExtension.copyWith(hdrAdaptiveEnabled: enabled);
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_session.disposed) _session.onChanged();
  }

  Future<void> setHdrAdaptiveStrength(double strength) async {
    if (_session.disposed || !strength.isFinite) return;
    final clamped = strength.clamp(0.0, 1.0);
    if (_presentationExtension.hdrAdaptiveStrength == clamped) return;
    _presentationExtension = _presentationExtension.copyWith(hdrAdaptiveStrength: clamped);
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_session.disposed) _session.onChanged();
  }

  void toggleDanmakuVisible() {
    _danmakuVisible = !_danmakuVisible;
    if (!_danmakuVisible) _session.cancelQuotaRecovery();
    final generation = _session.generation;
    if (_seriesDanmakuEnabled == null) {
      _globalDanmakuVisible = _danmakuVisible;
    }
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(mediaActive: _session.mediaVisible, danmakuEnabled: _danmakuVisible));
      final item = _session.item;
      if (_danmakuVisible && item != null && _session.mediaVisible) {
        unawaited(() async {
          await _session.pendingLoad;
          if (_session.isCurrent(generation) &&
              _danmakuVisible &&
              _session.mediaVisible &&
              _session.pendingLoad == null &&
              pipeline.canQuerySidecar &&
              pipeline.isSourceEnabled('danmu_api') &&
              !hasMatchedRemoteDanmaku(pipeline)) {
            _session.loadForCurrent(item, generation);
          }
        }());
      }
    }
    _session.settingsChanged();
    _session.onChanged();
  }

  Future<void> setGlobalDanmakuOffsetMs(int offsetMs) async {
    if (_session.disposed || _globalDanmakuOffsetMs == offsetMs) return;
    _syncOffsetGeneration();
    _globalDanmakuOffsetMs = offsetMs;
    _lastWrittenOffsetMs.clear();
    await syncAllSourceOffsets();
  }

  String? _identityKeyForOffsets(MediaEpisodeIdentity? identity) {
    if (identity == null) return null;
    return <Object?>[
      identity.episodeKey,
      identity.series.canonicalId,
      identity.series.bangumiId,
      identity.series.seriesKey,
      identity.partialFileHash16Mb,
    ].join('|');
  }

  bool _syncOffsetGeneration() {
    final generation = _session.generation;
    if (_offsetSessionGeneration == null) {
      _offsetSessionGeneration = generation;
      _offsetIdentityKey = _identityKeyForOffsets(_session.identity);
      return false;
    }
    if (_offsetSessionGeneration == generation) return false;
    _offsetSessionGeneration = generation;
    _offsetIdentityKey = _identityKeyForOffsets(_session.identity);
    _sourceAdjustmentsMs.clear();
    _lastWrittenOffsetMs.clear();
    return true;
  }

  void observeIdentityForOffsets(MediaEpisodeIdentity? identity, int generation) {
    final nextKey = _identityKeyForOffsets(identity);
    if (_offsetSessionGeneration == null || _offsetSessionGeneration != generation) {
      _offsetSessionGeneration = generation;
      _offsetIdentityKey = nextKey;
      return;
    }
    final previousKey = _offsetIdentityKey;
    if (previousKey == null) {
      _offsetIdentityKey = nextKey;
      return;
    }
    if (nextKey == previousKey) return;
    _offsetIdentityKey = nextKey;
    _sourceAdjustmentsMs.clear();
    _lastWrittenOffsetMs.clear();
    unawaited(syncAllSourceOffsets());
  }

  /// Applies single-series danmaku overrides ephemerally without modifying
  /// global defaults ([_globalDanmakuVisible], [_globalDanmakuOffsetMs],
  /// [_globalDanmakuFilter], or `DiskDanmakuBindingStore`).
  Future<void> applySeriesDanmakuPreferences(
    SeriesPreference? pref, {
    bool clearSourceAdjustments = true,
    bool explicitSeriesSwitch = false,
    bool sameVerifiedTrack = true,
  }) async {
    if (_session.disposed) return;
    final generationChanged = _syncOffsetGeneration();
    final shouldClear = generationChanged || explicitSeriesSwitch || !sameVerifiedTrack;
    if (shouldClear) {
      _sourceAdjustmentsMs.clear();
    }
    _lastWrittenOffsetMs.clear();
    _seriesDanmakuEnabled = pref?.danmakuEnabled;
    _seriesDanmakuOffsetMs = pref?.danmakuOffsetMs;
    _seriesDanmakuFilter = pref?.danmakuFilter;

    final effectiveVisible = _seriesDanmakuEnabled ?? _globalDanmakuVisible;
    if (_danmakuVisible != effectiveVisible) {
      _danmakuVisible = effectiveVisible;
      if (!_danmakuVisible) _session.cancelQuotaRecovery();
      final pipeline = _session.pipeline;
      if (pipeline is VelaDanmakuPipeline) {
        await pipeline.updatePlaybackActivity(mediaActive: _session.mediaVisible, danmakuEnabled: _danmakuVisible);
      }
      if (!_session.disposed) {
        _session.settingsChanged();
        _session.onChanged();
      }
    }

    final effectiveFilter = _seriesDanmakuFilter ?? _globalDanmakuFilter;
    if (!_sameFilterConfig(danmakuFilterConfig, effectiveFilter)) {
      await _applyDanmakuPreferences(effectiveFilter, persist: false);
    }
    await syncAllSourceOffsets();
  }

  static bool _sameFilterConfig(DanmakuFilterConfig a, DanmakuFilterConfig b) =>
      identical(a, b) || jsonEncode(a.toJson()) == jsonEncode(b.toJson());

  void setDanmakuOpacity(double opacity) {
    unawaited(updateDanmakuFilter((config) => config.copyWith(opacity: opacity.clamp(0.1, 1.0))));
  }

  void setDanmakuDisplayArea(double area) {
    unawaited(updateDanmakuFilter((config) => config.copyWith(displayArea: area.clamp(0.15, 1.0))));
  }

  void setDanmakuFontScale(double scale) {
    unawaited(updateDanmakuFilter((config) => config.copyWith(fontScale: scale.clamp(0.3, 2.0))));
  }

  void setDanmakuScrollSpeed(double speed) => _setDanmakuStyle(scrollSpeed: speed.clamp(0.5, 2.0));

  void setDanmakuScaleWithScreen(bool value) => _setDanmakuStyle(scaleWithScreen: value);

  void setDanmakuAvoidSubtitles(bool value) => _setDanmakuStyle(avoidSubtitles: value);

  void setDanmakuFontFamily(String family) => _setDanmakuStyle(fontFamily: family);

  void setDanmakuBold(bool value) {
    unawaited(updateDanmakuFilter((config) => config.copyWith(fontWeightIndex: value ? 2 : 0)));
  }

  void setDanmakuStrokeStyle(DanmakuStrokeStyle style) {
    if (style != DanmakuStrokeStyle.none) {
      _setDanmakuStyle(strokeStyle: style, publish: false);
    }
    unawaited(
      updateDanmakuFilter(
        (config) => config.copyWith(
          strokeEnabled: style != DanmakuStrokeStyle.none,
          strokeWidth: switch (style) {
            DanmakuStrokeStyle.heavy => 3.5,
            DanmakuStrokeStyle.outline => DanmakuFilterConfig.defaults.strokeWidth,
            _ => config.strokeWidth,
          },
        ),
      ),
    );
  }

  void resetDanmakuStyleDefaults() {
    _danmakuStyle = defaultDanmakuPresentationStyle;
    unawaited(updateDanmakuFilter((_) => DanmakuFilterConfig.defaults));
  }

  Future<void> updateDanmakuFilter(DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate) async {
    if (_session.disposed) return;
    final next = mutate(danmakuFilterConfig);
    _globalDanmakuFilter = next;
    await _applyDanmakuPreferences(next, persist: true);
  }

  void _setDanmakuStyle({
    double? scrollSpeed,
    bool? scaleWithScreen,
    bool? avoidSubtitles,
    String? fontFamily,
    DanmakuStrokeStyle? strokeStyle,
    bool publish = true,
  }) {
    if (_session.disposed) return;
    _danmakuStyle = (
      scrollSpeed: scrollSpeed ?? _danmakuStyle.scrollSpeed,
      scaleWithScreen: scaleWithScreen ?? _danmakuStyle.scaleWithScreen,
      avoidSubtitles: avoidSubtitles ?? _danmakuStyle.avoidSubtitles,
      fontFamily: fontFamily ?? _danmakuStyle.fontFamily,
      strokeStyle: strokeStyle ?? _danmakuStyle.strokeStyle,
    );
    if (publish) unawaited(updateDanmakuFilter((config) => config));
  }

  Future<void> _loadDanmakuPreferences({bool replaceSourceStates = false}) async {
    final store = _session.bindings;
    if (store is! DiskDanmakuBindingStore) return;
    final initialFilter = danmakuFilterConfig;
    final initialStyle = _danmakuStyle;
    await store.load();
    if (_session.disposed || !identical(initialFilter, danmakuFilterConfig) || initialStyle != _danmakuStyle) {
      return;
    }
    final pipeline = _session.pipeline;
    if (pipeline is VelaDanmakuPipeline && (replaceSourceStates || store.danmakuSourceStates.isNotEmpty)) {
      pipeline.applySourceStates(store.danmakuSourceStates, replace: replaceSourceStates);
    }
    final saved = store.danmakuPreferences;
    if (saved == null) return;
    _presentationExtension = DanmakuPresentationExtension.fromJson(saved);
    final rawMaxBytes = saved['offlineArchiveMaxBytes'];
    if (rawMaxBytes is int && rawMaxBytes > 0) {
      _offlineArchiveMaxBytes = rawMaxBytes > kMaxOfflineArchiveMaxBytes ? kMaxOfflineArchiveMaxBytes : rawMaxBytes;
      if (pipeline is VelaDanmakuPipeline) {
        await pipeline.setOfflineArchiveMaxBytes(_offlineArchiveMaxBytes);
      }
    }
    final speed = saved['scrollSpeed'];
    final family = saved['fontFamily'];
    final style = DanmakuStrokeStyle.values.where((value) => value.name == saved['strokeStyle']).firstOrNull;
    _setDanmakuStyle(
      scrollSpeed: speed is num && speed.isFinite ? speed.toDouble().clamp(0.5, 2.0) : null,
      scaleWithScreen: saved['scaleWithScreen'] is bool ? saved['scaleWithScreen'] as bool : null,
      avoidSubtitles: saved['avoidSubtitles'] is bool ? saved['avoidSubtitles'] as bool : null,
      fontFamily: family is String && family.isNotEmpty ? family : null,
      strokeStyle: style == DanmakuStrokeStyle.none ? null : style,
      publish: false,
    );
    final config = DanmakuFilterConfig.fromJson(saved);
    final effective = style == DanmakuStrokeStyle.none && !saved.containsKey('strokeEnabled')
        ? config.copyWith(strokeEnabled: false)
        : config;
    _globalDanmakuFilter = effective;
    if (_seriesDanmakuFilter == null) {
      await _applyDanmakuPreferences(effective, persist: false);
    }
  }

  Future<void> _applyDanmakuPreferences(DanmakuFilterConfig config, {required bool persist}) async {
    final pipeline = _session.pipeline;
    final Future<void> applied;
    if (pipeline is VelaDanmakuPipeline) {
      applied = pipeline.updateFilter(config, presentationStyle: _danmakuStyle);
      _session.replaceSources(pipeline.currentSources, pipeline.currentDensityBuckets);
    } else {
      _fallbackDanmakuFilter = config;
      applied = pipeline.updateFilter(config);
    }
    final store = _session.bindings;
    final saved = persist && store is DiskDanmakuBindingStore
        ? store.saveDanmakuPreferences({
            ...config.toJson(),
            'scrollSpeed': _danmakuStyle.scrollSpeed,
            'scaleWithScreen': _danmakuStyle.scaleWithScreen,
            'avoidSubtitles': _danmakuStyle.avoidSubtitles,
            'fontFamily': _danmakuStyle.fontFamily,
            'strokeStyle': _danmakuStyle.strokeStyle.name,
            ..._presentationExtension.toJson(),
            'offlineArchiveMaxBytes': _offlineArchiveMaxBytes,
          })
        : null;
    _session.settingsChanged();
    await applied;
    await saved;
  }

  Future<void> adjustSourceOffset(String sourceId, Duration delta) async {
    _syncOffsetGeneration();
    observeIdentityForOffsets(_session.identity, _session.generation);
    final source = _session.danmakuSources.where((s) => s.sourceId == sourceId).firstOrNull;
    if (source == null) return;
    final base = resolveEffectiveDanmakuOffsetMs(
      globalOffsetMs: _globalDanmakuOffsetMs,
      seriesOffsetMs: _seriesDanmakuOffsetMs,
    );
    // The primary can still be awaiting its stream echo. Only the supplement
    // has its own alignment clock when an explicit base has been written.
    final current = sourceId == VelaDanmakuPipeline.supplementalSourceId
        ? source.offset.inMilliseconds
        : _lastWrittenOffsetMs[sourceId] ?? source.offset.inMilliseconds;
    final adjustment = _sourceAdjustmentsMs[sourceId] ?? (current - base);
    final nextAdjustment = adjustment + delta.inMilliseconds;
    _sourceAdjustmentsMs[sourceId] = nextAdjustment;
    final effectiveMs = resolveEffectiveDanmakuOffsetMs(
      globalOffsetMs: _globalDanmakuOffsetMs,
      seriesOffsetMs: _seriesDanmakuOffsetMs,
      sourceAdjustmentMs: nextAdjustment,
    );
    _appliedExplicitOffsetSources.add(sourceId);
    _lastWrittenOffsetMs[sourceId] = effectiveMs;
    await _session.pipeline.setSourceOffset(sourceId, Duration(milliseconds: effectiveMs));
  }

  Future<void> syncAllSourceOffsets() async {
    if (_session.disposed || _syncingSourceOffsets) return;
    _syncOffsetGeneration();
    _syncingSourceOffsets = true;
    try {
      for (final source in _session.danmakuSources.toList(growable: false)) {
        if (_session.disposed) break;
        if (source.sourceId == 'user_local') continue;
        final hasAdjustment = _sourceAdjustmentsMs.containsKey(source.sourceId);
        if (source.sourceId == VelaDanmakuPipeline.supplementalSourceId && !hasAdjustment) {
          continue; // Already relative to the primary clock.
        }
        final hasExplicit = _seriesDanmakuOffsetMs != null || _globalDanmakuOffsetMs != 0 || hasAdjustment;
        if (hasExplicit) {
          final targetMs = resolveEffectiveDanmakuOffsetMs(
            globalOffsetMs: _globalDanmakuOffsetMs,
            seriesOffsetMs: _seriesDanmakuOffsetMs,
            sourceAdjustmentMs: _sourceAdjustmentsMs[source.sourceId] ?? 0,
          );
          _appliedExplicitOffsetSources.add(source.sourceId);
          final alreadyWritten = _lastWrittenOffsetMs[source.sourceId] == targetMs;
          if (!alreadyWritten || source.offset.inMilliseconds != targetMs) {
            _lastWrittenOffsetMs[source.sourceId] = targetMs;
            await _session.pipeline.setSourceOffset(source.sourceId, Duration(milliseconds: targetMs));
          }
        } else if (_appliedExplicitOffsetSources.remove(source.sourceId)) {
          _lastWrittenOffsetMs.remove(source.sourceId);
          if (source.offset != Duration.zero) {
            await _session.pipeline.setSourceOffset(source.sourceId, Duration.zero);
          }
        }
      }
    } finally {
      _syncingSourceOffsets = false;
    }
  }
}
