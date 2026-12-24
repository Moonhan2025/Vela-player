import 'dart:async';

import 'package:vela_core/vela_core.dart';

import 'danmaku_session/index.dart' show DanmakuSessionCoordinator;
import 'enhancement_coordinator.dart';
import 'track_presentation_coordinator.dart';
import 'workspace_library_coordinator.dart';

/// Coordinates M2-R08 / G7 single-series preferences without mutating any
/// global defaults (`AppSettingsStore`, `VelaEnhancementStore`, or
/// `DiskDanmakuBindingStore.danmakuPreferences`).
///
/// Every series switch or local non-catalog playback resets all 8 preference
/// fields back to global defaults plus the newly active series'
/// `resolvedPreference(resolvedSeriesId)` (honoring 3A reversible merges).
class SeriesPreferenceCoordinator {
  SeriesPreferenceCoordinator({
    required this._workspaceLibrary,
    required EnhancementCoordinator enhancementCoordinator,
    required DanmakuSessionCoordinator danmakuCoordinator,
    required TrackPresentationCoordinator trackCoordinator,
    required this._readGeneration,
    required this._isCurrent,
  }) : _enhancement = enhancementCoordinator,
       _danmaku = danmakuCoordinator,
       _tracks = trackCoordinator;

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final EnhancementCoordinator _enhancement;
  final DanmakuSessionCoordinator _danmaku;
  final TrackPresentationCoordinator _tracks;
  final int Function() _readGeneration;
  final bool Function(int) _isCurrent;

  String? _activeSeriesId;
  SeriesPreference? _activePreference;
  int? _activeGeneration;
  bool _disposed = false;

  String? get activeSeriesId => _activeSeriesId;
  SeriesPreference? get activePreference => _activePreference;

  /// Loads `resolvedPreference(seriesId)` from SQLite and prepares/applies
  /// all 8 preference fields for [generation]. Pass `null` [seriesId] (or a
  /// series without saved preferences) to reset completely to global defaults.
  Future<SeriesPreference?> prepareForSeries({
    required String? seriesId,
    required int generation,
    SeriesPreference? preloadedPreference,
    bool applyLive = false,
    bool sameVerifiedTrack = true,
  }) async {
    if (_disposed || !_isCurrent(generation)) return null;
    final trimmed = seriesId?.trim();
    final canonical = (trimmed == null || trimmed.isEmpty) ? null : trimmed;

    SeriesPreference? resolved = preloadedPreference;
    if (resolved == null && canonical != null) {
      try {
        resolved = await _workspaceLibrary.readResolvedPreference(canonical);
      } catch (_) {
        resolved = null;
      }
    }
    if (_disposed || !_isCurrent(generation)) return null;

    await _applyResolved(
      seriesId: canonical,
      preference: resolved,
      generation: generation,
      applyLive: applyLive,
      sameVerifiedTrack: sameVerifiedTrack,
    );
    return resolved;
  }

  /// Applies a pre-resolved [preference] (or `null` for global defaults)
  /// immediately on the active playback session.
  Future<void> _applyResolved({
    required String? seriesId,
    required SeriesPreference? preference,
    required int generation,
    required bool applyLive,
    bool sameVerifiedTrack = true,
  }) async {
    if (_disposed || !_isCurrent(generation)) return;
    final previousSeries = _activeSeriesId;
    final generationChanged =
        _activeGeneration != null && _activeGeneration != generation;
    final identityChanged =
        previousSeries != null && previousSeries != seriesId;
    final explicitSeriesSwitch =
        generationChanged || identityChanged || !sameVerifiedTrack;
    final preserveSessionOverrides = !explicitSeriesSwitch;
    final seriesChanged = previousSeries != seriesId;
    _activeSeriesId = seriesId;
    _activePreference = preference;
    _activeGeneration = generation;

    if (applyLive) {
      await _tracks.applyLiveSeriesPreferences(
        preference,
        generation,
        preserveSessionOverrides: preserveSessionOverrides,
        sameVerifiedTrack: sameVerifiedTrack,
      );
    } else {
      _tracks.setSeriesPreferences(preference);
    }
    if (_disposed || !_isCurrent(generation)) return;

    await _danmaku.applySeriesDanmakuPreferences(
      preference,
      clearSourceAdjustments: seriesChanged,
      explicitSeriesSwitch: explicitSeriesSwitch,
      sameVerifiedTrack: sameVerifiedTrack,
    );
    if (_disposed || !_isCurrent(generation)) return;

    await _enhancement.applySeriesSlotOverride(
      preference?.slotRef,
      generation,
      applyNow: applyLive,
    );
  }

  /// Resets all ephemeral single-series overrides back to global defaults.
  Future<void> resetToGlobalDefaults(
    int generation, {
    bool applyLive = false,
    bool sameVerifiedTrack = true,
  }) async {
    if (_disposed) return;
    await _applyResolved(
      seriesId: null,
      preference: null,
      generation: generation,
      applyLive: applyLive,
      sameVerifiedTrack: sameVerifiedTrack,
    );
  }

  /// Refreshes active series preferences if [seriesCanonicalId] (or its merged
  /// root) is currently playing.
  Future<void> refreshIfActive(
    String seriesCanonicalId, {
    bool sameVerifiedTrack = true,
  }) async {
    if (_disposed) return;
    final active = _activeSeriesId;
    if (active == null) return;
    final repo = _workspaceLibrary.currentRepository;
    if (repo == null) return;
    final generation = _readGeneration();
    final resolvedTarget = await repo.readCatalogSnapshot((view) async {
      final engine = IdentityResolutionEngine(await view.overrides());
      final resolvedActive = engine.resolveSeries(active);
      final resolvedChanged = engine.resolveSeries(seriesCanonicalId);
      if (resolvedActive != resolvedChanged &&
          active != seriesCanonicalId &&
          resolvedActive != seriesCanonicalId) {
        return null;
      }
      return (
        seriesId: resolvedActive,
        pref: await view.resolvedPreference(resolvedActive),
      );
    });
    if (_disposed || resolvedTarget == null || !_isCurrent(generation)) return;
    await _applyResolved(
      seriesId: resolvedTarget.seriesId,
      preference: resolvedTarget.pref,
      generation: generation,
      applyLive: true,
      sameVerifiedTrack: sameVerifiedTrack,
    );
  }

  Future<SeriesPreference?> readResolvedPreference(String seriesCanonicalId) =>
      _workspaceLibrary.readResolvedPreference(seriesCanonicalId);

  Future<SeriesPreference?> readRawPreference(String seriesCanonicalId) =>
      _workspaceLibrary.readRawPreference(seriesCanonicalId);

  Future<void> saveSeriesPreference(
    String seriesCanonicalId,
    SeriesPreference? preference,
  ) =>
      _workspaceLibrary.saveSeriesPreference(seriesCanonicalId, preference);

  Future<void> clearSeriesPreference(String seriesCanonicalId) =>
      _workspaceLibrary.saveSeriesPreference(seriesCanonicalId, null);

  Future<void> setGlobalDanmakuOffsetMs(int offsetMs) =>
      _danmaku.setGlobalDanmakuOffsetMs(offsetMs);

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeSeriesId = null;
    _activePreference = null;
    _activeGeneration = null;
  }
}
