import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'danmaku_session/index.dart' show DiskDanmakuBindingStore;
import '../media/bangumi/index.dart';
import '../storage/index.dart';

/// Owns the single connection for the lifetime of the desktop shell.
/// The synchronous factory must not cause native asset resolution.
final class DesktopLibrary {
  DesktopLibrary(this.dataDir, {
    StartupTimingRecorder? recorder,
    this.open = SqliteLibraryRepository.open,
    Future<void> Function()? endOfFrame,
  }) : timing = recorder ?? StartupTimingRecorder.instance,
       _endOfFrame = endOfFrame ?? (() => SchedulerBinding.instance.endOfFrame);

  final VelaDataDir dataDir;
  final StartupTimingRecorder timing;
  final Future<SqliteLibraryRepository> Function(VelaDataDir) open;
  final Future<void> Function() _endOfFrame;
  late final _History _history = _History(this);
  late final _Bindings _bindings = _Bindings(this);
  LocalWatchHistoryStore get history => _history;
  DiskDanmakuBindingStore get bindings => _bindings;
  SqliteLibraryRepository? _repository;
  LibraryCatalogRepository? get catalogRepository =>
      _closing == null ? _repository : null;
  SqliteLibraryRepository? get repository =>
      _closing == null ? _repository : null;
  VelaProfileBackupService? _backup;
  VelaProfileBackupService? get backup => _closing == null ? _backup : null;
  Future<void> Function()? onSettingsRecovery;
  Future<void> Function(List<String>)? onStoreRecovery;
  bool _recoveryFailed = false;
  bool get allowsProfileWrites => !_cancel.isCompleted && !_recoveryFailed;
  Future<void>? _loading;
  Future<void>? _closing;
  bool _storageWarningPending = false;

  /// Only a failed startup warrants a warning, never a pending or closed store.
  bool takeTemporaryStorageWarning() {
    if (_closing != null || !_storageWarningPending) return false;
    _storageWarningPending = false;
    return true;
  }

  final _cancel = Completer<void>();
  final ValueNotifier<ProfileWorkspacePreferences> _workspacePreferences =
      ValueNotifier<ProfileWorkspacePreferences>(
        ProfileWorkspacePreferences.defaults,
      );
  late final VersionedFileStore _workspacePreferencesStore =
      VersionedFileStore(
        directory: Directory(dataDir.rootPath),
        fileName: 'vela_workspace.json',
        schemaVersion: 1,
      );
  bool _workspacePreferencesLoaded = false;
  Future<void>? _workspacePreferencesLoad;

  ProfileWorkspacePreferences get workspacePreferences =>
      _workspacePreferences.value;
  ValueListenable<ProfileWorkspacePreferences>
  get workspacePreferencesListenable => _workspacePreferences;

  Future<void> loadWorkspacePreferences() =>
      _workspacePreferencesLoad ??= _readWorkspacePreferences();

  Future<void> _readWorkspacePreferences() async {
    try {
      final decoded = await _workspacePreferencesStore.read();
      final parsed = ProfileWorkspacePreferences.fromJson(decoded);
      if (parsed != null && parsed.isValid) {
        _workspacePreferencesLoaded = true;
        if (_workspacePreferences.value != parsed) {
          _workspacePreferences.value = parsed;
        }
      }
    } catch (_) {
      // Corrupted workspace view preferences fall back to defaults.
    }
  }

  Future<void> saveWorkspacePreferences(
    ProfileWorkspacePreferences preferences,
  ) async {
    final sanitized = ProfileWorkspacePreferences(
      libraryFilter: ProfileWorkspacePreferences.allowedFilters.contains(
            preferences.libraryFilter,
          )
          ? preferences.libraryFilter
          : 'all',
      librarySort: ProfileWorkspacePreferences.allowedSorts.contains(
            preferences.librarySort,
          )
          ? preferences.librarySort
          : 'lastWatched',
      libraryViewMode: ProfileWorkspacePreferences.allowedViewModes.contains(
            preferences.libraryViewMode,
          )
          ? preferences.libraryViewMode
          : 'grid',
    );
    _workspacePreferencesLoaded = true;
    if (_workspacePreferences.value != sanitized) {
      _workspacePreferences.value = sanitized;
    }
    await _workspacePreferencesStore.write(sanitized.toJson());
  }

