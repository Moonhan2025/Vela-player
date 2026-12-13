import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../media/local_file_media_source_provider.dart';
import '../startup/local_startup_service.dart';
import '../startup/single_instance_ipc.dart';
import '../storage/legacy_library_migration.dart';
import '../storage/library_recovery.dart';
import 'versioned_file_store.dart';

final class VelaProfileTransferResult {
  const VelaProfileTransferResult({
    required this.success,
    required this.message,
    this.restoredSections = const [],
    this.warnings = const [],
    this.needsReload = false,
  });

  final bool success;
  final String message;
  final List<String> restoredSections;
  final List<String> warnings;
  final bool needsReload;
}

/// Transfers persisted settings. The caller coordinates reload and active stores.
final class VelaProfileBackupService {
  VelaProfileBackupService({
    Directory? directory,
    this.appVersion = kAppVersion,
    this.beforeWriteHook,
    this.repository,
  }) : _directory = directory ?? Directory(libraryRoot(repository).rootPath);

  final Directory _directory;
  final LibraryRepository? repository;
  final String appVersion;
  final FutureOr<void> Function(String fileName)? beforeWriteHook;
  static final _transfers = <String, Future<void>>{};

  Future<VelaProfileBackup> buildProfile() => _serial(_buildProfile);

  Future<VelaProfileBackup> _buildProfile() async {
    final repo = repository;
    final library = await repo?.readSnapshot((v) async => (
      history: [
        for (final w in await v.watchHistory()) _v1History(w),
        for (final p in await v.pendingWatch())
          if (p.status == PendingWatchStatus.pending) _v1History(p.watch),
      ],
      episodes: [for (final b in await v.episodeBindings()) b.toJson()],
      series: [for (final b in await v.seriesBindings()) b.toJson()],
    ));
    final saved = <_Config, Map<String, Object?>?>{
      for (final section in _Config.values)
        if (repo == null || section != _Config.history)
          section: _decode(section, await _snapshot(_file(section.fileName))),
    };
    final settings = saved[_Config.settings];
    final playback = _map(settings?['playback']);
    final runtime = _map(settings?['runtime']);
    final allowSpeed = playback?['allowSpeedWithEnhancement'];
    final enhancement = EnhancementPreferences.fromJson(saved[_Config.enhancement]);
    final bindings = saved[_Config.danmakuBindings];
    return VelaProfileBackup.sanitized(
      exportedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
      appVersion: appVersion,
      shortcuts: _parse(saved[_Config.shortcuts], ShortcutConfig.fromJson),
      appearance: _parse(saved[_Config.appearance], AppearancePreferences.fromJson),
      playback: _parse(playback, PlaybackPreferences.fromJson),
      runtime: _parse(runtime, AppRuntimePreferences.fromJson),
      allowSpeedWithEnhancement: allowSpeed is bool ? allowSpeed : null,
      customEnhancementSlots: enhancement?.customSlots ?? const [],
      enhancementEnabled: enhancement?.enabled,
      enhancementPreset: enhancement?.preset.name,
      audio: _parse(saved[_Config.audio], AudioPreferences.fromJson),
      danmakuPreferences: _map(bindings?['danmakuPreferences']),
      danmakuBlockRules: _parse(
        saved[_Config.danmakuFilters], DanmakuBlockListConfig.fromJson,
      ),
      danmakuBindings: library?.episodes ?? _rows(bindings?['bindings']),
      danmakuSeriesBindings: library?.series ?? _rows(bindings?['seriesBindings']),
      recentWatch: library?.history ?? _rows(saved[_Config.history]?['recent']),
    );
  }

