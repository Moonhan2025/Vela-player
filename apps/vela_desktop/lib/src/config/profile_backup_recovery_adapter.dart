import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:vela_core/vela_core.dart';

import '../storage/legacy_library_migration.dart';

/// Complete pre-import SQLite snapshot for the tables mutated by
/// `.vela-profile` imports. Never captures or touches DPAPI secrets,
/// `offline_danmaku_index`, or `pending_playback_reports`.
final class ProfileSqliteRollbackSnapshot {
  const ProfileSqliteRollbackSnapshot({
    this.watchHistory = const <LibraryWatchRecord>[],
    this.pendingWatch = const <PendingWatchRecord>[],
    this.episodeBindings = const <ProfileEpisodeBindingSnapshot>[],
    this.seriesBindings = const <DanmakuSeriesBinding>[],
    this.manualBangumiBindings = const <ProfileManualBindingSnapshot>[],
    this.seriesPreferences = const <ProfileSeriesPreferenceSnapshot>[],
    this.identityOverrides = const <IdentityOverride>[],
    this.endpoints = const <MediaSourceEndpoint>[],
    this.removedEndpointItems = const <SourceItemRef>[],
    this.removedEndpointFacts = const <SourceItemFacts>[],
  });

  final List<LibraryWatchRecord> watchHistory;
  final List<PendingWatchRecord> pendingWatch;
  final List<ProfileEpisodeBindingSnapshot> episodeBindings;
  final List<DanmakuSeriesBinding> seriesBindings;
  final List<ProfileManualBindingSnapshot> manualBangumiBindings;
  final List<ProfileSeriesPreferenceSnapshot> seriesPreferences;
  final List<IdentityOverride> identityOverrides;
  final List<MediaSourceEndpoint> endpoints;
  final List<SourceItemRef> removedEndpointItems;
  final List<SourceItemFacts> removedEndpointFacts;

  String toJsonString() => jsonEncode(toJson());

  Map<String, Object?> toJson() => <String, Object?>{
    'version': 1,
    'watchHistory': [for (final row in watchHistory) _encodeWatch(row)],
    'pendingWatch': [for (final row in pendingWatch) _encodePendingWatch(row)],
    'episodeBindings': [
      for (final row in episodeBindings)
        <String, Object?>{
          'binding': row.binding.toJson(),
          if (row.evidence != null) 'evidence': row.evidence,
        },
    ],
    'seriesBindings': [for (final row in seriesBindings) row.toJson()],
    'manualBangumiBindings': [
      for (final row in manualBangumiBindings)
        <String, Object?>{
          'scope': row.scope,
          'binding': row.binding.toJson(),
        },
    ],
    'seriesPreferences': [
      for (final row in seriesPreferences)
        <String, Object?>{
          'seriesId': row.seriesId,
          'preference': row.preference.toJson(),
        },
    ],
    'identityOverrides': [
      for (final row in identityOverrides) _encodeOverride(row),
    ],
    'endpoints': [for (final ep in endpoints) ep.toJson()],
    'removedEndpointItems': [
      for (final item in removedEndpointItems) _encodeSourceItem(item),
    ],
    'removedEndpointFacts': [
      for (final facts in removedEndpointFacts) _encodeSourceFacts(facts),
    ],
  };

  static ProfileSqliteRollbackSnapshot fromJsonString(String rawJson) {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Invalid SQLite rollback snapshot.');
    }
    return ProfileSqliteRollbackSnapshot(
      watchHistory: [
        for (final row in _listOfMaps(decoded['watchHistory']))
          _decodeWatch(row),
      ],
      pendingWatch: [
        for (final row in _listOfMaps(decoded['pendingWatch']))
          _decodePendingWatch(row),
      ],
      episodeBindings: [
        for (final row in _listOfMaps(decoded['episodeBindings']))
          (
            binding: DanmakuEpisodeBinding.fromJson(row['binding'])!,
            evidence: row['evidence'] is Map<String, Object?>
                ? Map<String, Object?>.of(
                    row['evidence'] as Map<String, Object?>,
                  )
                : null,
          ),
      ],
      seriesBindings: [
        for (final row in _listOfMaps(decoded['seriesBindings']))
          DanmakuSeriesBinding.fromJson(row)!,
      ],
      manualBangumiBindings: [
        for (final row in _listOfMaps(decoded['manualBangumiBindings']))
          (
            scope: row['scope'] as String,
            binding: ManualBangumiSeriesBinding.fromJson(row['binding'])!,
          ),
      ],
      seriesPreferences: [
        for (final row in _listOfMaps(decoded['seriesPreferences']))
          (
            seriesId: row['seriesId'] as String,
            preference: SeriesPreference.fromJson(row['preference']),
          ),
      ],
      identityOverrides: [
        for (final row in _listOfMaps(decoded['identityOverrides']))
          _decodeOverride(row),
      ],
      endpoints: [
        for (final row in _listOfMaps(decoded['endpoints']))
          MediaSourceEndpoint.fromJson(row),
      ],
      removedEndpointItems: [
        for (final row in _listOfMaps(decoded['removedEndpointItems']))
          _decodeSourceItem(row),
      ],
      removedEndpointFacts: [
        for (final row in _listOfMaps(decoded['removedEndpointFacts']))
          _decodeSourceFacts(row),
      ],
    );
  }
}

typedef ProfileEpisodeBindingSnapshot = ({
  DanmakuEpisodeBinding binding,
  HistoryRow? evidence,
});

