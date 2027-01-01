import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'src/app/app_settings_store.dart';
import 'src/app/desktop_player_factory.dart';
import 'src/app/player_startup_coordinator.dart';
import 'src/media/remote/auth/playback_auth_session.dart' show PlaybackConnectionFailure;
import 'src/media/remote/subtitles/secure_external_subtitle_loader.dart' show SecureExternalSubtitleLoader;
import 'src/app/appearance_store.dart';
import 'src/app/playback_orchestrator/sleep_recovery.dart';
import 'src/app/shortcut_coordinator.dart';
import 'src/app/vela_player_controller.dart';
import 'src/config/vela_data_dir.dart';
import 'src/config/vela_runtime_config.dart';
import 'src/danmaku/danmu_api_sidecar_client.dart';
import 'src/media/bangumi/index.dart';
import 'src/playback/isolated_player_backend.dart';
import 'src/playback/playback_transport.dart';
import 'src/playback/playback_worker_entry.dart';
import 'src/quality/network_settings.dart';
import 'src/startup/local_startup_service.dart';
import 'src/startup/single_instance_ipc.dart';
import 'src/startup/startup_env_cache_store.dart';
import 'src/startup/startup_env_probe.dart';
import 'src/startup/startup_gate.dart';
import 'src/startup/startup_timing.dart';
import 'src/testing/vela_test_bridge.dart';
import 'src/ui/appearance_tokens_ext.dart';
import 'src/ui/home_landing_slot.dart';
import 'src/ui/shell/workspace_shell_coordinator.dart';
import 'src/ui/vela_shell_page.dart';
import 'src/ui/workspace/offline_metadata_notice.dart';
import 'src/ui/workspace/work_detail/models.dart';
import 'src/ui/workspace/workspace_models.dart';

@pragma('vm:entry-point')
Future<void> velaPlaybackWorker() async {
  final config = VelaRuntimeConfig.load();
  await runPlaybackWorker(
    connectionReport: (error) => error is PlaybackConnectionFailure ? error.report : null,
    libmpvPath: config.resolveLibmpvPath(),
    mpvLogFile: config.mpvLogFile,
  );
}

void main(List<String> args) {
  StartupTimingRecorder.instance.startMain();
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 200 * 1024 * 1024;
  VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore();
  unawaited(VelaNetworkSettingsStore.instance.load());
  StreamCoverCache.instance = StreamCoverCache();
  final runtimeConfig = VelaRuntimeConfig.load();
  final session = SingleInstanceIpc.nativeSession;
  final settings = AppSettingsStore();
  // Do not dispatch optional requests before the stored opt-out is loaded.
  RecentThumbCache.alternatePostersEnabled = false;
  void syncPosterPolicy() {
    RecentThumbCache.alternatePostersEnabled =
        settings.runtimePreferences.alternatePosters;
  }

  settings.runtimePreferencesListenable.addListener(syncPosterPolicy);
  final appearance = AppearanceStore();
  final shortcuts = ShortcutCoordinator();
  final cacheStore = StartupEnvCacheStore();
  DesktopPlayerFactory.createPlayer = (host, log, quality) {
    final worker = PlaybackTransport(
      requireProbe: true,
      connectionFailure: PlaybackConnectionFailure.new,
    );
    final backend = IsolatedPlayerBackend(surfaceHost: host, rpc: worker, mpvLogFile: log);
    backend.readQualityConfig = quality;
    backend.createSubtitleLoader = () {
      // Loader cleanup is process-local. Keep the window's temporary
      // subtitle mounts outside the backend's default sweep directory.
      final temp = VelaDataDir.current().child('temp');
      final scope = VelaDataDir.resolve({'LOCALAPPDATA': temp});
      if (FileSystemEntity.isLinkSync(temp) || FileSystemEntity.isLinkSync(scope.rootPath)) {
        throw StateError('字幕临时目录不可用');
      }
      final loader = SecureExternalSubtitleLoader(dataDir: scope);
      return (load: loader.load, cancel: loader.cancel, dispose: loader.dispose);
    };
    PlayerStartupCoordinator.workers[backend] = (
      unavailable: () => worker.unavailable,
      wait: worker.selectAfterLoss,
      cancel: worker.cancelRecovery,
      confirm: worker.confirm,
      ended: worker.ended,
      bind: worker.bindSurface,
    );
    return backend;
  };
  final owner = VelaPlayerController.createSleepRecovery(
    runtimeConfig,
    settingsStore: settings,
    scheduleStartupBatch: session == null ? null : Timer.new,
  );
  unawaited(appearance.load());
  unawaited(shortcuts.load());
  if (session != null) {
    unawaited(
      SingleInstanceIpc.tryStart(
        directory: Directory(VelaDataDir.current().rootPath),
        session: session,
        onLaunch: (payload) {
          owner.value.dispatchForwardedLaunch(payload);
          Timer.run(SingleInstanceIpc.activateMainWindow);
        },
      ),
    );
  }
  runApp(
    VelaDesktopRoot(
      owner: owner,
      startupArgs: args,
      shortcuts: shortcuts,
      appearance: appearance,
      cacheStore: cacheStore,
    ),
  );
}

