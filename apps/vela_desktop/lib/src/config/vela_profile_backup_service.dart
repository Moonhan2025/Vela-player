import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../app/danmaku_session/index.dart' show DiskDanmakuBindingStore;
import '../media/local_file_media_source_provider.dart';
import '../startup/local_startup_service.dart';
import '../startup/single_instance_ipc.dart';
import '../storage/legacy_library_migration.dart';
import '../storage/library_recovery.dart';
import 'enhancement_slot_merge.dart';
import 'profile_backup_recovery_adapter.dart';
import 'versioned_file_store.dart';

final class VelaProfileTransferResult {
  const VelaProfileTransferResult({
    required this.success,
    required this.message,
    this.restoredSections = const [],
    this.warnings = const [],
    this.needsReload = false,
    this.containsLanEndpoints = false,
  });

  final bool success;
  final String message;
  final List<String> restoredSections;
  final List<String> warnings;
  final bool needsReload;
  final bool containsLanEndpoints;
}

/// Pre-export inspection snapshot used by UI confirmation dialogs before
/// exporting `.vela-profile` backups containing LAN/home-network remote hosts.
final class VelaProfileExportInspection {
  const VelaProfileExportInspection({
    required this.profile,
    required this.containsLanEndpoints,
    this.lanEndpointNames = const <String>[],
    this.warningMessage,
  });

  final VelaProfileBackup profile;
  final bool containsLanEndpoints;
  final List<String> lanEndpointNames;
  final String? warningMessage;
}

/// Transfers persisted settings, library metadata, and v2 workspace/source
/// partitions with five-phase cross-SQLite/JSON atomic recovery.
final class VelaProfileBackupService {
  VelaProfileBackupService({
    Directory? directory,
    this.appVersion = kAppVersion,
    this.beforeWriteHook,
    this.beforePhaseHook,
    this.repository,
    this.readWorkspacePreferences,
    this.readDanmakuSourceStates,
    this.onWorkspacePreferencesApplied,
    this.onDanmakuSourceStatesApplied,
  }) : _directory = directory ?? Directory(libraryRoot(repository).rootPath);

  final Directory _directory;
  final LibraryRepository? repository;
  final String appVersion;
  final FutureOr<void> Function(String fileName)? beforeWriteHook;
  final FutureOr<void> Function(String stage)? beforePhaseHook;
  final FutureOr<ProfileWorkspacePreferences?> Function()?
  readWorkspacePreferences;
  final FutureOr<List<DanmakuSourceStateEntry>?> Function()?
  readDanmakuSourceStates;
  final FutureOr<void> Function(ProfileWorkspacePreferences preferences)?
  onWorkspacePreferencesApplied;
  final FutureOr<void> Function(List<DanmakuSourceStateEntry> states)?
  onDanmakuSourceStatesApplied;

  static final _transfers = <String, Future<void>>{};
  static const ProfileBackupRecoveryAdapter _adapter =
      ProfileBackupRecoveryAdapter();

  Future<VelaProfileBackup> buildProfile() => _serial(_buildProfile);

  /// Builds a sanitized v2 profile and checks whether any exported remote
  /// endpoints reference LAN/private-network hosts requiring user notice.
  Future<VelaProfileExportInspection> inspectExport() =>
      _serial(_inspectExport);

  /// Reads persisted workspace preferences written by `.vela-profile` v2.
  Future<ProfileWorkspacePreferences?> readStoredWorkspacePreferences() =>
      _serial(() async {
        final raw = _decode(
          _Config.workspacePreferences,
          await _snapshot(_file(_Config.workspacePreferences.fileName)),
        );
        return ProfileWorkspacePreferences.fromJson(raw);
      });

  /// Reads persisted danmaku source toggle states written by `.vela-profile` v2.
  Future<List<DanmakuSourceStateEntry>?> readStoredDanmakuSourceStates() =>
      _serial(() async {
        final raw = _decode(
          _Config.danmakuSourceStates,
          await _snapshot(_file(_Config.danmakuSourceStates.fileName)),
        );
        return _parseDanmakuSourceStates(raw?['states']);
      });

  Future<VelaProfileExportInspection> _inspectExport() async {
    final profile = await _buildProfile();
    final lanNames = _collectLanEndpointNames(profile);
    final containsLan = profile.hasLanRemoteEndpoints;
    final warning = containsLan
        ? '备份包含家庭内网/局域网远端片源地址'
              '${lanNames.isEmpty ? '' : '（${lanNames.join('、')}）'}'
              '，请仅在可信设备间分享。'
        : null;
    return VelaProfileExportInspection(
      profile: profile,
      containsLanEndpoints: containsLan,
      lanEndpointNames: lanNames,
      warningMessage: warning,
    );
  }

  Future<VelaProfileBackup> _buildProfile() async {
    final repo = repository;
    final library = await _readLibraryExportSnapshot(repo);
    final saved = <_Config, Map<String, Object?>?>{
      for (final section in _Config.values)
        if (repo == null || section != _Config.history)
          section: _decode(section, await _snapshot(_file(section.fileName))),
    };
    final settings = saved[_Config.settings];
    final playback = _map(settings?['playback']);
    final runtime = _map(settings?['runtime']);
    final allowSpeed = playback?['allowSpeedWithEnhancement'];
    final enhancement = EnhancementPreferences.fromJson(
      saved[_Config.enhancement],
    );
    final bindings = saved[_Config.danmakuBindings];

    final manualBindings = _exportManualBindings(
      library?.manual ?? _manualFromHistoryMap(saved[_Config.history]),
    );
    final seriesPreferences = _exportSeriesPreferences(
      library?.preferences ?? const <String, SeriesPreference>{},
    );
    final identityOverrides = _exportIdentityOverrides(
      library?.overrides ?? const <IdentityOverride>[],
    );
    final remoteEndpoints = _exportRemoteEndpoints(
      library?.endpoints ?? const <MediaSourceEndpoint>[],
    );

    final workspaceCandidate =
        await readWorkspacePreferences?.call() ??
        _parse(
          saved[_Config.workspacePreferences],
          ProfileWorkspacePreferences.fromJson,
        ) ??
        _parse(
          _map(settings?['workspacePreferences']),
          ProfileWorkspacePreferences.fromJson,
        ) ??
        _parse(
          _map(saved[_Config.appearance]?['workspacePreferences']),
          ProfileWorkspacePreferences.fromJson,
        );
    final workspacePreferences = _sanitizeWorkspacePreferences(
      workspaceCandidate,
    );

    final rawSourceStates =
        await readDanmakuSourceStates?.call() ??
        _parseDanmakuSourceStates(
          saved[_Config.danmakuSourceStates]?['states'],
        ) ??
        _parseDanmakuSourceStates(bindings?['danmakuSourceStates']);
    final danmakuSourceStates = _sanitizeDanmakuSourceStates(rawSourceStates);

    return VelaProfileBackup.sanitized(
      schemaVersion: VelaProfileBackup.v2SchemaVersion,
      exportedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
      appVersion: appVersion,
      shortcuts: _parse(saved[_Config.shortcuts], ShortcutConfig.fromJson),
      appearance: _parse(
        saved[_Config.appearance],
        AppearancePreferences.fromJson,
      ),
      playback: _parse(playback, PlaybackPreferences.fromJson),
      runtime: _parse(runtime, AppRuntimePreferences.fromJson),
      allowSpeedWithEnhancement: allowSpeed is bool ? allowSpeed : null,
      customEnhancementSlots: enhancement?.customSlots ?? const [],
      enhancementEnabled: enhancement?.enabled,
      enhancementPreset: enhancement?.preset.name,
      audio: _parse(saved[_Config.audio], AudioPreferences.fromJson),
      danmakuPreferences: _map(bindings?['danmakuPreferences']),
      danmakuBlockRules: _parse(
        saved[_Config.danmakuFilters],
        DanmakuBlockListConfig.fromJson,
      ),
      danmakuBindings: library?.episodes ?? _rows(bindings?['bindings']),
      danmakuSeriesBindings:
          library?.series ?? _rows(bindings?['seriesBindings']),
      recentWatch: library?.history ?? _rows(saved[_Config.history]?['recent']),
      manualBangumiBindings: manualBindings.isEmpty ? null : manualBindings,
      seriesPreferences: seriesPreferences.isEmpty ? null : seriesPreferences,
      identityOverrides: identityOverrides.isEmpty ? null : identityOverrides,
      workspacePreferences: workspacePreferences,
      danmakuSourceStates: danmakuSourceStates,
      remoteEndpoints: remoteEndpoints.isEmpty ? null : remoteEndpoints,
    );
  }