typedef ProfileManualBindingSnapshot = ({
  String scope,
  ManualBangumiSeriesBinding binding,
});

typedef ProfileSeriesPreferenceSnapshot = ({
  String seriesId,
  SeriesPreference preference,
});

/// Pre-validated Stage 0 SQLite import plan produced without writing to disk
/// or mutating database state.
final class ProfileSqlitePreflightPlan {
  const ProfileSqlitePreflightPlan({
    required this.clearPortableManualBindings,
    required this.manualBindingsToPut,
    required this.clearSeriesPreferences,
    required this.seriesPreferencesToPut,
    required this.clearActiveOverrides,
    required this.overridesToAppend,
    required this.endpointIdsToRemoveWithoutCreds,
    required this.endpointsToPut,
    required this.warnings,
  });

  final bool clearPortableManualBindings;
  final List<ManualBangumiSeriesBinding> manualBindingsToPut;
  final bool clearSeriesPreferences;
  final List<ProfileSeriesPreferenceSnapshot> seriesPreferencesToPut;
  final bool clearActiveOverrides;
  final List<IdentityOverride> overridesToAppend;
  final List<String> endpointIdsToRemoveWithoutCreds;
  final List<MediaSourceEndpoint> endpointsToPut;
  final List<String> warnings;
}

/// Captures SQLite before-images, validates/remaps v2 partitions during Stage 0,
/// executes atomic Stage 2 writes, and performs idempotent Stage 4 rollback
/// strictly through [LibraryRepository] / [LibraryM3Repository].
final class ProfileBackupRecoveryAdapter {
  const ProfileBackupRecoveryAdapter();

  static const int _rollbackVerificationRetryLimit = 1;

  /// Reads a single consistent before-image of all SQLite tables potentially
  /// affected by importing [profile].
  Future<ProfileSqliteRollbackSnapshot> captureBeforeImage(
    LibrarySnapshot view,
    VelaProfileBackup profile,
  ) async {
    final watchHistory = await view.watchHistory();
    final pendingWatch = await view.pendingWatch();
    final episodeBindings = await view.episodeBindings();
    final evidenceByKey = <String, HistoryRow>{};
    if (view is BindingEvidenceView) {
      final rows = await (view as BindingEvidenceView).bindingEvidence();
      for (final row in rows) {
        final mediaId = row['mediaCanonicalId'];
        final episodeKey = row['episodeKey'];
        if (mediaId is String && episodeKey is String) {
          final key = DanmakuBindingKey(
            mediaCanonicalId: mediaId,
            episodeKey: episodeKey,
          ).storageKey;
          evidenceByKey[key] = Map<String, Object?>.of(row);
        }
      }
    }
    final seriesBindings = await view.seriesBindings();
    final manualMap = await view.manualBangumiBindings();
    final preferencesMap = await _readAllPreferences(view);
    final overrides = await view.overrides();
    final endpoints = await view.endpoints();

    final removedEndpointIds = <String>{
      if (profile.remoteEndpoints != null && profile.remoteEndpoints!.isEmpty)
        for (final ep in endpoints)
          if (ep.kind == MediaSourceKind.privateCloud &&
              ep.credentialRef == null)
            ep.endpointId,
    };

    final removedItems = <SourceItemRef>[];
    final removedFacts = <SourceItemFacts>[];
    if (removedEndpointIds.isNotEmpty) {
      final allItems = await view.sourceItems();
      for (final item in allItems) {
        if (removedEndpointIds.contains(item.endpointId)) {
          removedItems.add(item);
        }
      }
      if (view is LibraryCatalogSnapshot && removedItems.isNotEmpty) {
        final factsMap = await view.factsForKeys(removedItems.map((e) => e.key));
        removedFacts.addAll(factsMap.values);
      }
    }

    return ProfileSqliteRollbackSnapshot(
      watchHistory: watchHistory,
      pendingWatch: pendingWatch,
      episodeBindings: [
        for (final b in episodeBindings)
          (binding: b, evidence: evidenceByKey[b.key.storageKey]),
      ],
      seriesBindings: seriesBindings,
      manualBangumiBindings: [
        for (final entry in manualMap.entries)
          (scope: entry.key, binding: entry.value),
      ],
      seriesPreferences: [
        for (final entry in preferencesMap.entries)
          (seriesId: entry.key, preference: entry.value),
      ],
      identityOverrides: overrides,
      endpoints: endpoints,
      removedEndpointItems: removedItems,
      removedEndpointFacts: removedFacts,
    );
  }