class VelaDesktopRoot extends StatefulWidget {
  const VelaDesktopRoot({
    super.key,
    required this.owner,
    required this.startupArgs,
    this.shortcuts,
    this.appearance,
    this.probe = const StartupEnvironmentProbe(),
    this.cacheStore,
  });
  final SleepRecovery<VelaPlayerController> owner;
  final List<String> startupArgs;
  final ShortcutCoordinator? shortcuts;
  final AppearanceStore? appearance;
  final StartupEnvCacheStore? cacheStore;
  final StartupEnvironmentProbe probe;
  @override
  State<VelaDesktopRoot> createState() => _VelaDesktopRootState();
}

class _VelaDesktopRootState extends State<VelaDesktopRoot> {
  VelaTestBridge? _bridge;
  Future<void> _bridgeWork = Future.value();
  late List<String> _args;

  @override
  void initState() {
    super.initState();
    _args = widget.startupArgs;
    widget.owner.addListener(_replace);
    _attach();
  }

  void _replace() {
    _attach();
    setState(() => _args = const []);
  }

  void _attach() {
    final controller = widget.owner.value;
    bool current() => mounted && identical(controller, widget.owner.value);
    unawaited(prepareDesktopController(
      controller,
      current,
      appearance: widget.appearance,
      shortcuts: widget.shortcuts,
    ));
    if (kVelaTestBridgeEnabled) {
      _bridgeWork = _bridgeWork.then((_) async {
        await _bridge?.close();
        if (!current()) return;
        final next = VelaTestBridge(
          controller,
          appearanceStore: widget.appearance,
        );
        _bridge = next;
        await next.start();
      });
    }
  }

  @override
  void dispose() {
    widget.owner.removeListener(_replace);
    if (kVelaTestBridgeEnabled) {
      unawaited(_bridgeWork.then((_) => _bridge?.close()));
    }
    widget.owner.dispose();
    widget.shortcuts?.dispose();
    widget.appearance?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.owner.value;
    final backend = controller.playerBackend;
    final rpc = backend is IsolatedPlayerBackend ? backend.transport : null;
    final worker = rpc is PlaybackTransport ? rpc : null;
    return StartupGate(
      key: ValueKey(controller),
      workerLost: worker?.lost,
      admitPlayback: worker?.admit,
      retryPlayback: worker?.retry,
      abandonPlayback: worker == null ? null : () async {
        final close = controller.closeCurrentMedia();
        worker.abandon();
        await close;
      },
      controller: controller,
      cacheStore: widget.cacheStore,
      probe: widget.probe,
      theme: velaDesktopTheme(),
      readyBuilder: (_) => _DesktopMetadata(
        controller: controller,
        child: VelaDesktopApp(
          key: ValueKey(controller),
          controller: controller,
          startupArgs: _args,
          shortcutCoordinator: widget.shortcuts,
          appearanceStore: widget.appearance,
          recentThumbCache: controller.workspaceLibrary.thumbCache,
          disposeController: false,
        ),
      ),
    );
  }
}