  Future<VelaProfileTransferResult> exportToFile(File target) => _serial(() async {
    if (!target.path.toLowerCase().endsWith('.vela-profile')) {
      return _failure('请选择 .vela-profile 文件作为导出目标。');
    }
    try {
      final inspection = await _inspectExport();
      final raw = inspection.profile.encodePrettyJson();
      if (VelaProfileBackup.scanForbiddenSecretsOrPaths(raw).isNotEmpty) {
        return _failure('导出配置未通过脱敏校验。');
      }
      await _replaceBytes(target, utf8.encode(raw));
      return VelaProfileTransferResult(
        success: true,
        message: inspection.containsLanEndpoints
            ? '已导出脱敏配置（包含家庭内网远端端点地址）。'
            : '已导出脱敏配置。',
        warnings: inspection.warningMessage == null
            ? const []
            : <String>[inspection.warningMessage!],
        containsLanEndpoints: inspection.containsLanEndpoints,
      );
    } catch (_) {
      return _failure('无法导出配置。请检查文件是否可读写。');
    }
  });

  Future<VelaProfileTransferResult> importFromFile(File source) =>
      _serial(() => _import(source));

  Future<VelaProfileTransferResult> _import(File source) async {
    final VelaProfileValidationResult validation;
    try {
      validation = VelaProfileBackup.decodeAndValidate(
        await source.readAsString(),
      );
    } catch (_) {
      return _failure('无法读取配置备份。');
    }
    final profile = validation.profile;
    if (!validation.isValid || profile == null) {
      return _failure('配置备份无效。${validation.errorMessage ?? ''}');
    }

    return _restore(profile, [...validation.warnings]);
  }

  File get _journal => _file(p.join('library', '.profile-import.json'));

  Future<void> _cleanJournal() async {
    if (await _journal.exists()) await _journal.delete();
  }

  /// Runs before opening live stores. Handles all five atomic journal phases
  /// (`prepared`, `applying`, `rollingBack`, `committed`, and M1 `applied`)
  /// idempotently on restart without ever duplicating imports or touching local
  /// credentials or offline danmaku archives.
  Future<VelaProfileTransferResult> recoverPendingImport() => _serial(() async {
    final repo = repository;
    if (repo == null) {
      await _cleanJournal();
      return const VelaProfileTransferResult(
        success: true,
        message: '无需恢复配置。',
      );
    }

    final pending = await _readPendingImportWithRollback(repo);
    final intent = pending.intent;
    if (intent == null) {
      try {
        await _cleanJournal();
      } on FileSystemException {
        return const VelaProfileTransferResult(
          success: true,
          message: '无需恢复配置。',
          warnings: <String>['恢复快照将在下次启动时清理。'],
        );
      }
      return const VelaProfileTransferResult(
        success: true,
        message: '无需恢复配置。',
      );
    }

    switch (intent.phase) {
      case LibraryImportPhase.prepared:
        await repo.transaction((tx) => tx.finishImport(intent.operationId));
        final warnings = <String>[];
        try {
          await _cleanJournal();
        } on FileSystemException {
          warnings.add('恢复快照将在下次启动时清理。');
        }
        return VelaProfileTransferResult(
          success: true,
          message: '已清理未执行的配置导入准备快照。',
          warnings: List.unmodifiable(warnings),
        );

      case LibraryImportPhase.committed:
        final warnings = <String>[];
        await repo.transaction((tx) => tx.finishImport(intent.operationId));
        try {
          await _cleanJournal();
        } on FileSystemException {
          warnings.add('恢复快照将在下次启动时清理。');
        }
        return VelaProfileTransferResult(
          success: true,
          message: '已清理已提交的配置导入状态。',
          warnings: List.unmodifiable(warnings),
          needsReload: true,
        );

      case LibraryImportPhase.applied:
        // M1 legacy compatibility: forward-roll unfinalized file writes and
        // finish the already-applied SQLite import.
        return _replayLegacyApplied(repo, intent);

      case LibraryImportPhase.applying:
      case LibraryImportPhase.rollingBack:
        return _recoverByRollback(
          repo: repo,
          intent: intent,
          sqliteRollbackJson: pending.rollbackJson,
        );
    }
  });

  Future<
    ({
      Map<String, List<int>?> files,
      ProfileSqliteRollbackSnapshot? sqliteRollback,
    })
  >
  _writeJournalSnapshots({
    required List<String> names,
    required String operationId,
    ProfileSqliteRollbackSnapshot? sqliteRollback,
  }) async {
    final snapshots = <String, List<int>?>{};
    for (final name in names) {
      snapshots[name] = await _snapshot(_file(name));
    }
    if (repository != null) {
      await _replaceBytes(
        _journal,
        utf8.encode(
          jsonEncode(<String, Object?>{
            'operationId': operationId,
            'files': {
              for (final entry in snapshots.entries)
                entry.key: entry.value == null
                    ? null
                    : base64Encode(entry.value!),
            },
            if (sqliteRollback != null)
              'sqliteRollback': sqliteRollback.toJson(),
          }),
        ),
      );
    }
    return (files: snapshots, sqliteRollback: sqliteRollback);
  }

  Future<
    ({
      Map<String, List<int>?> files,
      ProfileSqliteRollbackSnapshot? sqliteRollback,
    })
  >
  _readJournalSnapshots(String operationId) async {
    if (!await _journal.exists()) {
      throw StateError('Missing journal file for $operationId');
    }
    final saved = jsonDecode(await _journal.readAsString());
    if (saved is! Map || saved['operationId'] != operationId) {
      throw StateError('Journal mismatch for $operationId');
    }
    final files = saved['files'];
    if (files is! Map) {
      throw StateError('Missing file snapshots in journal');
    }
    final snapshots = <String, List<int>?>{};
    for (final entry in files.entries) {
      final name = entry.key;
      if (name is! String) {
        throw const FormatException('Invalid snapshot key in journal');
      }
      final encoded = entry.value;
      snapshots[name] = encoded == null ? null : base64Decode(encoded as String);
    }
    ProfileSqliteRollbackSnapshot? sqlite;
    final rawSqlite = saved['sqliteRollback'];
    if (rawSqlite is Map) {
      sqlite = ProfileSqliteRollbackSnapshot.fromJsonString(jsonEncode(rawSqlite));
    }
    return (files: snapshots, sqliteRollback: sqlite);
  }

  List<_Config> _sectionsForProfile(
    VelaProfileBackup profile, {
    required bool hasRepository,
  }) => <_Config>[
    if (profile.shortcuts != null) _Config.shortcuts,
    if (profile.appearance != null) _Config.appearance,
    if (profile.playback != null ||
        profile.runtime != null ||
        profile.allowSpeedWithEnhancement != null)
      _Config.settings,
    if (profile.enhancementEnabled != null ||
        profile.enhancementPreset != null ||
        profile.customEnhancementSlots.isNotEmpty)
      _Config.enhancement,
    if (profile.audio != null) _Config.audio,
    if (profile.danmakuPreferences != null ||
        profile.danmakuSourceStates != null ||
        (!hasRepository &&
            (profile.danmakuBindings.isNotEmpty ||
                profile.danmakuSeriesBindings.isNotEmpty)))
      _Config.danmakuBindings,
    if (profile.danmakuBlockRules != null) _Config.danmakuFilters,
    if (profile.workspacePreferences != null) _Config.workspacePreferences,
    if (profile.danmakuSourceStates != null) _Config.danmakuSourceStates,
    if (!hasRepository &&
        (profile.recentWatch.isNotEmpty ||
            profile.manualBangumiBindings != null))
      _Config.history,
  ];