  /// Stage 0 preflight for v2 SQLite partitions.
  ///
  /// Detects cycles and invalid references in `identityOverrides`, enforces
  /// remote endpoint credential protection (ruling 3A), resolves `slotRef`
  /// against effective custom slots while preserving valid local slots with
  /// warnings, and builds deterministic ID/sequence remappings.
  ProfileSqlitePreflightPlan buildPreflightPlan({
    required VelaProfileBackup profile,
    required ProfileSqliteRollbackSnapshot before,
    required Set<String> effectiveCustomSlotIds,
    required String operationId,
  }) {
    final warnings = <String>[];

    // 1. Validate & plan remoteEndpoints (3A credential preservation).
    final existingEndpointsById = <String, MediaSourceEndpoint>{
      for (final ep in before.endpoints) ep.endpointId: ep,
    };
    final endpointIdsToRemoveWithoutCreds = <String>[];
    final endpointsToPut = <MediaSourceEndpoint>[];
    if (profile.remoteEndpoints case final importedEndpoints?) {
      if (importedEndpoints.isEmpty) {
        for (final ep in before.endpoints) {
          if (ep.kind == MediaSourceKind.privateCloud &&
              ep.credentialRef == null) {
            endpointIdsToRemoveWithoutCreds.add(ep.endpointId);
          }
        }
      } else {
        final seenEndpointIds = <String>{};
        for (final entry in importedEndpoints) {
          if (!seenEndpointIds.add(entry.endpointId)) {
            throw FormatException('重复的远端片源端点 ID：${entry.endpointId}');
          }
          final existing = existingEndpointsById[entry.endpointId];
          if (existing != null && existing.kind == MediaSourceKind.localFile) {
            throw FormatException('远端片源端点 ${entry.endpointId} 与本机目录片源冲突。');
          }
          final protocol = MediaSourceProtocol.values.byName(entry.protocol);
          endpointsToPut.add(
            MediaSourceEndpoint(
              endpointId: entry.endpointId,
              kind: MediaSourceKind.privateCloud,
              displayName: entry.displayName,
              baseUri: Uri.parse(entry.baseUri),
              readOnly: entry.readOnly,
              supportsSearch:
                  protocol == MediaSourceProtocol.emby ||
                  protocol == MediaSourceProtocol.jellyfin,
              supportsBrowse: true,
              protocol: protocol,
              enabled: entry.enabled,
              // Never overwrite or delete an existing local credentialRef.
              credentialRef: existing?.credentialRef,
              lastScannedAt: existing?.lastScannedAt,
            ),
          );
        }
      }
    }

    // 2. Validate & plan identityOverrides (cycles, invalid refs, ID remap).
    var clearActiveOverrides = false;
    final overridesToAppend = <IdentityOverride>[];
    if (profile.identityOverrides case final importedOverrides?) {
      if (importedOverrides.isEmpty) {
        clearActiveOverrides = true;
      } else {
        final sorted = [...importedOverrides]
          ..sort((a, b) => a.sequence.compareTo(b.sequence));
        final seenIds = <String>{};
        final seenSequences = <int>{};
        final standaloneOverrides = <IdentityOverride>[];
        for (final entry in sorted) {
          if (!seenIds.add(entry.overrideId)) {
            throw FormatException('重复的合集覆盖记录 ID：${entry.overrideId}');
          }
          if (!seenSequences.add(entry.sequence)) {
            throw FormatException('重复的合集覆盖记录序号：${entry.sequence}');
          }
          standaloneOverrides.add(_toIdentityOverride(entry, entry.overrideId, entry.sequence));
        }
        // Validate standalone override graph before merging with local state.
        try {
          IdentityResolutionEngine(standaloneOverrides);
        } on ArgumentError catch (error) {
          throw FormatException('合集覆盖记录存在合并环或非法引用：${error.message}');
        }

        final existingById = <String, IdentityOverride>{
          for (final o in before.identityOverrides) o.overrideId: o,
        };
        final activeLocal = <IdentityOverride>[
          for (final o in before.identityOverrides)
            if (o.revertedAt == null) o,
        ];
        final usedIds = existingById.keys.toSet();
        var nextSeq = before.identityOverrides.isEmpty
            ? 1
            : before.identityOverrides.map((o) => o.sequence).reduce(math.max) +
                  1;

        for (final entry in sorted) {
          final existing = existingById[entry.overrideId];
          if (existing != null &&
              existing.revertedAt == null &&
              _sameOverrideDecision(existing, entry)) {
            // Identical active decision already exists locally: idempotent skip.
            continue;
          }
          var targetId = entry.overrideId;
          if (usedIds.contains(targetId)) {
            var suffix = 0;
            do {
              final tail = suffix == 0 ? operationId : '$operationId-$suffix';
              targetId = '${entry.overrideId}::imp::$tail';
              suffix++;
            } while (usedIds.contains(targetId));
          }
          usedIds.add(targetId);
          overridesToAppend.add(
            _toIdentityOverride(entry, targetId, nextSeq++),
          );
        }

        try {
          IdentityResolutionEngine([...activeLocal, ...overridesToAppend]);
        } on ArgumentError catch (error) {
          throw FormatException('导入后将产生合并环或冲突的覆盖记录：${error.message}');
        }
      }
    }

    // 3. Validate & plan manualBangumiBindings.
    final existingManualByScope = <String, ManualBangumiSeriesBinding>{
      for (final row in before.manualBangumiBindings) row.scope: row.binding,
    };
    var clearPortableManualBindings = false;
    final manualBindingsToPut = <ManualBangumiSeriesBinding>[];
    if (profile.manualBangumiBindings case final importedManual?) {
      if (importedManual.isEmpty) {
        clearPortableManualBindings = true;
      } else {
        for (final entry in importedManual) {
          final existing = existingManualByScope[entry.seriesScopeKey];
          final coverUrl =
              existing != null &&
                  existing.bangumiSubjectId == entry.bangumiSubjectId
              ? existing.bangumiCoverUrl
              : null;
          manualBindingsToPut.add(
            ManualBangumiSeriesBinding(
              seriesScopeKey: entry.seriesScopeKey,
              bangumiSubjectId: entry.bangumiSubjectId,
              bangumiChineseTitle: entry.bangumiChineseTitle,
              bangumiOriginalTitle: entry.bangumiOriginalTitle,
              bangumiCoverUrl: coverUrl,
              updatedAtUtcIso: entry.updatedAtUtcIso,
            ),
          );
        }
      }
    }

    // 4. Validate & plan seriesPreferences (including slotRef validation).
    final existingPrefsBySeries = <String, SeriesPreference>{
      for (final row in before.seriesPreferences) row.seriesId: row.preference,
    };
    var clearSeriesPreferences = false;
    final seriesPreferencesToPut = <ProfileSeriesPreferenceSnapshot>[];
    if (profile.seriesPreferences case final importedPrefs?) {
      if (importedPrefs.isEmpty) {
        clearSeriesPreferences = true;
      } else {
        for (final entry in importedPrefs) {
          final existing = existingPrefsBySeries[entry.seriesId];
          final requestedSlot = entry.slotRef;
          String? resolvedSlotRef;
          if (requestedSlot != null) {
            if (isValidSeriesSlotRef(requestedSlot, effectiveCustomSlotIds)) {
              resolvedSlotRef = requestedSlot;
            } else {
              warnings.add(
                '番剧 ${entry.seriesId} 引用的画质槽位「$requestedSlot」在当前配置中不存在，已保留现有有效档位。',
              );
              final existingSlot = existing?.slotRef;
              if (existingSlot != null &&
                  isValidSeriesSlotRef(existingSlot, effectiveCustomSlotIds)) {
                resolvedSlotRef = existingSlot;
              }
            }
          }
          seriesPreferencesToPut.add((
            seriesId: entry.seriesId,
            preference: SeriesPreference(
              audioLanguage: entry.audioLanguage,
              subtitleLanguage: entry.subtitleLanguage,
              subtitleDelayMs: entry.subtitleDelayMs,
              subtitleScale: entry.subtitleScale,
              danmakuEnabled: entry.danmakuEnabled,
              danmakuOffsetMs: entry.danmakuOffsetMs,
              danmakuFilter: entry.danmakuFilter,
              slotRef: resolvedSlotRef,
            ),
          ));
        }
      }
    }

    return ProfileSqlitePreflightPlan(
      clearPortableManualBindings: clearPortableManualBindings,
      manualBindingsToPut: List.unmodifiable(manualBindingsToPut),
      clearSeriesPreferences: clearSeriesPreferences,
      seriesPreferencesToPut: List.unmodifiable(seriesPreferencesToPut),
      clearActiveOverrides: clearActiveOverrides,
      overridesToAppend: List.unmodifiable(overridesToAppend),
      endpointIdsToRemoveWithoutCreds: List.unmodifiable(
        endpointIdsToRemoveWithoutCreds,
      ),
      endpointsToPut: List.unmodifiable(endpointsToPut),
      warnings: List.unmodifiable(warnings),
    );
  }

