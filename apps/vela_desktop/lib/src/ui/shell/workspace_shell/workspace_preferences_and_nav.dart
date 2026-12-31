import 'dart:io';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../config/index.dart' show VersionedFileStore;
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../workspace/workspace.dart';
import '../../workspace/search/workspace_search_page.dart';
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
  Future<void>? _pendingPreferences, _savingPreferences, _savingFilter;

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
  WorkspaceSourcesSegment get activeSourcesSegment => _userSelectedSourcesSegment ??
      (endpointCount() > 0 && !_hasOnlineStreamRules
          ? WorkspaceSourcesSegment.local : WorkspaceSourcesSegment.online);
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
    if (!isDisposed() && !_userSelectedTab) _activate(startTab);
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
    if (lib != null) _applyWorkspacePreferences(lib.workspacePreferences);
  }

  void _applyWorkspacePreferences(ProfileWorkspacePreferences prefs) {
    T resolve<T extends Enum>(String field, T current, List<T> choices, String? name) =>
        _editedPreferences.contains(field) ? current :
        choices.where((item) => item.name == name).firstOrNull ?? current;
    final nextFilter = resolve('filter', _libraryFilter, WorkspaceSourceFilter.values, prefs.libraryFilter);
    final nextSort = resolve('sort', _librarySort, WorkspaceLibrarySort.values, prefs.librarySort);
    final nextViewMode = resolve('view', _libraryViewMode, WorkspaceLibraryViewMode.values, prefs.libraryViewMode);
    if ((_libraryFilter, _librarySort, _libraryViewMode) == (nextFilter, nextSort, nextViewMode)) return;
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

  // Transient pages never participate in WorkspaceStartTab serialization.
  final _pages = <WorkspacePage>[];
  bool inDetail = false;
  WorkspacePage? get page => inDetail ? null : _pages.lastOrNull;
  FocusNode? _priorFocus;
  var searchKey = GlobalKey<WorkspaceSearchPageState>();
  WorkspaceSearchLocation? location;
  void saveSearch() {
    final saved = searchKey.currentState?.leave();
    if (saved == null) return;
    location = saved;
    searchKey = GlobalKey<WorkspaceSearchPageState>();
  }
  void openIndex(WorkspaceSearchLocation index) => browse(WorkspacePage.search, index: index);
  void browse(WorkspacePage next, {WorkspaceSearchLocation? index}) {
    if (page == next) {
      if (next == WorkspacePage.search) searchKey.currentState?.focusSearch();
      return;
    }
    _userSelectedTab = true;
    saveSearch();
    if (inDetail) resetPages();
    if (index != null) location = index;
    if (_pages.isEmpty) _priorFocus ??= FocusManager.instance.primaryFocus;
    _pages..remove(next)..add(next);
    onChanged();
  }

  bool back() {
    if (page == null) return false;
    if (_pages.removeLast() == WorkspacePage.search) {
      saveSearch();
      location = null;
    }
    if (_pages.isEmpty) {
      final focus = _priorFocus;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isDisposed() || _pages.isNotEmpty || focus == null || _priorFocus != focus) return;
        _priorFocus = null;
        if (focus.context != null && focus.canRequestFocus) focus.requestFocus();
      });
    }
    onChanged();
    return true;
  }
  void resetPages({bool notify = false}) {
    saveSearch();
    _pages.clear();
    inDetail = false;
    location = null;
    _priorFocus = null;
    if (notify) onChanged();
  }

  void selectTab(WorkspaceTab tab) {
    _userSelectedTab = true;
    _activate(tab);
  }

  void _activate(WorkspaceTab tab) {
    if (_activeTab == tab) return;
    _activeTab = tab;
    schedule();
    publish();
    onChanged();
  }

  void selectSourcesSegment(WorkspaceSourcesSegment segment) {
    if (_userSelectedSourcesSegment == segment) return;
    _userSelectedSourcesSegment = segment;
    onChanged();
  }

  void setHasOnlineStreamRules(bool value) {
    if (_hasOnlineStreamRules == value) return;
    _hasOnlineStreamRules = value;
    if (_userSelectedSourcesSegment == null) onChanged();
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

  Future<bool> _closeForCommand() async {
    final owner = controller();
    await (onRequestCloseMediaForPalette?.call() ?? owner.closeCurrentMedia());
    return !isDisposed() && owner == controller();
  }

  Future<void> openSeriesFromCommandPalette(String canonicalId) async {
    if (isDisposed() || (controller().mediaVisible && !await _closeForCommand())) return;
    if (_activeTab == WorkspaceTab.sources && page == null) {
      selectTab(WorkspaceTab.library);
    }
    await openSeriesDrawer(canonicalId);
  }

  Future<void> openSourceFromCommandPalette(String endpointId) async {
    if (isDisposed() || (controller().mediaVisible && !await _closeForCommand())) return;
    resetPages(notify: true);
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
        final nav = Navigator.of(dialogContext);
        const shape = RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius);
        return AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              side: BorderSide(color: tokens.hairlineBorderColor)),
          title: Text('导入媒体', style: TextStyle(color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.display, fontWeight: FontWeight.w700)),
          content: Text('选择直接打开本地视频文件，或前往片源管理添加本地目录与网络媒体库。',
              style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.body, height: 1.45)),
          actions: [
            TextButton(style: tokens.workspaceActionStyle, onPressed: () => nav.pop(), child: const Text('取消')),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: tokens.textPrimaryColor,
                  side: BorderSide(color: tokens.hairlineBorderColor), shape: shape),
              onPressed: () => nav.pop('sources'),
              icon: const Icon(Icons.folder_copy_outlined, size: 16), label: const Text('管理片源')),
            FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: tokens.actionAccentColor,
                  foregroundColor: tokens.onActionAccentColor, shape: shape),
              onPressed: () => nav.pop('file'),
              icon: const Icon(Icons.video_file_outlined, size: 16), label: const Text('打开本地视频')),
          ],
        );
      },
    );
    if (!context.mounted || choice == null || isDisposed()) return;
    if (choice == 'file') {
      await controller().pickAndOpenLocalVideo();
    } else if (choice == 'sources') {
      resetPages(notify: true);
      selectTab(WorkspaceTab.sources);
    }
  }
}