  Future<Set<String>> _effectiveCustomSlotIds(
    Map<_Config, Map<String, Object?>> writes,
    Map<String, List<int>?> snapshots,
  ) async {
    final enhancementBytes = snapshots.containsKey(_Config.enhancement.fileName)
        ? snapshots[_Config.enhancement.fileName]
        : await _snapshot(_file(_Config.enhancement.fileName));
    final map =
        writes[_Config.enhancement] ??
        _decode(_Config.enhancement, enhancementBytes) ??
        const <String, Object?>{};
    final enhancement = EnhancementPreferences.fromJson(map);
    return <String>{
      for (final slot in enhancement?.customSlots ?? const <CustomEnhancementSlot>[])
        slot.id,
    };
  }

  Future<VelaProfileTransferResult> _restore(
    VelaProfileBackup profile,
    List<String> warnings,
  ) async {
    final repo = repository;
    final operationId =
        '${DateTime.now().microsecondsSinceEpoch}-$pid-${Random.secure().nextInt(1 << 32)}';
    final runtime = profile.runtime;
    final sections = _sectionsForProfile(profile, hasRepository: repo != null);
    const markerName = LocalStartupService.multiInstanceMarker;
    final marker = _file(markerName);
    final names = <String>[
      for (final section in sections) section.fileName,
      if (runtime != null) markerName,
    ];

    if (repo != null && await repo.readSnapshot((v) => v.pendingImport()) != null) {
      return _failure('已有未完成的配置导入。');
    }

    // Stage 0 — Preflight (read-only: zero disk or SQLite mutations).
    final Map<String, List<int>?> fileSnapshots = <String, List<int>?>{};
    final Map<_Config, Map<String, Object?>> writes;
    ProfileSqliteRollbackSnapshot? sqliteBefore;
    ProfileSqlitePreflightPlan? sqlitePlan;

    try {
      for (final name in names) {
        fileSnapshots[name] = await _snapshot(_file(name));
      }
      writes = <_Config, Map<String, Object?>>{
        for (final section in sections)
          section: _merge(
            section,
            _decode(section, fileSnapshots[section.fileName]) ?? const {},
            profile,
            warnings,
          ),
      };
      // Keep the portable partition and runtime metadata in the same commit.
      if (writes[_Config.danmakuSourceStates] case final partition?) {
        partition['states'] = writes[_Config.danmakuBindings]!['danmakuSourceStates'];
      }
      if (repo != null) {
        final captured = await repo.readSnapshot(
          (v) => _adapter.captureBeforeImage(v, profile),
        );
        sqliteBefore = captured;
        sqlitePlan = _adapter.buildPreflightPlan(
          profile: profile,
          before: captured,
          effectiveCustomSlotIds: await _effectiveCustomSlotIds(
            writes,
            fileSnapshots,
          ),
          operationId: operationId,
        );
        warnings.addAll(sqlitePlan.warnings);
      }
    } on FormatException catch (error) {
      return _failure('配置校验失败：${error.message}。原有配置已保留。');
    } on ArgumentError catch (error) {
      return _failure('配置校验失败：${error.message}。原有配置已保留。');
    } catch (_) {
      return _failure('无法准备配置导入。原有配置已保留。');
    }

    // Stage 1 — PREPARED (durable file snapshot journal + SQLite before-image).
    final restored = <String>[];
    final changed = <String>[];
    var sqliteCommittedApplying = false;

    try {
      await _writeJournalSnapshots(
        names: names,
        operationId: operationId,
        sqliteRollback: sqliteBefore,
      );
      if (repo != null) {
        final rollbackJson = sqliteBefore!.toJsonString();
        await _persistPrepared(repo, operationId, profile, rollbackJson);
      }
    } catch (_) {
      try {
        if (repo != null) {
          final pending = await repo.readSnapshot((v) => v.pendingImport());
          if (pending?.operationId == operationId &&
              pending?.phase == LibraryImportPhase.prepared) {
            await repo.transaction((tx) => tx.finishImport(operationId));
          }
        }
        await _cleanJournal();
      } catch (_) {}
      return _failure('无法创建导入准备快照。原有配置已保留。');
    }

    // Stage 2 — APPLYING (atomic SQLite write transaction -> atomic JSON writes).
    try {
      if (repo != null) {
        final rollbackJson = sqliteBefore!.toJsonString();
        await _runSqlApplyingTransaction(
          repo: repo,
          operationId: operationId,
          rollbackJson: rollbackJson,
          profile: profile,
          plan: sqlitePlan!,
          warnings: warnings,
        );
        sqliteCommittedApplying = true;
        await beforePhaseHook?.call('after_sql_commit');

        if (profile.recentWatch.isNotEmpty) {
          restored.add(_Config.history.name);
        }
        if (!sections.contains(_Config.danmakuBindings) &&
            (profile.danmakuBindings.isNotEmpty ||
                profile.danmakuSeriesBindings.isNotEmpty)) {
          restored.add(_Config.danmakuBindings.name);
        }
        if (profile.manualBangumiBindings != null) {
          restored.add('manualBangumiBindings');
        }
        if (profile.seriesPreferences != null) {
          restored.add('seriesPreferences');
        }
        if (profile.identityOverrides != null) {
          restored.add('identityOverrides');
        }
        if (profile.remoteEndpoints != null) {
          restored.add('remoteEndpoints');
        }
      }

      for (final entry in writes.entries) {
        final section = entry.key;
        await beforeWriteHook?.call(section.fileName);
        await beforePhaseHook?.call('file:${section.fileName}');
        changed.add(section.fileName);
        await VersionedFileStore(
          directory: _directory,
          fileName: section.fileName,
          schemaVersion: section.version,
          writeEnvelope: section.writeEnvelope,
        ).write(entry.value);
        restored.add(section.name);
      }

      if (runtime != null) {
        await beforeWriteHook?.call(markerName);
        await beforePhaseHook?.call('file:$markerName');
        changed.add(markerName);
        if (runtime.allowMultiInstance) {
          await publishStartupFile(marker, '');
        } else if (await marker.exists()) {
          await marker.delete();
        }
      }

      await _verifyWrittenTargets(
        writes: writes,
        runtime: runtime,
        marker: marker,
      );

      // Stage 3 — COMMITTED marker persisted durably before cleanup/notify.
      await beforePhaseHook?.call('before_committed_marker');
      if (repo is LibraryM3Repository) {
        await repo.m3Transaction(
          (tx) => tx.updateImportPhase(
            operationId,
            LibraryImportPhase.committed,
          ),
        );
      } else if (repo != null) {
        await repo.transaction((tx) => tx.finishImport(operationId));
      }
    } catch (_) {
      // Stage 4 — ROLLING_BACK (any failure before durable COMMITTED marker).
      return _executeStage4Rollback(
        repo: repo,
        operationId: operationId,
        fileSnapshots: fileSnapshots,
        rollbackFiles: repo != null
            ? fileSnapshots.keys.toList()
            : changed,
        sqliteBefore: sqliteBefore,
        sqliteNeedsRollback: sqliteCommittedApplying,
        hadPriorChanges: changed.isNotEmpty || sqliteCommittedApplying,
      );
    }

    // Post-COMMITTED cleanup & notifications: failures here MUST NEVER undo or
    // fail the committed import.
    if (writes.containsKey(_Config.workspacePreferences) &&
        profile.workspacePreferences != null) {
      try {
        await onWorkspacePreferencesApplied?.call(
          profile.workspacePreferences!,
        );
      } catch (_) {}
    }
    if (writes.containsKey(_Config.danmakuSourceStates) &&
        profile.danmakuSourceStates != null) {
      try {
        await onDanmakuSourceStatesApplied?.call(
          _parseDanmakuSourceStates(writes[_Config.danmakuSourceStates]!['states'])!,
        );
      } catch (_) {}
    }
    if (repo != null) {
      try {
        await beforePhaseHook?.call('after_committed_cleanup');
        if (repo is LibraryM3Repository) {
          await repo.transaction((tx) => tx.finishImport(operationId));
        }
        await _cleanJournal();
      } catch (_) {
        warnings.add('恢复快照将在下次启动时清理。');
      }
    }

    return VelaProfileTransferResult(
      success: true,
      message: restored.isEmpty ? '备份中没有可恢复的配置。' : '已导入配置。',
      restoredSections: List.unmodifiable(restored),
      warnings: List.unmodifiable(warnings),
      needsReload: restored.isNotEmpty,
    );
  }