/// Install the rollback hook synchronously. Only the continuation waits for
/// the shell's first frame, never runApp or the native startup probe.
Future<void> prepareDesktopController(
  VelaPlayerController controller,
  bool Function() current, {
  AppearanceStore? appearance,
  ShortcutCoordinator? shortcuts,
}) async {
  final settings = controller.settingsStore;
  final library = controller.library;
  library?.onSettingsRecovery = settings.reload;
  bool active() => current() && (library?.allowsProfileWrites ?? true);
  library?.onStoreRecovery = (sections) async {
    if (!active()) return;
    await Future.wait([
      if (appearance != null && sections.contains('appearance'))
        appearance.reload(current: active),
      if (shortcuts != null && sections.contains('shortcuts'))
        shortcuts.reload(current: active),
    ]);
  };
  final ready = settings.startupRecovery = library?.ready();
  // Gate edits only. Preload and the reads above must never wait on ready.
  final writable = ready?.then((_) => active());
  appearance?.startupRecovery = writable;
  shortcuts?.startupRecovery = writable;
  await ready;
  if (!current()) return;
  settings.startupRecovery = null;
  await settings.load();
  if (!current()) return;
  RecentThumbCache.alternatePostersEnabled =
      settings.runtimePreferences.alternatePosters;
  final lifecycle = controller.sidecarLifecycle;
  await Future.wait([
    controller.loadPlaybackUiSettings(),
    if (Platform.isWindows && settings.persistToDisk && library != null)
      LocalStartupService.syncAllowMultiInstanceMarker(
        settings.allowMultiInstance,
        directory: Directory(library.dataDir.rootPath),
      ),
    if (lifecycle is DanmuApiSidecarClient)
      lifecycle.applyOutboundProxy(settings.danmakuOutboundProxy),
  ]);
}

/// Owns only a display projection. Logical queues and explicit selections
/// remain under the shell's existing admission and source checks.
class _DesktopMetadata extends StatefulWidget {
  const _DesktopMetadata({required this.controller, required this.child});
  final VelaPlayerController controller;
  final Widget child;
  @override
  State<_DesktopMetadata> createState() => _DesktopMetadataState();
}

class _DesktopMetadataState extends State<_DesktopMetadata> {
  VelaPlayerController get player => widget.controller;
  final network = VelaNetworkSettingsStore.instance;
  late final fallback =
      player.streamPlaybackSession.streamSubjectClient?.offlineSource ??
      BangumiDataFallbackClient.shared;
  late final StreamSubscription<void> catalogChanges;
  WorkspaceShellCoordinator? workspace;
  WorkDetailViewModel? detail;
  OfflineSession? projection;
  OfflineIndex? index;
  Map<int, BangumiSubjectCandidate> subjects = const {};
  List<String> calendar = const [];
  MetadataPatch? supplement;
  String workId = '';
  String? _boundKey;
  bool offline = false;
  int revision = 0;

  @override
  void initState() {
    super.initState();
    _bind();
    player.addListener(_changed);
    player.queueListenable.addListener(_changed);
    network.bangumiChanges.addListener(_policy);
    BangumiDiscoveryCache.changes.addListener(_policy);
    catalogChanges = fallback.catalogChanges.listen((_) => _reloadCatalog());
    BangumiDiscoveryStore.onFeed = _feed;
    unawaited(_loadCatalog());
  }

  @override
  void dispose() {
    player.removeListener(_changed);
    player.queueListenable.removeListener(_changed);
    network.bangumiChanges.removeListener(_policy);
    BangumiDiscoveryCache.changes.removeListener(_policy);
    unawaited(catalogChanges.cancel());
    if (BangumiDiscoveryStore.onFeed == _feed) {
      BangumiDiscoveryStore.onFeed = null;
    }
    projection?.lostNetwork();
    super.dispose();
  }

  void _policy() {
    calendar = const [];
    supplement = null;
    _bind(force: true);
    _reloadCatalog();
  }

  void _reloadCatalog() {
    index = null;
    subjects = const {};
    player.streamPlaybackSession.sourceChapters.replaceCatalog(null);
    setState(() {});
    unawaited(_loadCatalog());
  }