  /// Applies all planned v2 SQLite writes inside the active transaction.
  Future<void> applyV2Partitions(
    LibraryTransaction tx,
    ProfileSqlitePreflightPlan plan,
    DateTime nowUtc,
  ) async {
    if (plan.clearPortableManualBindings) {
      final existing = await tx.manualBangumiBindings();
      for (final scope in existing.keys) {
        if (ProfileManualBangumiBinding.isPortableManualScopeKey(scope)) {
          await tx.setManualBangumiBinding(scope, null);
        }
      }
    } else {
      for (final binding in plan.manualBindingsToPut) {
        await tx.setManualBangumiBinding(binding.seriesScopeKey, binding);
      }
    }

    if (plan.clearSeriesPreferences) {
      final existing = await _readAllPreferences(tx);
      for (final seriesId in existing.keys) {
        await tx.setPreference(seriesId, null);
      }
    } else {
      for (final entry in plan.seriesPreferencesToPut) {
        await tx.setPreference(entry.seriesId, entry.preference);
      }
    }

    if (plan.clearActiveOverrides) {
      final existing = await tx.overrides();
      for (final o in existing) {
        if (o.revertedAt == null) {
          final at = nowUtc.isBefore(o.createdAt) ? o.createdAt : nowUtc;
          await tx.revertOverride(o.overrideId, at);
        }
      }
    } else {
      for (final o in plan.overridesToAppend) {
        await tx.appendOverride(o);
      }
    }

    for (final endpointId in plan.endpointIdsToRemoveWithoutCreds) {
      await tx.removeEndpoint(endpointId);
    }
    for (final endpoint in plan.endpointsToPut) {
      await tx.putEndpoint(endpoint);
    }
  }

  /// Idempotently rolls back all SQLite tables captured in [snapshot] inside a
  /// single transaction and verifies restored consistency before returning.
  Future<void> rollbackAndVerify(
    LibraryTransaction tx,
    ProfileSqliteRollbackSnapshot snapshot,
    String operationId,
    DateTime nowUtc,
  ) async {
    for (var attempt = 0; ; attempt++) {
      await _applyRollbackOnce(tx, snapshot, operationId, nowUtc);
      if (await _verifyRollback(tx, snapshot)) return;
      if (attempt >= _rollbackVerificationRetryLimit) {
        throw StateError('SQLite rollback verification failed for $operationId');
      }
    }
  }