  Future<void> _persistPrepared(
    LibraryRepository repo,
    String operationId,
    VelaProfileBackup profile,
    String rollbackJson,
  ) async {
    if (repo is LibraryM3Repository) {
      await repo.m3Transaction((tx) async {
        await tx.prepareImport(operationId, profile);
        await tx.updateImportPhase(
          operationId,
          LibraryImportPhase.prepared,
          rollbackSnapshotJson: rollbackJson,
        );
      });
    } else {
      await repo.transaction((tx) => tx.prepareImport(operationId, profile));
    }
  }

  Future<void> _runSqlApplyingTransaction({
    required LibraryRepository repo,
    required String operationId,
    required String rollbackJson,
    required VelaProfileBackup profile,
    required ProfileSqlitePreflightPlan plan,
    required List<String> warnings,
  }) async {
    final nowUtc = DateTime.now().toUtc();
    Future<void> body(LibraryTransaction tx) async {
      final intent = await tx.pendingImport();
      if (intent?.operationId != operationId ||
          intent?.phase != LibraryImportPhase.prepared) {
        throw StateError('Import ownership lost for $operationId');
      }
      if (tx is LibraryM3Transaction) {
        await tx.updateImportPhase(
          operationId,
          LibraryImportPhase.applying,
          rollbackSnapshotJson: rollbackJson,
        );
      }
      await _applyLibrary(tx, profile, operationId, warnings);
      await _adapter.applyV2Partitions(tx, plan, nowUtc);
      await beforePhaseHook?.call('before_sql_commit');
      if (tx is! LibraryM3Transaction) {
        await tx.markImportApplied(operationId);
      }
    }

    if (repo is LibraryM3Repository) {
      await repo.m3Transaction(body);
    } else {
      await repo.transaction(body);
    }
  }

  Future<void> _verifyWrittenTargets({
    required Map<_Config, Map<String, Object?>> writes,
    required AppRuntimePreferences? runtime,
    required File marker,
  }) async {
    for (final section in writes.keys) {
      final bytes = await _snapshot(_file(section.fileName));
      if (bytes == null || _decode(section, bytes) == null) {
        throw StateError('Written config validation failed: ${section.fileName}');
      }
    }
    if (runtime != null) {
      final markerExists = await marker.exists();
      if (markerExists != runtime.allowMultiInstance) {
        throw StateError('Startup marker state verification failed');
      }
    }
  }

  Future<VelaProfileTransferResult> _executeStage4Rollback({
    required LibraryRepository? repo,
    required String operationId,
    required Map<String, List<int>?> fileSnapshots,
    required List<String> rollbackFiles,
    required ProfileSqliteRollbackSnapshot? sqliteBefore,
    required bool sqliteNeedsRollback,
    required bool hadPriorChanges,
  }) async {
    final failures = <String>[];
    var sqliteRollbackNeeded = sqliteNeedsRollback;

    if (repo != null) {
      try {
        final intent = await repo.readSnapshot((v) => v.pendingImport());
        if (intent != null && intent.operationId == operationId) {
          sqliteRollbackNeeded =
              sqliteRollbackNeeded ||
              intent.phase == LibraryImportPhase.applying ||
              intent.phase == LibraryImportPhase.rollingBack;
          if (intent.phase == LibraryImportPhase.applying &&
              repo is LibraryM3Repository) {
            await repo.m3Transaction(
              (tx) => tx.updateImportPhase(
                operationId,
                LibraryImportPhase.rollingBack,
              ),
            );
          }
        }
      } catch (_) {
        failures.add('journal');
      }
    }

    var rollbackHookFailed = false;
    try {
      await beforePhaseHook?.call('during_rollback');
    } catch (_) {
      rollbackHookFailed = true;
      failures.add('during_rollback');
    }

    if (!rollbackHookFailed) {
      failures.addAll(
        await _restoreAndVerifyFiles(
          fileSnapshots: fileSnapshots,
          rollbackOrder: rollbackFiles.reversed.toList(),
        ),
      );

      if (repo != null && sqliteRollbackNeeded && failures.isEmpty) {
        if (sqliteBefore == null) {
          failures.add('sqlite_snapshot');
        } else {
          try {
            final nowUtc = DateTime.now().toUtc();
            await repo.transaction(
              (tx) => _adapter.rollbackAndVerify(
                tx,
                sqliteBefore,
                operationId,
                nowUtc,
              ),
            );
          } catch (_) {
            failures.add('sqlite');
          }
        }
      }
    }

    if (failures.isEmpty) {
      try {
        if (repo != null) {
          final intent = await repo.readSnapshot((v) => v.pendingImport());
          if (intent != null && intent.operationId == operationId) {
            await repo.transaction((tx) => tx.finishImport(operationId));
          }
        }
        await _cleanJournal();
      } catch (_) {
        failures.add('cleanup');
      }
    }

    if (failures.isNotEmpty) {
      return VelaProfileTransferResult(
        success: false,
        message: '导入失败，部分状态无法回滚，将在下次启动时继续恢复。',
        warnings: List.unmodifiable(failures),
      );
    }
    return VelaProfileTransferResult(
      success: false,
      message: hadPriorChanges
          ? '导入失败，已恢复导入前的配置。'
          : '无法导入配置。原有配置已保留。',
    );
  }

  Future<VelaProfileTransferResult> _recoverByRollback({
    required LibraryRepository repo,
    required LibraryProfileImport intent,
    required String? sqliteRollbackJson,
  }) async {
    final failures = <String>[];
    Map<String, List<int>?> fileSnapshots = <String, List<int>?>{};
    ProfileSqliteRollbackSnapshot? sqliteSnapshot;
    final sections = _sectionsForProfile(intent.profile, hasRepository: true);

    try {
      if (await _journal.exists()) {
        final decoded = await _readJournalSnapshots(intent.operationId);
        fileSnapshots = decoded.files;
        sqliteSnapshot = decoded.sqliteRollback;
      }
      final requiredFiles = [
        for (final section in sections) section.fileName,
        if (intent.profile.runtime != null) LocalStartupService.multiInstanceMarker,
      ];
      if (!requiredFiles.every(fileSnapshots.containsKey)) {
        throw StateError('Incomplete file snapshots');
      }
      if (sqliteRollbackJson != null) {
        sqliteSnapshot = ProfileSqliteRollbackSnapshot.fromJsonString(
          sqliteRollbackJson,
        );
      }
    } catch (_) {
      return const VelaProfileTransferResult(
        success: false,
        message: '无法读取恢复快照，保留现有恢复日志。',
        warnings: <String>['recovery_snapshot'],
      );
    }

    if (sqliteSnapshot == null) {
      return const VelaProfileTransferResult(
        success: false,
        message: '缺少 SQLite 回滚前镜像，无法安全完成恢复。',
        warnings: <String>['sqlite_snapshot'],
      );
    }

    try {
      if (intent.phase == LibraryImportPhase.applying &&
          repo is LibraryM3Repository) {
        await repo.m3Transaction(
          (tx) => tx.updateImportPhase(
            intent.operationId,
            LibraryImportPhase.rollingBack,
          ),
        );
      }
      await beforePhaseHook?.call('during_rollback');
    } catch (_) {
      return const VelaProfileTransferResult(
        success: false,
        message: '恢复回滚阶段中断，已保留恢复日志以便下次重试。',
        warnings: <String>['during_rollback'],
      );
    }

    failures.addAll(
      await _restoreAndVerifyFiles(
        fileSnapshots: fileSnapshots,
        rollbackOrder: fileSnapshots.keys.toList().reversed.toList(),
      ),
    );

    if (failures.isEmpty) {
      try {
        final nowUtc = DateTime.now().toUtc();
        await repo.transaction(
          (tx) => _adapter.rollbackAndVerify(
            tx,
            sqliteSnapshot!,
            intent.operationId,
            nowUtc,
          ),
        );
      } catch (_) {
        failures.add('sqlite');
      }
    }

    if (failures.isNotEmpty) {
      return VelaProfileTransferResult(
        success: false,
        message: '启动恢复回滚失败，已保留恢复日志以便安全排查。',
        warnings: List.unmodifiable(failures),
      );
    }

    final warnings = <String>[];
    await repo.transaction((tx) => tx.finishImport(intent.operationId));
    try {
      await _cleanJournal();
    } on FileSystemException {
      warnings.add('恢复快照将在下次启动时清理。');
    }

    return VelaProfileTransferResult(
      success: true,
      message: '已回滚未完成的配置导入并恢复原有状态。',
      restoredSections: List.unmodifiable(sections.map((s) => s.name)),
      needsReload: fileSnapshots.containsKey(_Config.settings.fileName),
      warnings: List.unmodifiable(warnings),
    );
  }