  Future<void> _loadCatalog() async {
    final ticket = ++revision;
    final loading = network.loading;
    await network.ensureLoaded();
    if (!mounted || ticket != revision) return;
    if (!network.canRequestBangumi) _connection(false);
    if (loading) _bind(force: true);
    final snapshot = await fallback.offlineSnapshot();
    if (!mounted || ticket != revision) return;
    index = snapshot.catalog.index;
    subjects = snapshot.subjects;
    player.streamPlaybackSession.sourceChapters.replaceCatalog(
      snapshot.catalog,
    );
    setState(() {});
    try {
      final cached = await BangumiDiscoveryCache.instance.readCalendar(
        'calendar',
        policy: BangumiDiscoveryCache.sourcePolicyHash(),
      );
      if (!mounted || ticket != revision) return;
      if (cached != null && calendar.isEmpty) calendar = _titles(cached.value);
    } on FileSystemException {
      // A missing snapshot never blocks source search.
    }
    if (mounted && ticket == revision) setState(() {});
  }

  List<String> _titles(BangumiCalendarResult result) => [
    for (final day in result.days)
      for (final item in day.items)
        item.nameCn.isEmpty ? item.name : item.nameCn,
  ];

  void _feed(
    BangumiFetchStatus status,
    BangumiFetchIssue? issue,
    BangumiCalendarResult? value,
  ) {
    if (!mounted) return;
    if (status == BangumiFetchStatus.complete) {
      if (value != null) setState(() => calendar = _titles(value));
      _connection(true);
    } else if (issue == BangumiFetchIssue.offline ||
        issue == BangumiFetchIssue.timeout ||
        issue == BangumiFetchIssue.configuration ||
        issue == BangumiFetchIssue.httpError) {
      _connection(false);
    }
  }

  void _connection(bool online) {
    final session = player.offlineSession;
    offline = !online;
    if (!online) {
      session?.lostNetwork();
      setState(() {});
    } else if (session != null && session.phase == ConnectionPhase.offline) {
      unawaited(_refresh(session));
    }
  }

  Future<void> _refresh(OfflineSession session) async {
    final result = session.recover();
    setState(() {});
    final response = await result;
    if (!mounted ||
        session != player.offlineSession ||
        session.phase != ConnectionPhase.online) {
      return;
    }
    if (response.patch == null &&
        response.attempts.any(
          (a) =>
              a.failure != MetadataFailure.cancelled &&
              a.failure != MetadataFailure.miss,
        )) {
      _connection(false);
    } else {
      setState(() {});
    }
  }

  void _detail(WorkDetailViewModel model, bool visible) {
    if (!mounted || !visible && detail != model) return;
    detail = visible ? model : null;
    _changed();
  }

  void _changed() {
    _bind();
    setState(() {});
  }

  RecentWatchEntry? get recent => player.recentWatch.firstOrNull;

  String get _activeId {
    final series = player.streamPlaybackSession.currentIdentity?.series;
    if (player.mediaVisible && series != null) {
      return series.librarySeriesId ?? series.canonicalId;
    }
    return detail?.workId ?? recent?.seriesKey ?? recent?.episodeKey ?? '';
  }

  void _bind({bool force = false}) {
    final id = _activeId;
    final subject = detail == null ? recent?.bangumiSubjectId : null;
    final key = subject != null ? 'bangumi:$subject' : id;
    final changed = workId != id || key != _boundKey;
    if (changed) supplement = null;
    workId = id;
    final session = player.offlineSession;
    if (session != null && session != projection) {
      if (offline && session.phase == ConnectionPhase.online) {
        session.lostNetwork();
      }
      return;
    }
    if (session != null && !changed && !force) return;
    if (player.mediaVisible || player.busy) return;
    _boundKey = key;
    final client = player.streamPlaybackSession.streamSubjectClient;
    final chain =
        RegExp(r'^bangumi:[1-9]\d*$').hasMatch(key) && !network.loading
        ? client?.metadataChain()
        : null;
    final chapters = player.streamPlaybackSession.sourceChapters;
    chapters.bind(
      key: key,
      directory: () => player.queueListenable.value,
      workspaceOnly: true,
      snapshot: (_) => _snapshot(key),
      commit: (patch) => supplement = patch,
      metadataChain: chain,
      searchIndex: _search,
      calendar: () => calendar,
    );
    projection = player.offlineSession!;
    if (offline) projection!.lostNetwork();
    if (chain != null && projection!.missingMetadata) {
      unawaited(_lookup(projection!));
    }
  }