  Future<void> _applyRollbackOnce(
    LibraryTransaction tx,
    ProfileSqliteRollbackSnapshot snapshot,
    String operationId,
    DateTime nowUtc,
  ) async {
    // 1. Restore watch_history.
    final beforeWatchIds = <String, LibraryWatchRecord>{
      for (final row in snapshot.watchHistory) row.recordId: row,
    };
    for (final current in await tx.watchHistory()) {
      if (!beforeWatchIds.containsKey(current.recordId)) {
        await tx.removeWatch(current.recordId);
      }
    }
    for (final original in snapshot.watchHistory) {
      await tx.putWatch(original);
    }

    // 2. Restore pending_watch (no delete API in LibraryTransaction; new rows
    // inserted by the aborted import are transitioned to dismissed so active
    // pendingWatch queries match the before-image).
    final beforePendingById = <String, PendingWatchRecord>{
      for (final row in snapshot.pendingWatch) row.watch.recordId: row,
    };
    for (final current in await tx.pendingWatch()) {
      final original = beforePendingById[current.watch.recordId];
      if (original == null) {
        if (current.status != PendingWatchStatus.dismissed) {
          await tx.putPendingWatch(
            PendingWatchRecord(
              watch: current.watch,
              status: PendingWatchStatus.dismissed,
            ),
          );
        }
      } else {
        await tx.putPendingWatch(original);
      }
    }
    for (final original in snapshot.pendingWatch) {
      await tx.putPendingWatch(original);
    }

    // 3. Restore danmaku_episode_bindings + $.identity evidence.
    final beforeEpisodeByKey = <String, ProfileEpisodeBindingSnapshot>{
      for (final row in snapshot.episodeBindings) row.binding.key.storageKey: row,
    };
    for (final current in await tx.episodeBindings()) {
      if (!beforeEpisodeByKey.containsKey(current.key.storageKey)) {
        await tx.setEpisodeBinding(current.key, null);
      }
    }
    for (final row in snapshot.episodeBindings) {
      // Clear first so json_patch never retains keys added during import.
      await tx.setEpisodeBinding(row.binding.key, null);
      await tx.setEpisodeBinding(row.binding.key, row.binding);
      if (row.evidence != null && tx is BindingEvidenceWriter) {
        await (tx as BindingEvidenceWriter).setBindingEvidence(
          row.binding.key,
          row.evidence,
        );
      }
    }

    // 4. Restore danmaku_series_bindings.
    final beforeSeriesByKey = <String, DanmakuSeriesBinding>{
      for (final row in snapshot.seriesBindings)
        row.seriesKey.trim().toLowerCase(): row,
    };
    for (final current in await tx.seriesBindings()) {
      final key = current.seriesKey.trim().toLowerCase();
      if (!beforeSeriesByKey.containsKey(key)) {
        await tx.setSeriesBinding(key, null);
        await tx.setSeriesBinding(current.seriesKey, null);
      }
    }
    for (final original in snapshot.seriesBindings) {
      await tx.setSeriesBinding(
        original.seriesKey.trim().toLowerCase(),
        original,
      );
    }

    // 5. Restore manual_bangumi_bindings.
    final beforeManualByScope = <String, ManualBangumiSeriesBinding>{
      for (final row in snapshot.manualBangumiBindings) row.scope: row.binding,
    };
    for (final scope in (await tx.manualBangumiBindings()).keys) {
      if (!beforeManualByScope.containsKey(scope)) {
        await tx.setManualBangumiBinding(scope, null);
      }
    }
    for (final row in snapshot.manualBangumiBindings) {
      await tx.setManualBangumiBinding(row.scope, row.binding);
    }

    // 6. Restore series_preferences.
    final beforePrefsById = <String, SeriesPreference>{
      for (final row in snapshot.seriesPreferences) row.seriesId: row.preference,
    };
    final currentPrefs = await _readAllPreferences(tx);
    for (final seriesId in currentPrefs.keys) {
      if (!beforePrefsById.containsKey(seriesId)) {
        await tx.setPreference(seriesId, null);
      }
    }
    for (final row in snapshot.seriesPreferences) {
      await tx.setPreference(row.seriesId, row.preference);
    }

    // 7. Restore media_source_endpoints (+ any source items/facts of removed
    // unauthenticated remote endpoints). Never touch local credentials.
    final beforeEndpointsById = <String, MediaSourceEndpoint>{
      for (final ep in snapshot.endpoints) ep.endpointId: ep,
    };
    for (final current in await tx.endpoints()) {
      if (!beforeEndpointsById.containsKey(current.endpointId)) {
        await tx.removeEndpoint(current.endpointId);
      }
    }
    for (final original in snapshot.endpoints) {
      await tx.putEndpoint(original);
    }
    if (snapshot.removedEndpointItems.isNotEmpty) {
      final factsByKey = <SourceItemKey, SourceItemFacts>{
        for (final f in snapshot.removedEndpointFacts) f.sourceKey: f,
      };
      final batchesByEndpoint = <String, List<LibraryScanItem>>{};
      for (final item in snapshot.removedEndpointItems) {
        final facts = factsByKey[item.key];
        final canUseScanBatch =
            facts != null &&
            tx is LibraryCatalogTransaction &&
            item.seriesCanonicalId != null &&
            item.episodeKey != null &&
            LogicalEpisodeKey.isValid(
              item.seriesCanonicalId!,
              item.episodeKey!,
            );
        if (canUseScanBatch) {
          batchesByEndpoint
              .putIfAbsent(item.endpointId, () => <LibraryScanItem>[])
              .add((item: item, facts: facts, metadata: null));
        } else {
          await tx.putSourceItem(item);
        }
      }
      if (tx is LibraryCatalogTransaction) {
        for (final entry in batchesByEndpoint.entries) {
          await tx.applyScanBatch(
            LibraryScanBatch(
              endpointId: entry.key,
              scanSessionId: 'rollback-$operationId-${entry.key}',
              items: entry.value,
            ),
          );
        }
      }
    }

    // 8. Restore active identity_overrides state idempotently.
    final currentOverrides = await tx.overrides();
    final beforeOverrideIds = {
      for (final o in snapshot.identityOverrides) o.overrideId,
    };
    final currentById = <String, IdentityOverride>{
      for (final o in currentOverrides) o.overrideId: o,
    };
    for (final current in currentOverrides) {
      if (!beforeOverrideIds.contains(current.overrideId) &&
          !current.overrideId.startsWith('rollback-$operationId-') &&
          current.revertedAt == null) {
        final at = nowUtc.isBefore(current.createdAt)
            ? current.createdAt
            : nowUtc;
        await tx.revertOverride(current.overrideId, at);
      }
    }
    var nextSeq = currentOverrides.isEmpty
        ? 1
        : currentOverrides.map((o) => o.sequence).reduce(math.max) + 1;
    final activeBeforeSorted =
        snapshot.identityOverrides.where((o) => o.revertedAt == null).toList()
          ..sort((a, b) => a.sequence.compareTo(b.sequence));
    for (final orig in activeBeforeSorted) {
      final current = currentById[orig.overrideId];
      if (current != null && current.revertedAt == null) continue;
      final restoreId = 'rollback-$operationId-${orig.overrideId}';
      if (currentById.containsKey(restoreId)) continue;
      await tx.appendOverride(
        IdentityOverride(
          overrideId: restoreId,
          sequence: nextSeq++,
          kind: orig.kind,
          fromSeriesId: orig.fromSeriesId,
          toSeriesId: orig.toSeriesId,
          sourceKey: orig.sourceKey,
          createdAt: nowUtc.isBefore(orig.createdAt) ? orig.createdAt : nowUtc,
        ),
      );
    }
  }