  /// Replays M1 legacy `applied` journal entries for backward compatibility
  /// with pre-M3 interrupted imports.
  Future<VelaProfileTransferResult> _replayLegacyApplied(
    LibraryRepository repo,
    LibraryProfileImport intent,
  ) async {
    final profile = intent.profile;
    final runtime = profile.runtime;
    final sections = _sectionsForProfile(profile, hasRepository: true);
    const markerName = LocalStartupService.multiInstanceMarker;
    final marker = _file(markerName);
    final warnings = <String>[];
    final names = <String>[
      for (final section in sections) section.fileName,
      if (runtime != null) markerName,
    ];
    final restored = <String>[];
    Map<String, List<int>?> snapshots = <String, List<int>?>{};

    try {
      if (await _journal.exists()) {
        final journal = await _readJournalSnapshots(intent.operationId);
        for (final name in names) {
          if (!journal.files.containsKey(name)) {
            throw StateError('Missing snapshot for $name');
          }
        }
        snapshots = journal.files;
      } else {
        snapshots = (await _writeJournalSnapshots(
          names: names,
          operationId: intent.operationId,
        )).files;
      }
      final writes = <_Config, Map<String, Object?>>{
        for (final section in sections)
          section: _merge(
            section,
            _decode(section, snapshots[section.fileName]) ?? const {},
            profile,
            warnings,
          ),
      };
      if (profile.recentWatch.isNotEmpty) restored.add(_Config.history.name);
      if (!sections.contains(_Config.danmakuBindings) &&
          (profile.danmakuBindings.isNotEmpty ||
              profile.danmakuSeriesBindings.isNotEmpty)) {
        restored.add(_Config.danmakuBindings.name);
      }
      for (final entry in writes.entries) {
        final section = entry.key;
        await beforeWriteHook?.call(section.fileName);
        await beforePhaseHook?.call('file:${section.fileName}');
        await VersionedFileStore(
          directory: _directory,
          fileName: section.fileName,
          schemaVersion: section.version,
          writeEnvelope: section.writeEnvelope,
        ).write(entry.value);
        restored.add(section.name);
      }
      if (runtime != null) {
        await beforeWriteHook?.call(markerName);
        await beforePhaseHook?.call('file:$markerName');
        if (runtime.allowMultiInstance) {
          await publishStartupFile(marker, '');
        } else if (await marker.exists()) {
          await marker.delete();
        }
      }
      await repo.transaction((tx) => tx.finishImport(intent.operationId));
    } catch (_) {
      final restoreFailures = await _restoreAndVerifyFiles(
        fileSnapshots: snapshots,
        rollbackOrder: snapshots.keys.toList().reversed.toList(),
      );
      return VelaProfileTransferResult(
        success: false,
        message: restored.isNotEmpty
            ? '配置导入尚未完成，待恢复。'
            : restoreFailures.isNotEmpty
            ? '导入失败，部分文件无法回滚。'
            : '导入失败，已恢复导入前的配置。',
        warnings: List.unmodifiable(restoreFailures),
      );
    }

    try {
      await _cleanJournal();
    } on FileSystemException {
      warnings.add('恢复快照将在下次启动时清理。');
    }
    return VelaProfileTransferResult(
      success: true,
      message: restored.isEmpty ? '备份中没有可恢复的配置。' : '已导入配置。',
      restoredSections: List.unmodifiable(restored),
      warnings: List.unmodifiable(warnings),
      needsReload: restored.isNotEmpty,
    );
  }

  Future<List<String>> _restoreAndVerifyFiles({
    required Map<String, List<int>?> fileSnapshots,
    required List<String> rollbackOrder,
  }) async {
    final failures = <String>[];
    for (final name in rollbackOrder) {
      if (!fileSnapshots.containsKey(name)) continue;
      try {
        final file = _file(name);
        final previous = fileSnapshots[name];
        final current = await _snapshot(file);
        if (!const ListEquality<int>().equals(current, previous)) {
          if (previous == null) {
            await file.delete();
          } else {
            await _replaceBytes(file, previous);
          }
        }
        final verified = await _snapshot(file);
        if (!const ListEquality<int>().equals(verified, previous)) {
          failures.add(name);
        }
      } catch (_) {
        failures.add(name);
      }
    }
    return failures;
  }

  Future<({LibraryProfileImport? intent, String? rollbackJson})>
  _readPendingImportWithRollback(LibraryRepository repo) async {
    if (repo is LibraryM3Repository) {
      return repo.readM3Snapshot((v) async {
        final intent = await v.pendingImport();
        final rollbackJson = intent == null
            ? null
            : await v.pendingImportRollbackSnapshot(intent.operationId);
        return (intent: intent, rollbackJson: rollbackJson);
      });
    }
    final intent = await repo.readSnapshot((v) => v.pendingImport());
    return (intent: intent, rollbackJson: null);
  }

  Future<
    ({
      List<HistoryRow> history,
      List<HistoryRow> episodes,
      List<HistoryRow> series,
      Map<String, ManualBangumiSeriesBinding> manual,
      Map<String, SeriesPreference> preferences,
      List<IdentityOverride> overrides,
      List<MediaSourceEndpoint> endpoints,
    })?
  >
  _readLibraryExportSnapshot(LibraryRepository? repo) async {
    if (repo == null) return null;
    if (repo is LibraryM3Repository) {
      return repo.readM3Snapshot((v) async {
        final manual = await v.manualBangumiBindings();
        final preferences = await v.allPreferences();
        final overrides = await v.overrides();
        final endpoints = await v.endpoints();
        return (
          history: <HistoryRow>[
            for (final w in await v.watchHistory()) _v1History(w),
            for (final p in await v.pendingWatch())
              if (p.status == PendingWatchStatus.pending) _v1History(p.watch),
          ],
          episodes: <HistoryRow>[
            for (final b in await v.episodeBindings()) b.toJson(),
          ],
          series: <HistoryRow>[
            for (final b in await v.seriesBindings()) b.toJson(),
          ],
          manual: manual,
          preferences: preferences,
          overrides: overrides,
          endpoints: endpoints,
        );
      });
    }
    return repo.readSnapshot((v) async {
      final manual = await v.manualBangumiBindings();
      final preferences = <String, SeriesPreference>{};
      for (final s in await v.series()) {
        final pref = await v.preference(s.canonicalId);
        if (pref != null) preferences[s.canonicalId] = pref;
      }
      final overrides = await v.overrides();
      final endpoints = await v.endpoints();
      return (
        history: <HistoryRow>[
          for (final w in await v.watchHistory()) _v1History(w),
          for (final p in await v.pendingWatch())
            if (p.status == PendingWatchStatus.pending) _v1History(p.watch),
        ],
        episodes: <HistoryRow>[
          for (final b in await v.episodeBindings()) b.toJson(),
        ],
        series: <HistoryRow>[
          for (final b in await v.seriesBindings()) b.toJson(),
        ],
        manual: manual,
        preferences: preferences,
        overrides: overrides,
        endpoints: endpoints,
      );
    });
  }