  Future<VelaProfileTransferResult> exportToFile(File target) => _serial(() async {
    if (!target.path.toLowerCase().endsWith('.vela-profile')) {
      return _failure('请选择 .vela-profile 文件作为导出目标。');
    }
    try {
      final raw = (await _buildProfile()).encodePrettyJson();
      if (VelaProfileBackup.scanForbiddenSecretsOrPaths(raw).isNotEmpty) {
        return _failure('导出配置未通过脱敏校验。');
      }
      await _replaceBytes(target, utf8.encode(raw));
      return const VelaProfileTransferResult(
        success: true, message: '已导出脱敏配置。',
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
      validation = VelaProfileBackup.decodeAndValidate(await source.readAsString());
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

  /// Run before opening live stores. A prepared operation has no user-visible
  /// writes. An applied operation may only replay file finalization.
  Future<VelaProfileTransferResult> recoverPendingImport() => _serial(() async {
    final repo = repository;
    if (repo != null) {
      final pending = await repo.readSnapshot((v) => v.pendingImport());
      if (pending != null) {
        if (pending.phase == LibraryImportPhase.applied) {
          return _restore(pending.profile, [], appliedId: pending.operationId);
        }
        await repo.transaction((tx) => tx.finishImport(pending.operationId));
      }
      await _cleanJournal();
    }
    return const VelaProfileTransferResult(success: true, message: '无需恢复配置。');
  });

  Future<Map<String, List<int>?>> _fileSnapshots(
    List<String> names,
    String operationId, {
    required bool recovering,
  }) async {
    final snapshots = <String, List<int>?>{};
    if (recovering && await _journal.exists()) {
      final saved = jsonDecode(await _journal.readAsString()) as Map;
      if (saved['operationId'] != operationId) throw StateError('Journal mismatch');
      final files = saved['files'] as Map;
      // Never use journal-supplied paths.
      for (final name in names) {
        if (!files.containsKey(name)) throw StateError('Missing snapshot');
        snapshots[name] = files[name] == null ? null : base64Decode(files[name] as String);
      }
    } else {
      for (final name in names) {
        snapshots[name] = await _snapshot(_file(name));
      }
      if (repository != null) {
        await _replaceBytes(_journal, utf8.encode(jsonEncode({
          'operationId': operationId,
          'files': {
            for (final entry in snapshots.entries)
              entry.key: entry.value == null ? null : base64Encode(entry.value!),
          },
        })));
      }
    }
    return snapshots;
  }

  Future<VelaProfileTransferResult> _restore(
    VelaProfileBackup profile,
    List<String> warnings, {
    String? appliedId,
  }) async {
    final repo = repository;
    final operationId = appliedId ??
        '${DateTime.now().microsecondsSinceEpoch}-$pid-${Random.secure().nextInt(1 << 32)}';
    final runtime = profile.runtime;
    final sections = <_Config>[
      if (profile.shortcuts != null) _Config.shortcuts,
      if (profile.appearance != null) _Config.appearance,
      if (profile.playback != null || runtime != null ||
          profile.allowSpeedWithEnhancement != null) _Config.settings,
      if (profile.enhancementEnabled != null ||
          profile.enhancementPreset != null ||
          profile.customEnhancementSlots.isNotEmpty) _Config.enhancement,
      if (profile.audio != null) _Config.audio,
      if (profile.danmakuPreferences != null || repo == null &&
          (profile.danmakuBindings.isNotEmpty || profile.danmakuSeriesBindings.isNotEmpty))
        _Config.danmakuBindings,
      if (profile.danmakuBlockRules != null) _Config.danmakuFilters,
      if (repo == null && profile.recentWatch.isNotEmpty) _Config.history,
    ];
    const markerName = LocalStartupService.multiInstanceMarker;
    final marker = _file(markerName);
    final restored = <String>[];
    final snapshots = <String, List<int>?>{};
    final changed = <String>[];
    try {
      final names = [
        for (final section in sections) section.fileName,
        if (runtime != null) markerName,
      ];
      if (repo != null && appliedId == null &&
          await repo.readSnapshot((v) => v.pendingImport()) != null) {
        return _failure('已有未完成的配置导入。');
      }
      snapshots.addAll(await _fileSnapshots(names, operationId, recovering: appliedId != null));
      final writes = <_Config, Map<String, Object?>>{
        for (final section in sections)
          section: _merge(
            section,
            _decode(section, snapshots[section.fileName]) ?? {},
            profile,
            warnings,
          ),
      };
      if (repo != null) {
        if (appliedId == null) {
          await repo.transaction((tx) => tx.prepareImport(operationId, profile));
          await repo.transaction((tx) async {
            final intent = await tx.pendingImport();
            if (intent?.operationId != operationId || intent?.phase != LibraryImportPhase.prepared) {
              throw StateError('Import ownership lost');
            }
            await _applyLibrary(tx, profile, operationId, warnings);
            await tx.markImportApplied(operationId);
          });
        }
        if (profile.recentWatch.isNotEmpty) restored.add(_Config.history.name);
        if (!sections.contains(_Config.danmakuBindings) &&
            (profile.danmakuBindings.isNotEmpty || profile.danmakuSeriesBindings.isNotEmpty)) {
          restored.add(_Config.danmakuBindings.name);
        }
      }
      for (final entry in writes.entries) {
        final section = entry.key;
        await beforeWriteHook?.call(section.fileName);
        await VersionedFileStore(
          directory: _directory,
          fileName: section.fileName,
          schemaVersion: section.version,
          writeEnvelope: section.writeEnvelope,
        ).write(entry.value);
        changed.add(section.fileName);
        restored.add(section.name);
      }
      if (runtime != null) {
        await beforeWriteHook?.call(markerName);
        // The startup publisher can report a cleanup failure after renaming.
        changed.add(markerName);
        if (runtime.allowMultiInstance) {
          await publishStartupFile(marker, '');
        } else if (await marker.exists()) {
          await marker.delete();
        }
      }
      if (repo != null) {
        await repo.transaction((tx) => tx.finishImport(operationId));
      }
    } catch (_) {
      final restoreFailures = <String>[];
      // On restart even a file not yet visited may be from the crashed run.
      final rollback = appliedId == null ? changed : snapshots.keys.toList();
      for (final name in rollback.reversed) {
        try {
          final file = _file(name);
          final previous = snapshots[name];
          final current = await _snapshot(file);
          if (const ListEquality<int>().equals(current, previous)) continue;
          if (previous == null) {
            await file.delete();
          } else {
            await _replaceBytes(file, previous);
          }
        } catch (_) {
          restoreFailures.add(name);
        }
      }
      return VelaProfileTransferResult(
        success: false,
        message: repo != null && restored.isNotEmpty
            ? '配置导入尚未完成，待恢复。'
            : restoreFailures.isNotEmpty
            ? '导入失败，部分文件无法回滚。'
            : changed.isEmpty
                ? '无法导入配置。原有配置已保留。'
                : '导入失败，已恢复导入前的配置。',
        warnings: List.unmodifiable(restoreFailures),
      );
    }
    if (repo != null) {
      try {
        await _cleanJournal();
      } on FileSystemException {
        // The durable intent is already cleared. Never undo a finished import.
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
    _Config.danmakuBindings when repository != null => {
      'version': _Config.danmakuBindings.version,
      'danmakuPreferences': {
        ...?_map(local['danmakuPreferences']), ...?profile.danmakuPreferences,
      },
    },
    _Config.danmakuBindings => {
      ...local,
      'version': _Config.danmakuBindings.version,
      if (profile.danmakuPreferences case final preferences?)
        'danmakuPreferences': {...?_map(local['danmakuPreferences']), ...preferences},
      if (profile.danmakuBindings.isNotEmpty)
        'bindings': _mergeBindings(
          _rows(local['bindings']), profile.danmakuBindings, _episodeBindingKey,
        ),
      if (profile.danmakuSeriesBindings.isNotEmpty)
        'seriesBindings': _mergeBindings(
          _rows(local['seriesBindings']), profile.danmakuSeriesBindings,
          (row) => _text(row['seriesKey'])?.toLowerCase(),
        ),
    },
    _Config.danmakuFilters => profile.danmakuBlockRules!.toJson(),
    _Config.history => {
      ...local,
      'recent': _mergeHistory(_rows(local['recent']), profile.recentWatch, warnings),
    },
  };

  File _file(String name) => File(p.join(_directory.path, name));

  Future<T> _serial<T>(Future<T> Function() action) {
    final path = p.normalize(_directory.absolute.path);
    final key = Platform.isWindows ? path.toLowerCase() : path;
    final result = (_transfers[key] ?? Future<void>.value()).then((_) =>
        repository == null ? action() :
            withLibraryLock(_file(p.join('library', '.profile.lock')), action));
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
  enhancement('vela_enhancement.json', EnhancementPreferences.schemaVersion,
      writeEnvelope: false),
  audio('vela_audio.json', AudioPreferences.currentSchemaVersion),
  danmakuBindings('vela_danmaku_bindings.json', DiskDanmakuBindingStore.schemaVersion,
      writeEnvelope: false),
  danmakuFilters('vela_danmaku_filters.json', DanmakuBlockListConfig.currentSchemaVersion),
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
      raw, currentSchemaVersion: section.version,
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

T? _parse<T>(Map<String, Object?>? map, T Function(Object?) parse) =>
    map == null ? null : parse(map);

Map<String, Object?>? _map(Object? value) =>
    value is Map<String, Object?> ? value : null;

List<Map<String, Object?>> _rows(Object? value) =>
    value is List<Object?> ? value.whereType<Map<String, Object?>>().toList() : [];

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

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
  final slots = {for (final slot in current.customSlots) slot.id: slot};
  final importedSlots = <String, CustomEnhancementSlot>{
    for (final slot in profile.customEnhancementSlots)
      slot.id: slot.copyWith(
        postProcess: slot.postProcess.copyWith(
          glslShaderPaths: slots[slot.id]?.postProcess.glslShaderPaths,
        ),
      ),
  };
  return {
    ...local,
    'schemaVersion': _Config.enhancement.version,
    'enabled': ?profile.enhancementEnabled,
    if (EnhancementPreset.values.any((preset) => preset.name == profile.enhancementPreset))
      'preset': profile.enhancementPreset,
    if (importedSlots.isNotEmpty)
      'customSlots': [
        for (final slot in {...importedSlots, ...slots, ...importedSlots}
            .values.take(kMaxCustomEnhancementSlots))
          slot.toJson(),
      ],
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
      deviceName: imported.deviceName == 'auto' ? current.deviceName : imported.deviceName,
      deviceDelaysSeconds: {
        ...current.deviceDelaysSeconds,
        ...imported.deviceDelaysSeconds,
      },
    ).toJson(),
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
  String? Function(Map<String, Object?>) keyOf,
) {
  final byKey = {
    for (final row in local)
      ?keyOf(row): row,
  };
  for (final row in imported) {
    if (keyOf(row) case final key?) {
      final previous = byKey.remove(key);
      byKey[key] = {...?previous, ...row};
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
      final alreadyStored = local.any((record) => _text(record['locator']) == null &&
          jsonEncode(record) == jsonEncode(row));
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
    final useImportedProgress = importedTime != null &&
        (localTime == null || importedTime.isAfter(localTime));
    final updated = {
      ...previous,
      if (previous['partialHash16Mb'] == null)
        'partialHash16Mb': ?identity.partialFileHash16Mb,
      for (final key in ['bangumiSubjectId', 'seriesKey', 'episodeNumber'])
        if (previous[key] == null && row[key] != null) key: row[key],
      for (final key in ['lastPositionMs', 'durationMs', 'lastOpenedAt', 'lastSlot'])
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
        .where((r) => r.status == PendingWatchStatus.pending).toList();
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
        await tx.putWatch(LibraryWatchRecord(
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
        ));
      } else {
        final id = index < original.length
            ? pending[index - history.length].watch.recordId
            : 'profile-$operationId-$index';
        await tx.putPendingWatch(PendingWatchRecord.fromLegacy(
          row, recordId: id, fallbackTime: DateTime.parse(profile.exportedAtUtcIso),
        ));
      }
    }
  }
  if (profile.danmakuBindings.isNotEmpty) {
    final local = {for (final b in await tx.episodeBindings()) b.key.storageKey: b};
    for (final row in profile.danmakuBindings) {
      final old = local[_episodeBindingKey(row)];
      final binding = DanmakuEpisodeBinding.fromJson({...?old?.toJson(), ...row});
      if (binding == null) throw const FormatException('Invalid episode binding');
      await tx.setEpisodeBinding(binding.key, binding);
    }
  }
  if (profile.danmakuSeriesBindings.isNotEmpty) {
    final local = {for (final b in await tx.seriesBindings()) b.seriesKey.toLowerCase(): b};
    for (final row in profile.danmakuSeriesBindings) {
      final key = _text(row['seriesKey'])?.toLowerCase();
      final binding = DanmakuSeriesBinding.fromJson({...?local[key]?.toJson(), ...row});
      if (binding == null || key == null) throw const FormatException('Invalid series binding');
      await tx.setSeriesBinding(key, binding);
    }
  }
}
