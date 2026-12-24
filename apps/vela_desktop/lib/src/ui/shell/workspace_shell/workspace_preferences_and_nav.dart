import 'dart:io';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../config/index.dart' show VersionedFileStore;
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../workspace/workspace.dart';
import 'workspace_history_and_labels.dart';

/// Selection and edited preferences survive asynchronous startup reads.
final class WorkspaceNavigation {
  WorkspaceNavigation(this._activeTab, {
    required this.controller, required this.isDisposed, required this.onChanged,
    required this.schedule, required this.publish, required this.reloadDrawer,
    required this.endpointCount, required this.onRequestCloseMediaForPalette,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isDisposed;
  final VoidCallback onChanged, schedule, publish;
  final Future<void> Function(String) reloadDrawer;
  final int Function() endpointCount;
  final Future<void> Function()? onRequestCloseMediaForPalette;

  WorkspaceTab _activeTab;
  bool _userSelectedTab = false;
  WorkspaceSourcesSegment? _userSelectedSourcesSegment;
  bool _hasOnlineStreamRules = false;
  WorkspaceSourceFilter _libraryFilter = WorkspaceSourceFilter.all;
  WorkspaceLibrarySort _librarySort = WorkspaceLibrarySort.lastWatched;
  WorkspaceLibraryViewMode _libraryViewMode = WorkspaceLibraryViewMode.grid;
  final _editedPreferences = <String>{};
  Future<void>? _pendingPreferences;
  Future<void>? _savingPreferences;
  Future<void>? _savingFilter;

  Future<void> flushWorkspacePreferences() async {
    await _pendingPreferences;
    await _savingPreferences;
    await _savingFilter;
  }
  WorkspaceLibraryFilter _practicalFilter = WorkspaceLibraryFilter.all;
  int _filterRevision = 0;
  String? _selectedEndpointId;
  int _selectedHeroIndex = 0;

  bool _drawerOpen = false;
  String? _drawerSeriesId;
  SourceItemKey? _drawerSelectedSourceKey;

  WorkspaceTab get activeTab => _activeTab;
  WorkspaceSourcesSegment get activeSourcesSegment {
    final selected = _userSelectedSourcesSegment;
    if (selected != null) return selected;
    if (endpointCount() > 0 && !_hasOnlineStreamRules) {
      return WorkspaceSourcesSegment.local;
    }
    return WorkspaceSourcesSegment.online;
  }
  WorkspaceSourceFilter get libraryFilter => _libraryFilter;
  WorkspaceLibrarySort get librarySort => _librarySort;
  WorkspaceLibraryViewMode get libraryViewMode => _libraryViewMode;
  String? get selectedEndpointId => _selectedEndpointId;
  int get selectedHeroIndex => _selectedHeroIndex;

  bool get isDrawerOpen => _drawerOpen;
  String? get drawerSeriesId => _drawerSeriesId;
  SourceItemKey? get drawerSelectedSourceKey => _drawerSelectedSourceKey;
  WorkspaceLibraryFilter get practicalFilter => _practicalFilter;

  void resetPreferences() {
    _editedPreferences.clear();
    _pendingPreferences = null;
    _practicalFilter = WorkspaceLibraryFilter.all;
  }

  void applyDefaultTab(WorkspaceTab startTab) {
    if (isDisposed() || _userSelectedTab) return;
    if (_activeTab != startTab) {
      _activeTab = startTab;
      schedule();
      publish();
      onChanged();
    }
  }

  Future<bool> loadPreferences() async {
    final lib = controller().library;
    if (lib != null) {
      await lib.ready();
      if (isDisposed()) return false;
      final revision = _filterRevision;
      final extra = await _filterStore?.read();
      if (isDisposed() || lib != controller().library) return false;
      if (revision == _filterRevision && extra != null) {
        _practicalFilter = WorkspaceLibraryFilter.values
            .where((f) => f.name == extra['filter']).firstOrNull ??
            WorkspaceLibraryFilter.all;
      }
      await lib.loadWorkspacePreferences();
      if (isDisposed() || lib != controller().library) return false;
      _applyWorkspacePreferences(lib.workspacePreferences);
    }
    return !isDisposed();
  }

  void preferencesChanged() {
    if (isDisposed()) return;
    final lib = controller().library;
    if (lib == null) return;
    _applyWorkspacePreferences(lib.workspacePreferences);
  }

  void _applyWorkspacePreferences(ProfileWorkspacePreferences prefs) {
    final filter = WorkspaceSourceFilter.values
        .where((value) => value.name == prefs.libraryFilter)
        .firstOrNull;
    final sort = WorkspaceLibrarySort.values
        .where((value) => value.name == prefs.librarySort)
        .firstOrNull;
    final viewMode = WorkspaceLibraryViewMode.values
        .where((value) => value.name == prefs.libraryViewMode)
        .firstOrNull;
    if (filter == null && sort == null && viewMode == null) return;
    final nextFilter = _editedPreferences.contains('filter') ? _libraryFilter : filter ?? _libraryFilter;
    final nextSort = _editedPreferences.contains('sort') ? _librarySort : sort ?? _librarySort;
    final nextViewMode = _editedPreferences.contains('view') ? _libraryViewMode : viewMode ?? _libraryViewMode;
    if (_libraryFilter == nextFilter && _librarySort == nextSort &&
        _libraryViewMode == nextViewMode) {
      return;
    }
    _libraryFilter = nextFilter;
    _librarySort = nextSort;
    _libraryViewMode = nextViewMode;
    onChanged();
  }

  // Coalesce edits while the initial read is pending. VersionedFileStore
  // serializes the writes once the untouched fields have been restored.
  void _persistWorkspacePreferences([String field = 'filter']) {
    final lib = controller().library;
    if (lib == null) return;
    _editedPreferences.add(field);
    _pendingPreferences ??= lib.loadWorkspacePreferences().then((_) async {
      if (lib != controller().library) return;
      if (!isDisposed()) _applyWorkspacePreferences(lib.workspacePreferences);
      final old = lib.workspacePreferences;
      final next = ProfileWorkspacePreferences(
        libraryFilter: _editedPreferences.contains('filter') ? _libraryFilter.name : old.libraryFilter,
        librarySort: _editedPreferences.contains('sort') ? _librarySort.name : old.librarySort,
        libraryViewMode: _editedPreferences.contains('view') ? _libraryViewMode.name : old.libraryViewMode,
      );
      _editedPreferences.clear();
      _pendingPreferences = null;
      if (old != next) {
        _savingPreferences = lib.saveWorkspacePreferences(next).catchError((Object _) {
          if (!isDisposed()) controller().pushToast('未能保存番剧库偏好');
        });
        await _savingPreferences;
      }
    });
  }

  VersionedFileStore? get _filterStore {
    final dir = controller().library?.dataDir;
    return dir == null ? null : VersionedFileStore(
      directory: Directory(dir.rootPath),
      fileName: 'vela_library_filter.json', schemaVersion: 1,
    );
  }

  void setPracticalFilter(WorkspaceLibraryFilter filter) {
    _filterRevision++;
    _practicalFilter = filter;
    _savingFilter = _filterStore?.write({'filter': filter.name}).catchError((Object _) {
      if (!isDisposed()) controller().pushToast('未能保存筛选条件');
    });
    onChanged();
  }

  void selectTab(WorkspaceTab tab) {
    _userSelectedTab = true;
    if (_activeTab == tab) return;
    _activeTab = tab;
    schedule();
    publish();
    onChanged();
  }

  void selectSourcesSegment(WorkspaceSourcesSegment segment) {
    if (_userSelectedSourcesSegment == segment && activeSourcesSegment == segment) {
      return;
    }
    _userSelectedSourcesSegment = segment;
    onChanged();
  }

  void setHasOnlineStreamRules(bool value) {
    if (_hasOnlineStreamRules == value) return;
    _hasOnlineStreamRules = value;
    if (_userSelectedSourcesSegment == null) {
      onChanged();
    }
  }

  void setLibraryFilter(WorkspaceSourceFilter filter) {
    if (_libraryFilter == filter) return;
    _libraryFilter = filter;
    onChanged();
    _persistWorkspacePreferences();
  }

  void setLibrarySort(WorkspaceLibrarySort sort) {
    if (_librarySort == sort) return;
    _librarySort = sort;
    onChanged();
    _persistWorkspacePreferences('sort');
  }

  void setLibraryViewMode(WorkspaceLibraryViewMode mode) {
    if (_libraryViewMode == mode) return;
    _libraryViewMode = mode;
    onChanged();
    _persistWorkspacePreferences('view');
  }

  void selectEndpoint(String endpointId) {
    if (_selectedEndpointId == endpointId) return;
    _selectedEndpointId = endpointId;
    schedule();
    onChanged();
  }

  void selectHeroIndex(int index) {
    if (_selectedHeroIndex == index) return;
    _selectedHeroIndex = index;
    onChanged();
  }

  void closeDrawer() {
    if (!_drawerOpen) return;
    _drawerOpen = false;
    publish();
    onChanged();
  }

  Future<void> openSeriesDrawer(String seriesCanonicalId) async {
    if (isDisposed()) return;
    _drawerSeriesId = seriesCanonicalId;
    _drawerOpen = true;
    _drawerSelectedSourceKey = null;
    publish();
    onChanged();
    await reloadDrawer(seriesCanonicalId);
  }

  Future<void> openSeriesFromCommandPalette(String canonicalId) async {
    if (isDisposed()) return;
    if (controller().mediaVisible) {
      await (onRequestCloseMediaForPalette?.call() ??
          controller().closeCurrentMedia());
    }
    if (isDisposed()) return;
    if (_activeTab == WorkspaceTab.sources) {
      selectTab(WorkspaceTab.library);
    }
    await openSeriesDrawer(canonicalId);
  }

  Future<void> openSourceFromCommandPalette(String endpointId) async {
    if (isDisposed()) return;
    if (controller().mediaVisible) {
      await (onRequestCloseMediaForPalette?.call() ??
          controller().closeCurrentMedia());
    }
    if (isDisposed()) return;
    closeDrawer();
    _selectedEndpointId = endpointId;
    _userSelectedSourcesSegment = WorkspaceSourcesSegment.local;
    selectTab(WorkspaceTab.sources);
  }

  void selectDrawerVersion(SourceItemKey sourceKey) => _drawerSelectedSourceKey = sourceKey;
  void followMerge(String targetId) => _drawerSeriesId = targetId;
  void resetHero() => _selectedHeroIndex = 0;
  void savedEndpoint(String id) => _selectedEndpointId = id;
  void removedEndpoint(String id) {
    if (_selectedEndpointId == id) _selectedEndpointId = null;
  }

  void reconcileEndpoints(WorkspaceCatalogData data, int remoteCount) {
    if (remoteCount == 0 && _libraryFilter.isNetwork) {
      _libraryFilter = WorkspaceSourceFilter.all;
      _persistWorkspacePreferences();
    }
    if (_selectedEndpointId == null ||
        !data.endpoints.any((ep) => ep.endpointId == _selectedEndpointId)) {
      _selectedEndpointId = data.endpoints.firstOrNull?.endpointId;
    }
  }

  void viewLibraryForEndpoint(MediaSourceEndpoint? ep) {
    if (ep != null) {
      final proto = effectiveProtocol(ep);
      _libraryFilter = switch (proto) {
        MediaSourceProtocol.localDirectory => WorkspaceSourceFilter.local,
        MediaSourceProtocol.webdav => WorkspaceSourceFilter.webdav,
        MediaSourceProtocol.emby => WorkspaceSourceFilter.emby,
        MediaSourceProtocol.jellyfin => WorkspaceSourceFilter.jellyfin,
      };
    }
    selectTab(WorkspaceTab.library);
    _persistWorkspacePreferences();
  }

  Future<void> openImportDialog(BuildContext context) async {
    if (isDisposed()) return;
    final choice = await showControlCenterDialog<String>(
      context: context,
      builder: (dialogContext) {
        final tokens = VelaAppearanceScope.of(dialogContext);
        return AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            side: BorderSide(color: tokens.hairlineBorderColor),
          ),
          title: const Text(
            '导入媒体',
            style: TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.display,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: const Text(
            '选择直接打开本地视频文件，或前往片源管理添加本地目录与网络媒体库。',
            style: TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.body,
              height: 1.45,
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: BorderSide(color: tokens.hairlineBorderColor),
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('sources'),
              icon: const Icon(Icons.folder_copy_outlined, size: 16),
              label: const Text('管理片源'),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: tokens.accentColor,
                foregroundColor: tokens.onAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('file'),
              icon: const Icon(Icons.video_file_outlined, size: 16),
              label: const Text('打开本地视频'),
            ),
          ],
        );
      },
    );
    if (!context.mounted || choice == null || isDisposed()) return;
    if (choice == 'file') {
      await controller().pickAndOpenLocalVideo();
    } else if (choice == 'sources') {
      selectTab(WorkspaceTab.sources);
    }
  }
}