  Map<String, Object?> _merge(
    _Config section,
    Map<String, Object?> local,
    VelaProfileBackup profile,
    List<String> warnings,
  ) => switch (section) {
    _Config.shortcuts => profile.shortcuts!.toJson(),
    _Config.appearance => profile.appearance!.toJson(),
    _Config.settings => _mergeSettings(local, profile),
    _Config.enhancement => _mergeEnhancement(local, profile),
    _Config.audio => _mergeAudio(local, profile.audio!),
    _Config.danmakuBindings => <String, Object?>{
      ...local,
      'version': _Config.danmakuBindings.version,
      if (profile.danmakuPreferences case final preferences?)
        'danmakuPreferences': <String, Object?>{
          ...?_map(local['danmakuPreferences']),
          ...preferences,
        },
      if (profile.danmakuSourceStates case final states?)
        'danmakuSourceStates': states.isEmpty
            ? const []
            : _mergeBindings(
                _rows(local['danmakuSourceStates']),
                [for (final state in states) state.toJson()],
                (row) => _text(row['sourceKey']),
              ),
      if (repository == null && profile.danmakuBindings.isNotEmpty)
        'bindings': _mergeBindings(
          _rows(local['bindings']),
          profile.danmakuBindings,
          _episodeBindingKey,
        ),
      if (repository == null && profile.danmakuSeriesBindings.isNotEmpty)
        'seriesBindings': _mergeBindings(
          _rows(local['seriesBindings']),
          profile.danmakuSeriesBindings,
          _seriesBindingKey,
          mergeRow: _mergeSeriesRow,
        ),
    },
    _Config.danmakuFilters => profile.danmakuBlockRules!.toJson(),
    _Config.workspacePreferences => profile.workspacePreferences!.toJson(),
    _Config.danmakuSourceStates => <String, Object?>{
      'states': [
        for (final s in profile.danmakuSourceStates!)
          DanmakuSourceStateEntry(
            sourceKey: s.sourceKey,
            enabled: s.enabled,
          ).toJson(),
      ],
    },
    _Config.history => <String, Object?>{
      ...local,
      if (profile.recentWatch.isNotEmpty)
        'recent': _mergeHistory(
          _rows(local['recent']),
          profile.recentWatch,
          warnings,
        ),
      if (profile.manualBangumiBindings case final manual?)
        'manualBangumiBindings': _mergeHistoryManualBindings(
          _manualFromHistoryMap(local),
          manual,
        ),
    },
  };

  File _file(String name) => File(p.join(_directory.path, name));

  Future<T> _serial<T>(Future<T> Function() action) {
    final path = p.normalize(_directory.absolute.path);
    final key = Platform.isWindows ? path.toLowerCase() : path;
    final result = (_transfers[key] ?? Future<void>.value()).then(
      (_) => repository == null
          ? action()
          : withLibraryLock(_file(p.join('library', '.profile.lock')), action),
    );
    final settled = result.then<void>((_) {}, onError: (Object _) {});
    _transfers[key] = settled;
    return result.whenComplete(() {
      if (identical(_transfers[key], settled)) _transfers.remove(key);
    });
  }
}

enum _Config {
  shortcuts('vela_shortcuts.json', ShortcutConfig.currentSchemaVersion),
  appearance('vela_appearance.json', AppearancePreferences.currentSchemaVersion),
  settings('vela_settings.json', 1, writeEnvelope: false),
  enhancement(
    'vela_enhancement.json',
    EnhancementPreferences.schemaVersion,
    writeEnvelope: false,
  ),
  audio('vela_audio.json', AudioPreferences.currentSchemaVersion),
  danmakuBindings(
    'vela_danmaku_bindings.json',
    DiskDanmakuBindingStore.schemaVersion,
    writeEnvelope: false,
  ),
  danmakuFilters(
    'vela_danmaku_filters.json',
    DanmakuBlockListConfig.currentSchemaVersion,
  ),
  workspacePreferences('vela_workspace.json', 1),
  danmakuSourceStates('vela_danmaku_sources.json', 1),
  history('vela_state.json', LocalWatchHistoryStore.schemaVersion);

  const _Config(this.fileName, this.version, {this.writeEnvelope = true});

  final String fileName;
  final int version;
  final bool writeEnvelope;
}

VelaProfileTransferResult _failure(String message) =>
    VelaProfileTransferResult(success: false, message: message);

Future<List<int>?> _snapshot(File file) async {
  // A directory at the target must fail instead of appearing to be a new file.
  if (await FileSystemEntity.type(file.path) == FileSystemEntityType.notFound) {
    return null;
  }
  return file.readAsBytes();
}

Map<String, Object?>? _decode(_Config section, List<int>? bytes) {
  if (bytes == null) return null;
  try {
    final raw = utf8.decode(bytes);
    // Enhancement uses an inline schemaVersion, unlike the shared envelope.
    if (section == _Config.enhancement) return _map(jsonDecode(raw));
    return decodeVersionedJsonEnvelope(
      raw,
      currentSchemaVersion: section.version,
    ).payload;
  } on FormatException {
    return null;
  }
}

Future<void> _replaceBytes(File target, List<int> bytes) async {
  await target.parent.create(recursive: true);
  final staged = File('${target.path}.tmp');
  try {
    await staged.writeAsBytes(bytes, flush: true);
    await staged.rename(target.path);
  } on FileSystemException {
    if (await staged.exists()) await staged.delete();
    rethrow;
  }
}

T? _parse<T>(Map<String, Object?>? map, T? Function(Object?) parse) =>
    map == null ? null : parse(map);

Map<String, Object?>? _map(Object? value) =>
    value is Map<String, Object?> ? value : null;

List<Map<String, Object?>> _rows(Object? value) =>
    value is List<Object?> ? value.whereType<Map<String, Object?>>().toList() : [];

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

bool _isSafePortableText(String value) =>
    VelaProfileBackup.scanForbiddenSecretsOrPaths(<String, Object?>{
      'v': value,
    }).isEmpty;

List<String> _collectLanEndpointNames(VelaProfileBackup profile) {
  final endpoints = profile.remoteEndpoints;
  if (endpoints == null || endpoints.isEmpty) return const <String>[];
  final names = <String>[];
  for (final ep in endpoints) {
    final probe = VelaProfileBackup(
      exportedAtUtcIso: profile.exportedAtUtcIso,
      appVersion: profile.appVersion,
      remoteEndpoints: <ProfileRemoteEndpointEntry>[ep],
    );
    if (probe.hasLanRemoteEndpoints) {
      names.add('${ep.displayName} (${ep.baseUri})');
    }
  }
  return List.unmodifiable(names);
}

List<ProfileManualBangumiBinding> _exportManualBindings(
  Map<String, ManualBangumiSeriesBinding> raw,
) {
  final entries = raw.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final out = <ProfileManualBangumiBinding>[];
  for (final entry in entries) {
    final scope = entry.key.trim();
    if (!ProfileManualBangumiBinding.isPortableManualScopeKey(scope)) continue;
    final b = entry.value;
    final parsedAt = DateTime.tryParse(b.updatedAtUtcIso);
    final utcIso = parsedAt != null
        ? parsedAt.toUtc().toIso8601String()
        : '1970-01-01T00:00:00.000Z';
    final candidate = ProfileManualBangumiBinding(
      seriesScopeKey: scope,
      bangumiSubjectId: b.bangumiSubjectId,
      bangumiChineseTitle: b.bangumiChineseTitle,
      bangumiOriginalTitle: b.bangumiOriginalTitle,
      updatedAtUtcIso: utcIso,
    );
    final json = candidate.toJson();
    if (ProfileManualBangumiBinding.fromJson(json) != null &&
        VelaProfileBackup.scanForbiddenSecretsOrPaths(json).isEmpty) {
      out.add(candidate);
    }
  }
  return out;
}