  Future<bool> _verifyRollback(
    LibraryTransaction tx,
    ProfileSqliteRollbackSnapshot snapshot,
  ) async {
    const deepEquals = DeepCollectionEquality();

    final currentWatches = {
      for (final w in await tx.watchHistory()) w.recordId: w,
    };
    if (currentWatches.length != snapshot.watchHistory.length) return false;
    for (final orig in snapshot.watchHistory) {
      final curr = currentWatches[orig.recordId];
      if (curr == null ||
          curr.lastPositionMs != orig.lastPositionMs ||
          curr.durationMs != orig.durationMs ||
          !curr.lastOpenedAt.toUtc().isAtSameMomentAs(orig.lastOpenedAt.toUtc()) ||
          !deepEquals.equals(curr.toHistoryRow(), orig.toHistoryRow())) {
        return false;
      }
    }

    final currentPendingActive = {
      for (final p in await tx.pendingWatch())
        if (p.status == PendingWatchStatus.pending)
          p.watch.recordId: p.watch.toHistoryRow(),
    };
    final beforePendingActive = {
      for (final p in snapshot.pendingWatch)
        if (p.status == PendingWatchStatus.pending)
          p.watch.recordId: p.watch.toHistoryRow(),
    };
    if (!deepEquals.equals(currentPendingActive, beforePendingActive)) {
      return false;
    }

    final currentEpBindings = {
      for (final b in await tx.episodeBindings()) b.key.storageKey: b.toJson(),
    };
    final beforeEpBindings = {
      for (final b in snapshot.episodeBindings)
        b.binding.key.storageKey: b.binding.toJson(),
    };
    if (!deepEquals.equals(currentEpBindings, beforeEpBindings)) {
      return false;
    }

    final currentSeriesBindings = {
      for (final b in await tx.seriesBindings())
        b.seriesKey.trim().toLowerCase(): b.toJson(),
    };
    final beforeSeriesBindings = {
      for (final b in snapshot.seriesBindings)
        b.seriesKey.trim().toLowerCase(): b.toJson(),
    };
    if (!deepEquals.equals(currentSeriesBindings, beforeSeriesBindings)) {
      return false;
    }

    final currentManual = {
      for (final entry in (await tx.manualBangumiBindings()).entries)
        entry.key: entry.value.toJson(),
    };
    final beforeManual = {
      for (final row in snapshot.manualBangumiBindings)
        row.scope: row.binding.toJson(),
    };
    if (!deepEquals.equals(currentManual, beforeManual)) {
      return false;
    }

    final currentPrefs = {
      for (final entry in (await _readAllPreferences(tx)).entries)
        entry.key: entry.value.toJson(),
    };
    final beforePrefs = {
      for (final row in snapshot.seriesPreferences)
        row.seriesId: row.preference.toJson(),
    };
    if (!deepEquals.equals(currentPrefs, beforePrefs)) {
      return false;
    }

    final currentEndpoints = {
      for (final ep in await tx.endpoints()) ep.endpointId: ep,
    };
    final beforeEndpoints = {
      for (final ep in snapshot.endpoints) ep.endpointId: ep,
    };
    if (!const SetEquality<String>().equals(
      currentEndpoints.keys.toSet(),
      beforeEndpoints.keys.toSet(),
    )) {
      return false;
    }
    for (final entry in beforeEndpoints.entries) {
      final curr = currentEndpoints[entry.key]!;
      final orig = entry.value;
      if (curr.credentialRef != orig.credentialRef ||
          curr.displayName != orig.displayName ||
          curr.baseUri != orig.baseUri ||
          curr.enabled != orig.enabled) {
        return false;
      }
    }

    final activeBeforeCount = snapshot.identityOverrides
        .where((o) => o.revertedAt == null)
        .length;
    final activeCurrentCount = (await tx.overrides())
        .where((o) => o.revertedAt == null)
        .length;
    if (activeCurrentCount != activeBeforeCount) {
      return false;
    }
    return true;
  }