  void _applyWorkspacePreferencesFromProfile(
    ProfileWorkspacePreferences preferences,
  ) {
    _workspacePreferencesLoaded = true;
    if (_workspacePreferences.value != preferences) {
      _workspacePreferences.value = preferences;
    }
  }

  Future<SqliteLibraryRepository?> resolveRepository() async {
    if (_closing != null) return null;
    final current = _repository;
    if (current != null) return current;
    final loading = _loading;
    if (loading != null) await loading;
    return repository;
  }

  Future<void> ready() {
    if (_cancel.isCompleted) return Future.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    await Future.any<void>([
      Future.wait([timing.firstFrame, _endOfFrame()]).then<void>((_) {}),
      _cancel.future,
    ]);
    if (_cancel.isCompleted) return;
    timing.markSqliteOpenStarted();
    var phase = 'open';
    SqliteLibraryRepository? repo;
    try {
      repo = await open(dataDir);
      timing.markSqliteOpen(repo.initialMigrationMs);
      phase = 'recoverImport';
      final service = VelaProfileBackupService(
        repository: repo,
        readWorkspacePreferences: () async {
          await loadWorkspacePreferences();
          return _workspacePreferencesLoaded
              ? _workspacePreferences.value
              : null;
        },
        readDanmakuSourceStates: () => _bindings.danmakuSourceStates.isEmpty
            ? null
            : _bindings.danmakuSourceStates,
        onWorkspacePreferencesApplied: _applyWorkspacePreferencesFromProfile,
        onDanmakuSourceStatesApplied: _bindings.applyImportedSourceStates,
      );
      final recovery = await service.recoverPendingImport();
      if (!recovery.success) throw StateError('Pending import failed');
      if (recovery.needsReload) await onSettingsRecovery?.call();
      if (!_cancel.isCompleted && recovery.restoredSections.isNotEmpty) {
        await onStoreRecovery?.call(recovery.restoredSections);
      }
      phase = 'upgradeSchema';
      await repo.ensureCurrentSchema();
      phase = 'stores';
      _repository = repo;
      await _history.readLibrary();
      await _bindings.readLibrary();
      _backup = service;
      timing.markHistoryReady();
    } catch (error) {
      _recoveryFailed = phase == 'recoverImport';
      _repository = null;
      _storageWarningPending = true;
      final failure = '$phase.${classifyLibraryFailure(error).name}';
      timing.markHistoryReady(failure: failure);
      debugPrint('libraryFailure=$failure');
      await _release(() async => repo?.close());
    }
  }

  Future<void> _release(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      debugPrint('libraryDrainFailure=${classifyLibraryFailure(error).name}');
    }
  }

  Future<void> close() => _closing ??= _drain();

  Future<void> _drain() async {
    _cancel.complete();
    await _loading;
    await _release(_history.close);
    await _release(_bindings.close);
    await _release(() async => _repository?.close());
  }
}

// The existing stores select their persistence mode through repository.
// Keep legacy disk I/O disabled even if opening or recovery fails.
final class _History extends LocalWatchHistoryStore {
  _History(this.owner) : super(persistToDisk: false);
  final DesktopLibrary owner;

  @override
  LibraryRepository? get repository => owner._repository;

  Future<void> readLibrary() => super.load();

  @override
  Future<void> load() async {
    await owner.ready();
    if (owner.backup != null) await super.load();
  }
}

final class _Bindings extends DiskDanmakuBindingStore {
  _Bindings(this.owner) : super(
    filePath: owner.dataDir.child('vela_danmaku_bindings.json'),
    persistToDisk: false,
  );
  final DesktopLibrary owner;

  @override
  LibraryRepository? get repository => owner._repository;

  Future<void> readLibrary() => super.load();

  @override
  Future<void> load() => owner.ready();

  @override
  void warmUp() => unawaited(load());
}