List<ProfileSeriesPreferenceEntry> _exportSeriesPreferences(
  Map<String, SeriesPreference> raw,
) {
  final entries = raw.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final out = <ProfileSeriesPreferenceEntry>[];
  for (final entry in entries) {
    final seriesId = entry.key.trim();
    if (seriesId.isEmpty || !_isSafePortableText(seriesId)) continue;
    final pref = entry.value;
    final safeAudio =
        pref.audioLanguage != null && _isSafePortableText(pref.audioLanguage!)
        ? pref.audioLanguage
        : null;
    final safeSub =
        pref.subtitleLanguage != null &&
            _isSafePortableText(pref.subtitleLanguage!)
        ? pref.subtitleLanguage
        : null;
    final safeSlot =
        pref.slotRef != null && _isSafePortableText(pref.slotRef!)
        ? pref.slotRef
        : null;
    DanmakuFilterConfig? safeFilter = pref.danmakuFilter;
    if (safeFilter != null && safeFilter.blockedKeywords.isNotEmpty) {
      safeFilter = safeFilter.copyWith(
        blockedKeywords: [
          for (final kw in safeFilter.blockedKeywords)
            if (_isSafePortableText(kw)) kw,
        ],
      );
    }
    final candidate = ProfileSeriesPreferenceEntry(
      seriesId: seriesId,
      audioLanguage: safeAudio,
      subtitleLanguage: safeSub,
      subtitleDelayMs: pref.subtitleDelayMs,
      subtitleScale: pref.subtitleScale,
      danmakuEnabled: pref.danmakuEnabled,
      danmakuOffsetMs: pref.danmakuOffsetMs,
      danmakuFilter: safeFilter,
      slotRef: safeSlot,
    );
    final json = candidate.toJson();
    if (ProfileSeriesPreferenceEntry.fromJson(json) != null &&
        VelaProfileBackup.scanForbiddenSecretsOrPaths(json).isEmpty) {
      out.add(candidate);
    }
  }
  return out;
}

List<ProfileIdentityOverrideEntry> _exportIdentityOverrides(
  List<IdentityOverride> raw,
) {
  final active = raw.where((o) => o.revertedAt == null).toList()
    ..sort((a, b) => a.sequence.compareTo(b.sequence));
  final out = <ProfileIdentityOverrideEntry>[];
  for (final o in active) {
    final candidate = ProfileIdentityOverrideEntry(
      overrideId: o.overrideId,
      sequence: o.sequence,
      kind: o.kind == IdentityOverrideKind.split ? 'split' : 'merge',
      fromId: o.fromSeriesId,
      toId: o.toSeriesId,
      createdAt: o.createdAt.toUtc().toIso8601String(),
      endpointId: o.sourceKey?.endpointId,
      providerItemId: o.sourceKey?.providerItemId,
    );
    final json = candidate.toJson();
    if (ProfileIdentityOverrideEntry.fromJson(json) != null &&
        VelaProfileBackup.scanForbiddenSecretsOrPaths(json).isEmpty) {
      out.add(candidate);
    }
  }
  return out;
}

List<ProfileRemoteEndpointEntry> _exportRemoteEndpoints(
  List<MediaSourceEndpoint> raw,
) {
  final sorted = raw.toList()
    ..sort((a, b) => a.endpointId.compareTo(b.endpointId));
  final out = <ProfileRemoteEndpointEntry>[];
  for (final ep in sorted) {
    final protocol = ep.protocol;
    if (protocol == null ||
        ep.kind == MediaSourceKind.localFile ||
        protocol == MediaSourceProtocol.localDirectory ||
        ep.baseUri.isScheme('file')) {
      continue;
    }
    final candidate = ProfileRemoteEndpointEntry(
      endpointId: ep.endpointId,
      kind: ep.kind.name,
      protocol: protocol.name,
      displayName: ep.displayName,
      baseUri: ep.baseUri.toString(),
      readOnly: ep.readOnly,
      enabled: ep.enabled,
    );
    final json = candidate.toJson();
    if (ProfileRemoteEndpointEntry.fromJson(json) != null &&
        VelaProfileBackup.scanForbiddenSecretsOrPaths(<String, Object?>{
          'remoteEndpoints': <Object?>[json],
        }).isEmpty) {
      out.add(candidate);
    }
  }
  return out;
}

ProfileWorkspacePreferences? _sanitizeWorkspacePreferences(
  ProfileWorkspacePreferences? raw,
) {
  if (raw == null) return null;
  final json = raw.toJson();
  if (VelaProfileBackup.scanForbiddenSecretsOrPaths(json).isNotEmpty) {
    return null;
  }
  return ProfileWorkspacePreferences.fromJson(json);
}

List<DanmakuSourceStateEntry>? _parseDanmakuSourceStates(Object? raw) {
  if (raw is! List<Object?>) return null;
  final out = <DanmakuSourceStateEntry>[];
  for (final item in raw) {
    final parsed = DanmakuSourceStateEntry.fromJson(item);
    if (parsed != null) out.add(parsed);
  }
  return out;
}

List<DanmakuSourceStateEntry>? _sanitizeDanmakuSourceStates(
  List<DanmakuSourceStateEntry>? raw,
) {
  if (raw == null) return null;
  final out = <DanmakuSourceStateEntry>[];
  final seen = <String>{};
  for (final item in raw) {
    final key = item.sourceKey.trim();
    if (key.isEmpty || !_isSafePortableText(key) || !seen.add(key)) continue;
    out.add(DanmakuSourceStateEntry(sourceKey: key, enabled: item.enabled));
  }
  return out;
}

Map<String, ManualBangumiSeriesBinding> _manualFromHistoryMap(
  Map<String, Object?>? state,
) {
  final raw = state?['manualBangumiBindings'];
  if (raw is! Map) return const <String, ManualBangumiSeriesBinding>{};
  final out = <String, ManualBangumiSeriesBinding>{};
  for (final entry in raw.entries) {
    final parsed = ManualBangumiSeriesBinding.fromJson(entry.value);
    if (parsed != null) {
      out[parsed.seriesScopeKey] = parsed;
    }
  }
  return out;
}

Map<String, Object?> _mergeHistoryManualBindings(
  Map<String, ManualBangumiSeriesBinding> local,
  List<ProfileManualBangumiBinding> imported,
) {
  final next = <String, ManualBangumiSeriesBinding>{...local};
  if (imported.isEmpty) {
    next.removeWhere(
      (key, _) => ProfileManualBangumiBinding.isPortableManualScopeKey(key),
    );
  } else {
    for (final entry in imported) {
      final existing = next[entry.seriesScopeKey];
      final coverUrl =
          existing != null &&
              existing.bangumiSubjectId == entry.bangumiSubjectId
          ? existing.bangumiCoverUrl
          : null;
      next[entry.seriesScopeKey] = ManualBangumiSeriesBinding(
        seriesScopeKey: entry.seriesScopeKey,
        bangumiSubjectId: entry.bangumiSubjectId,
        bangumiChineseTitle: entry.bangumiChineseTitle,
        bangumiOriginalTitle: entry.bangumiOriginalTitle,
        bangumiCoverUrl: coverUrl,
        updatedAtUtcIso: entry.updatedAtUtcIso,
      );
    }
  }
  return <String, Object?>{
    for (final entry in next.entries) entry.key: entry.value.toJson(),
  };
}

Map<String, Object?> _mergeSettings(
  Map<String, Object?> local,
  VelaProfileBackup profile,
) => {
  ...local,
  'version': _Config.settings.version,
  if (profile.playback != null || profile.allowSpeedWithEnhancement != null)
    'playback': {
      ...?_map(local['playback']),
      if (profile.playback case final playback?) ...{
        ...playback.toJson(),
        'autoNextEpisode': playback.autoPlayNextEpisode,
      },
      'allowSpeedWithEnhancement': ?profile.allowSpeedWithEnhancement,
    },
  if (profile.runtime case final runtime?)
    'runtime': {
      for (final entry in (_map(local['runtime']) ?? {}).entries)
        if (entry.key != 'downloadSource') entry.key: entry.value,
      ...runtime.toJson(),
    },
};