  // Cold lookup includes local caches and bangumi-data. Only a subsequent
  // successful feed request starts a remote-only recovery.
  Future<void> _lookup(OfflineSession session) async {
    final phase = session.phase;
    final result = await player.streamPlaybackSession.sourceChapters.lookup();
    if (!mounted ||
        result == null ||
        player.offlineSession != session ||
        phase != session.phase ||
        supplement != null) {
      return;
    }
    if (result.patch != null) supplement = result.patch;
    if (result.attempts.any(
          (a) =>
              (a.tier == MetadataSourceTier.bangumiPrimary ||
                  a.tier == MetadataSourceTier.bangumiNext) &&
              a.failure != null &&
              a.failure != MetadataFailure.cancelled,
        ) &&
        result.source != MetadataSourceTier.bangumiNext) {
      _connection(false);
    } else if (result.patch != null) {
      setState(() {});
    }
  }

  WatchSnapshot _snapshot(String key) {
    final entry = detail == null ? recent : null;
    final title = detail?.title ?? entry?.bangumiChineseTitle;
    final cover =
        detail?.subjectDetail?.coverUrl ??
        detail?.posterUrl ??
        entry?.bangumiCoverUrl;
    final patch = supplement?.key == key ? supplement : null;
    final cached = title == null && cover == null
        ? patch
        : MetadataPatch(
            key,
            title?.trim().isNotEmpty == true ? title! : patch?.title ?? '',
            cover: cover?.trim().isNotEmpty == true ? cover : patch?.cover,
            synopsis: detail?.subjectDetail?.summary.trim().isNotEmpty == true
                ? detail!.subjectDetail!.summary
                : patch?.synopsis,
          );
    return (
      progress:
          entry?.lastPosition ??
          Duration(milliseconds: detail?.resume.positionMs ?? 0),
      manualTitle: entry == null
          ? null
          : player.historyStore.getManualTitle(entry.episodeKey),
      cached: cached,
    );
  }

  Iterable<MediaItem> _search(String text) sync* {
    final cards = workspace?.libraryItems;
    if (cards != null) {
      for (final card in cards) {
        if (card.matchesQuery(text)) {
          yield MediaItem(
            id: card.canonicalId,
            providerId: 'library',
            kind: MediaSourceKind.privateCloud,
            displayTitle: card.title,
            locator: '',
          );
        }
      }
    }
    for (final match in index?.lookup(text) ?? const <OfflineSubject>[]) {
      final candidate = subjects[match.id];
      if (candidate != null) {
        yield MediaItem(
          id: match.id.toString(),
          providerId: 'bangumi-data',
          kind: MediaSourceKind.communityExtension,
          displayTitle: match.title,
          locator: '',
        );
      }
    }
  }

  String? _query;
  void _searchSources(String query) {
    final ws = workspace;
    if (ws == null || ws.controller != player || player.mediaVisible) return;
    setState(() => _query = query);
    ws.selectTab(WorkspaceTab.discovery);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _query = null;
    });
  }

  void _open(MediaItem item) {
    final rows = player.queueListenable.value.entries;
    final selected = rows.indexWhere((row) => identical(row.item, item));
    if (selected >= 0) {
      unawaited(player.playbackQueueCoordinator.playLocalQueueIndex(selected));
      return;
    }
    final ws = workspace;
    if (ws == null ||
        ws.controller != player ||
        player.offlineSession != projection) {
      return;
    }
    if (item.providerId == 'library' &&
        ws.libraryItems.any((card) => card.canonicalId == item.id)) {
      unawaited(ws.openSeriesDrawer(item.id));
    } else if (item.providerId == 'bangumi-data') {
      final subject = subjects[int.tryParse(item.id)];
      if (subject != null) ws.onOpenDiscoverySubject?.call(subject);
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = player.offlineSession ?? projection;
    if (session == null) return widget.child;
    return OfflineMetadataScope(
      workId: player.offlineSession == null ? '' : workId,
      session: session,
      onOpenItem: _open,
      onDetail: _detail,
      onSearchSources: _searchSources,
      takeQuery: () {
        final query = _query;
        _query = null;
        return query;
      },
      onSearchStart: (context) {
        workspace = context
            .findAncestorWidgetOfExactType<HomeLandingSlot>()
            ?.workspaceCoordinator;
      },
      child: widget.child,
    );
  }
}