  static bool isValidSeriesSlotRef(
    String rawSlotRef,
    Set<String> customSlotIds,
  ) {
    final trimmed = rawSlotRef.trim();
    if (trimmed.isEmpty) return false;
    if (customSlotIds.contains(trimmed)) return true;
    final numeric = int.tryParse(trimmed);
    if (numeric != null &&
        numeric >= 0 &&
        numeric < EnhancementPreset.values.length) {
      return true;
    }
    final lower = trimmed.toLowerCase();
    return EnhancementPreset.values.any(
      (preset) =>
          preset.name.toLowerCase() == lower ||
          preset.shortLabel.toLowerCase() == lower ||
          'preset:${preset.name}'.toLowerCase() == lower ||
          'builtin:${preset.name}'.toLowerCase() == lower,
    );
  }

  static Future<Map<String, SeriesPreference>> _readAllPreferences(
    LibrarySnapshot view,
  ) async {
    if (view is LibraryM3Snapshot) {
      return view.allPreferences();
    }
    final map = <String, SeriesPreference>{};
    for (final series in await view.series()) {
      final pref = await view.preference(series.canonicalId);
      if (pref != null) {
        map[series.canonicalId] = pref;
      }
    }
    return map;
  }
}

IdentityOverride _toIdentityOverride(
  ProfileIdentityOverrideEntry entry,
  String overrideId,
  int sequence,
) => IdentityOverride(
  overrideId: overrideId,
  sequence: sequence,
  kind: IdentityOverrideKind.values.byName(entry.kind),
  fromSeriesId: entry.fromId,
  toSeriesId: entry.toId,
  createdAt: DateTime.parse(entry.createdAt),
  sourceKey: entry.kind == 'split'
      ? (endpointId: entry.endpointId!, providerItemId: entry.providerItemId!)
      : null,
);

bool _sameOverrideDecision(
  IdentityOverride local,
  ProfileIdentityOverrideEntry imported,
) =>
    local.kind.name == imported.kind &&
    local.fromSeriesId == imported.fromId &&
    local.toSeriesId == imported.toId &&
    local.sourceKey?.endpointId == imported.endpointId &&
    local.sourceKey?.providerItemId == imported.providerItemId;

List<Map<String, Object?>> _listOfMaps(Object? raw) {
  if (raw is! List<Object?>) return const [];
  return raw.whereType<Map<String, Object?>>().toList(growable: false);
}

Map<String, Object?> _encodeWatch(LibraryWatchRecord w) => <String, Object?>{
  'recordId': w.recordId,
  if (w.sourceKey != null)
    'sourceKey': <String, Object?>{
      'endpointId': w.sourceKey!.endpointId,
      'providerItemId': w.sourceKey!.providerItemId,
    },
  if (w.seriesCanonicalId != null) 'seriesCanonicalId': w.seriesCanonicalId,
  if (w.episodeKey != null) 'episodeKey': w.episodeKey,
  if (w.locator != null) 'locator': w.locator,
  'displayTitle': w.displayTitle,
  'lastOpenedAt': w.lastOpenedAt.toIso8601String(),
  'lastPositionMs': w.lastPositionMs,
  'durationMs': w.durationMs,
  'metadata': w.metadata,
};

LibraryWatchRecord _decodeWatch(Map<String, Object?> raw) {
  final sourceRaw = raw['sourceKey'];
  final SourceItemKey? sourceKey = sourceRaw is Map<String, Object?>
      ? (
          endpointId: sourceRaw['endpointId'] as String,
          providerItemId: sourceRaw['providerItemId'] as String,
        )
      : null;
  final metadataRaw = raw['metadata'];
  return LibraryWatchRecord(
    recordId: raw['recordId'] as String,
    sourceKey: sourceKey,
    seriesCanonicalId: raw['seriesCanonicalId'] as String?,
    episodeKey: raw['episodeKey'] as String?,
    locator: raw['locator'] as String?,
    displayTitle: raw['displayTitle'] as String,
    lastOpenedAt: DateTime.parse(raw['lastOpenedAt'] as String),
    lastPositionMs: raw['lastPositionMs'] as int,
    durationMs: raw['durationMs'] as int,
    metadata: metadataRaw is Map<String, Object?>
        ? metadataRaw
        : const <String, Object?>{},
  );
}

Map<String, Object?> _encodePendingWatch(PendingWatchRecord p) =>
    <String, Object?>{
      'watch': _encodeWatch(p.watch),
      'status': p.status.name,
      if (p.claimedBy != null)
        'claimedBy': <String, Object?>{
          'endpointId': p.claimedBy!.endpointId,
          'providerItemId': p.claimedBy!.providerItemId,
        },
    };

PendingWatchRecord _decodePendingWatch(Map<String, Object?> raw) {
  final claimedRaw = raw['claimedBy'];
  final SourceItemKey? claimedBy = claimedRaw is Map<String, Object?>
      ? (
          endpointId: claimedRaw['endpointId'] as String,
          providerItemId: claimedRaw['providerItemId'] as String,
        )
      : null;
  return PendingWatchRecord(
    watch: _decodeWatch(raw['watch'] as Map<String, Object?>),
    status: PendingWatchStatus.values.byName(raw['status'] as String),
    claimedBy: claimedBy,
  );
}