Map<String, Object?> _mergeEnhancement(
  Map<String, Object?> local,
  VelaProfileBackup profile,
) {
  final current = EnhancementPreferences.fromJson(local)!;
  return {
    ...local,
    'schemaVersion': _Config.enhancement.version,
    'enabled': ?profile.enhancementEnabled,
    if (EnhancementPreset.values.any(
      (preset) => preset.name == profile.enhancementPreset,
    ))
      'preset': profile.enhancementPreset,
    if (profile.customEnhancementSlots.isNotEmpty)
      'customSlots': mergeEnhancementSlots(
        current.customSlots,
        profile.customEnhancementSlots,
      ),
  };
}

Map<String, Object?> _mergeAudio(
  Map<String, Object?> local,
  AudioPreferences imported,
) {
  final current = AudioPreferences.fromJson(local);
  return {
    ...local,
    ...imported.copyWith(
      deviceName: imported.deviceName == 'auto'
          ? current.deviceName
          : imported.deviceName,
      deviceDelaysSeconds: {
        ...current.deviceDelaysSeconds,
        ...imported.deviceDelaysSeconds,
      },
    ).toJson(),
  };
}

String? _seriesBindingKey(Map<String, Object?> row) {
  final base = _text(row['seriesKey']);
  if (base == null) return null;
  return DanmakuSeriesBinding.scopedKey(
    base,
    row['seasonNumber'] as int?,
    row['partNumber'] as int?,
  );
}

Map<String, Object?> _mergeSeriesRow(
  Map<String, Object?>? local,
  Map<String, Object?> imported,
) {
  // A complete binding replaces its entire mapping, including absent offsets.
  // Keep local server fields stripped by portable export and support partial
  // legacy rows that only patch an existing binding.
  if (local == null) return imported;
  if (DanmakuSeriesBinding.fromJson(imported) == null) {
    return {...local, ...imported};
  }
  return {
    'serverUrl': ?local['serverUrl'],
    'serverLabel': ?local['serverLabel'],
    ...imported,
  };
}

String? _episodeBindingKey(Map<String, Object?> row) {
  final episode = _text(row['episodeKey']);
  if (episode == null) return null;
  return DanmakuBindingKey(
    mediaCanonicalId: _text(row['mediaCanonicalId']) ?? '',
    episodeKey: episode,
  ).storageKey;
}

List<Map<String, Object?>> _mergeBindings(
  List<Map<String, Object?>> local,
  List<Map<String, Object?>> imported,
  String? Function(Map<String, Object?>) keyOf, {
  HistoryRow Function(HistoryRow?, HistoryRow)? mergeRow,
}) {
  final byKey = {
    for (final row in local) ?keyOf(row): row,
  };
  for (final row in imported) {
    if (keyOf(row) case final key?) {
      final previous = byKey.remove(key);
      byKey[key] = mergeRow?.call(previous, row) ?? {...?previous, ...row};
    }
  }
  return byKey.values.toList();
}

List<Map<String, Object?>> _mergeHistory(
  List<Map<String, Object?>> local,
  List<Map<String, Object?>> imported,
  List<String> warnings,
) {
  final identities = <MediaEpisodeIdentity, int>{
    for (final (index, row) in local.indexed) _historyIdentity(row): index,
  };
  var unmatched = 0;
  for (final row in imported) {
    final identity = _historyIdentity(row);
    final match = matchExactMediaEpisode(identity, identities.keys);
    if (match == null) {
      // Keep the portable record on disk without inventing a playable path.
      final alreadyStored = local.any(
        (record) =>
            _text(record['locator']) == null &&
            jsonEncode(record) == jsonEncode(row),
      );
      if (!alreadyStored) {
        identities[identity] = local.length;
        local.add(row);
      }
      unmatched++;
      continue;
    }
    final index = identities.remove(match.episode)!;
    final previous = local[index];
    final importedTime = DateTime.tryParse(_text(row['lastOpenedAt']) ?? '');
    final localTime = DateTime.tryParse(_text(previous['lastOpenedAt']) ?? '');
    final useImportedProgress =
        importedTime != null &&
        (localTime == null || importedTime.isAfter(localTime));
    final updated = {
      ...previous,
      if (previous['partialHash16Mb'] == null)
        'partialHash16Mb': ?identity.partialFileHash16Mb,
      for (final key in ['bangumiSubjectId', 'seriesKey', 'episodeNumber'])
        if (previous[key] == null && row[key] != null) key: row[key],
      for (final key in [
        'lastPositionMs',
        'durationMs',
        'lastOpenedAt',
        'lastSlot',
      ])
        if (row[key] != null && (useImportedProgress || previous[key] == null))
          key: row[key],
    };
    local[index] = updated;
    identities[_historyIdentity(updated)] = index;
    if (_text(updated['locator']) == null) unmatched++;
  }
  if (unmatched > 0) warnings.add('有 $unmatched 条观看记录尚未匹配本机片源。');
  return local;
}

MediaEpisodeIdentity _historyIdentity(Map<String, Object?> row) =>
    RecentWatchEntry.fromJson({
      ...row,
      'locator': _text(row['locator']) ?? 'portable-history',
      'displayTitle': _text(row['displayTitle']) ?? '',
      'partialHash16Mb': _text(row['partialHash16Mb']) ?? _text(row['md5']),
    })!.episodeIdentity;

HistoryRow _v1History(LibraryWatchRecord watch) {
  final row = watch.toHistoryRow();
  // v1 only accepts numeric slots. Preserve custom IDs in the library.
  if (row['lastSlot'] is! int) row.remove('lastSlot');
  return row;
}

Future<void> _applyLibrary(
  LibraryTransaction tx,
  VelaProfileBackup profile,
  String operationId,
  List<String> warnings,
) async {
  if (profile.recentWatch.isNotEmpty) {
    final history = await tx.watchHistory();
    final pending = (await tx.pendingWatch())
        .where((r) => r.status == PendingWatchStatus.pending)
        .toList();
    final original = [
      for (final w in history) w.toHistoryRow(),
      for (final r in pending) r.watch.toHistoryRow(),
    ];
    // _mergeHistory updates by index or appends. Keep the original row key,
    // local locator and source linkage even after an exact portable match.
    final merged = _mergeHistory([...original], profile.recentWatch, warnings);
    for (final (index, row) in merged.indexed) {
      if (index < original.length && identical(original[index], row)) continue;
      if (index < history.length) {
        final old = history[index];
        await tx.putWatch(
          LibraryWatchRecord(
            recordId: old.recordId,
            sourceKey: old.sourceKey,
            seriesCanonicalId: old.seriesCanonicalId,
            episodeKey: old.episodeKey,
            locator: old.locator,
            displayTitle: old.displayTitle,
            lastOpenedAt: DateTime.parse(row['lastOpenedAt'] as String),
            lastPositionMs: row['lastPositionMs'] as int,
            durationMs: row['durationMs'] as int,
            metadata: row,
          ),
        );
      } else {
        final id = index < original.length
            ? pending[index - history.length].watch.recordId
            : 'profile-$operationId-$index';
        await tx.putPendingWatch(
          PendingWatchRecord.fromLegacy(
            row,
            recordId: id,
            fallbackTime: DateTime.parse(profile.exportedAtUtcIso),
          ),
        );
      }
    }
  }
  if (profile.danmakuBindings.isNotEmpty) {
    final local = {
      for (final b in await tx.episodeBindings()) b.key.storageKey: b,
    };
    for (final row in profile.danmakuBindings) {
      final old = local[_episodeBindingKey(row)];
      final binding = DanmakuEpisodeBinding.fromJson({...?old?.toJson(), ...row});
      if (binding == null) throw const FormatException('Invalid episode binding');
      await tx.setEpisodeBinding(binding.key, binding);
    }
  }
  if (profile.danmakuSeriesBindings.isNotEmpty) {
    final local = {
      for (final b in await tx.seriesBindings()) b.storageKey: b,
    };
    for (final row in profile.danmakuSeriesBindings) {
      final key = _seriesBindingKey(row);
      final binding = DanmakuSeriesBinding.fromJson(
        _mergeSeriesRow(local[key]?.toJson(), row),
      );
      if (binding == null || key == null) {
        throw const FormatException('Invalid series binding');
      }
      local[key] = binding;
      await tx.setSeriesBinding(binding.storageKey, binding);
    }
  }
}