/// Shared dark theme for the desktop shell and the boot gate screens.
ThemeData velaDesktopTheme([
  AppFontConfig font = AppFontConfig.defaults,
  VelaAccentPalette accent = VelaAccentPalette.sakuraPink,
]) {
  return ThemeData(
    brightness: Brightness.dark,
    scaffoldBackgroundColor: Colors.transparent,
    fontFamily: font.effectivePrimaryFamily,
    fontFamilyFallback: font.fallbackChain,
    colorScheme: ColorScheme.fromSeed(
      seedColor: Color(accent.primaryArgb),
      brightness: Brightness.dark,
    ),
    useMaterial3: true,
  );
}

/// Root Flutter widget for Vela Desktop (Stage 1 M3 Plan B shell).
class VelaDesktopApp extends StatefulWidget {
  const VelaDesktopApp({
    super.key,
    required this.controller,
    this.startupArgs = const <String>[],
    this.shortcutCoordinator,
    this.appearanceStore,
    this.recentThumbCache,
    this.disposeController = true,
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;
  final ShortcutCoordinator? shortcutCoordinator;
  final AppearanceStore? appearanceStore;
  final RecentThumbCache? recentThumbCache;
  final bool disposeController;

  @override
  State<VelaDesktopApp> createState() => _VelaDesktopAppState();
}

class _VelaDesktopAppState extends State<VelaDesktopApp> {
  ShortcutCoordinator? _ownedShortcuts;
  AppearanceStore? _ownedAppearance;

  ShortcutCoordinator get _shortcuts =>
      widget.shortcutCoordinator ?? (_ownedShortcuts ??= ShortcutCoordinator());
  AppearanceStore get _appearance =>
      widget.appearanceStore ?? (_ownedAppearance ??= AppearanceStore());

  @override
  void initState() {
    super.initState();
    unawaited(_shortcuts.load());
    unawaited(_appearance.load());
  }

  @override
  void didUpdateWidget(covariant VelaDesktopApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.shortcutCoordinator != widget.shortcutCoordinator) {
      unawaited(_shortcuts.load());
    }
    if (oldWidget.appearanceStore != widget.appearanceStore) {
      unawaited(_appearance.load());
    }
  }

  @override
  void dispose() {
    _ownedShortcuts?.dispose();
    _ownedAppearance?.dispose();
    if (widget.disposeController) {
      widget.controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<PlaybackPreferences>(
      valueListenable: widget.controller.playbackPreferencesNotifier,
      child: VelaShellPage(
        controller: widget.controller,
        startupArgs: widget.startupArgs,
        shortcutCoordinator: _shortcuts,
        appearanceStore: _appearance,
        recentThumbCache: widget.recentThumbCache,
      ),
      builder: (context, playback, shell) {
        return ValueListenableBuilder<AppearancePreferences>(
          valueListenable: _appearance.preferencesListenable,
          child: shell,
          builder: (context, appearance, shell) =>
              ValueListenableBuilder<AppRuntimePreferences>(
                valueListenable: widget.controller.runtimePreferencesListenable,
                child: shell,
                builder: (context, runtime, shell) => VelaAppearanceScope(
                  tokens: VelaVisualTokens.fromPreferences(
                    appearance,
                    runtimePreferences: runtime,
                  ),
                  child: MaterialApp(
                    title: 'Vela',
                    debugShowCheckedModeBanner: false,
                    theme: velaDesktopTheme(
                      playback.fontConfig,
                      appearance.accent,
                    ),
                    themeAnimationDuration: Duration.zero,
                    home: shell,
                  ),
                ),
              ),
        );
      },
    );
  }
}