Map<String, Object?> _encodeOverride(IdentityOverride o) => <String, Object?>{
  'overrideId': o.overrideId,
  'sequence': o.sequence,
  'kind': o.kind.name,
  'fromSeriesId': o.fromSeriesId,
  'toSeriesId': o.toSeriesId,
  'createdAt': o.createdAt.toIso8601String(),
  if (o.sourceKey != null)
    'sourceKey': <String, Object?>{
      'endpointId': o.sourceKey!.endpointId,
      'providerItemId': o.sourceKey!.providerItemId,
    },
  if (o.revertedAt != null) 'revertedAt': o.revertedAt!.toIso8601String(),
};

IdentityOverride _decodeOverride(Map<String, Object?> raw) {
  final sourceRaw = raw['sourceKey'];
  final SourceItemKey? sourceKey = sourceRaw is Map<String, Object?>
      ? (
          endpointId: sourceRaw['endpointId'] as String,
          providerItemId: sourceRaw['providerItemId'] as String,
        )
      : null;
  return IdentityOverride(
    overrideId: raw['overrideId'] as String,
    sequence: raw['sequence'] as int,
    kind: IdentityOverrideKind.values.byName(raw['kind'] as String),
    fromSeriesId: raw['fromSeriesId'] as String,
    toSeriesId: raw['toSeriesId'] as String,
    createdAt: DateTime.parse(raw['createdAt'] as String),
    sourceKey: sourceKey,
    revertedAt: raw['revertedAt'] == null
        ? null
        : DateTime.parse(raw['revertedAt'] as String),
  );
}

Map<String, Object?> _encodeSourceItem(SourceItemRef item) => <String, Object?>{
  'endpointId': item.endpointId,
  'providerItemId': item.providerItemId,
  'kind': item.kind.name,
  if (item.locator != null) 'locator': item.locator,
  if (item.seriesCanonicalId != null)
    'seriesCanonicalId': item.seriesCanonicalId,
  if (item.episodeKey != null) 'episodeKey': item.episodeKey,
};

SourceItemRef _decodeSourceItem(Map<String, Object?> raw) => SourceItemRef(
  endpointId: raw['endpointId'] as String,
  providerItemId: raw['providerItemId'] as String,
  kind: MediaSourceKind.values.byName(raw['kind'] as String),
  locator: raw['locator'] as String?,
  seriesCanonicalId: raw['seriesCanonicalId'] as String?,
  episodeKey: raw['episodeKey'] as String?,
);

Map<String, Object?> _encodeSourceFacts(SourceItemFacts f) => <String, Object?>{
  'endpointId': f.sourceKey.endpointId,
  'providerItemId': f.sourceKey.providerItemId,
  'availability': f.availability.name,
  if (f.container != null) 'container': f.container,
  if (f.videoWidth != null) 'videoWidth': f.videoWidth,
  if (f.videoHeight != null) 'videoHeight': f.videoHeight,
  if (f.bitrateBps != null) 'bitrateBps': f.bitrateBps,
  if (f.resolutionHint != null) 'resolutionHint': f.resolutionHint,
  if (f.fileSizeBytes != null) 'fileSizeBytes': f.fileSizeBytes,
  if (f.modifiedAt != null)
    'modifiedAt': f.modifiedAt!.toUtc().toIso8601String(),
  if (f.etag != null) 'etag': f.etag,
  if (f.directPlay != null) 'directPlay': f.directPlay,
  if (f.seasonNumber != null) 'seasonNumber': f.seasonNumber,
  if (f.episodeNumber != null) 'episodeNumber': f.episodeNumber,
  'subtitles': [
    for (final t in f.subtitles)
      <String, Object?>{
        'trackId': t.trackId,
        'format': t.format,
        if (t.language != null) 'language': t.language,
        if (t.label != null) 'label': t.label,
        'isForced': t.isForced,
      },
  ],
};

SourceItemFacts _decodeSourceFacts(Map<String, Object?> raw) => SourceItemFacts(
  sourceKey: (
    endpointId: raw['endpointId'] as String,
    providerItemId: raw['providerItemId'] as String,
  ),
  availability: SourceItemAvailability.values.byName(
    raw['availability'] as String,
  ),
  container: raw['container'] as String?,
  videoWidth: raw['videoWidth'] as int?,
  videoHeight: raw['videoHeight'] as int?,
  bitrateBps: raw['bitrateBps'] as int?,
  resolutionHint: raw['resolutionHint'] as String?,
  fileSizeBytes: raw['fileSizeBytes'] as int?,
  modifiedAt: raw['modifiedAt'] == null
      ? null
      : DateTime.parse(raw['modifiedAt'] as String),
  etag: raw['etag'] as String?,
  directPlay: raw['directPlay'] as bool?,
  seasonNumber: raw['seasonNumber'] as int?,
  episodeNumber: raw['episodeNumber'] as int?,
  subtitles: [
    for (final t in _listOfMaps(raw['subtitles']))
      RemoteSubtitleTrack(
        trackId: t['trackId'] as String,
        format: t['format'] as String,
        language: t['language'] as String?,
        label: t['label'] as String?,
        isForced: t['isForced'] as bool? ?? false,
      ),
  ],
);
