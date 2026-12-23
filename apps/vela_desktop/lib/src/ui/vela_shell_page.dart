import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart'
    show
        AppRuntimePreferences,
        AppearancePreferences,
        BangumiSubjectCandidate,
        CommandPaletteEntry,
        CommandPaletteEntryKind,
        DanmakuOutboundProxyConfig,
        DanmakuSourceStatusSnapshot,
        DisplayHdrState,
        DisplayHdrStateProvider,
        HoldCompareState,
        PlaybackStatus,
        SidecarLifecycleState,
        UpdatePhase,
        VelaVisualTokens,
        WorkspaceNavLayout;

import '../app/appearance_store.dart';
import '../app/shortcut_coordinator.dart';
import '../app/stream_session_binding.dart';
import '../media/stream_source_probe_pool.dart';
import 'workspace/work_source_probe_sheet.dart';
import '../app/vela_player_controller.dart';
import '../config/vela_profile_backup_service.dart';
import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/bangumi_search_client.dart';
import '../media/webview_media_sniffer.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/libmpv_thumbnail_worker.dart';
import '../playback/thumbnail_preview_service.dart';
import '../playback/win32_ime_guard.dart';
import '../startup/startup_timing.dart';
import '../storage/sqlite_library_repository.dart';
import 'appearance_tokens_ext.dart';
import 'cinema_curtain_transition.dart';
import 'command_palette_overlay.dart';
import 'control_center/control_center.dart';
import 'custom_title_bar.dart';
import 'danmaku_canvas_overlay.dart';
import 'danmaku_search_dialog.dart';
import 'danmaku_source_status_widgets.dart';
import 'home_landing_slot.dart';
import 'home_shelf_cover_coordinator.dart';
import 'episode_queue_drawer.dart';
import 'media_stats_overlay.dart';
import 'playback_end_overlay.dart';
import 'playback_loading_overlay.dart';
import 'playback_osd_overlay.dart';
import 'shell/shell_command_palette_helper.dart';
import 'shell/shell_cursor_controller.dart';
import 'shell/shell_shortcut_dispatcher.dart';
import 'shell/shell_stage_badges.dart';
import 'shell/workspace_shell_coordinator.dart';
import 'vela_startup_splash.dart';
import 'update_notice.dart';
import 'vela_toast.dart';
import 'workspace/stream_local_binding.dart';
import 'workspace/stream_workspace.dart';
import 'workspace/workspace.dart';

/// Main Stage 1 desktop player shell hosting the Plan B transparent stage,
/// opaque `#0D0D0D` empty home, 120Hz+ danmaku canvas, frosted OSD, and the
/// centered split "Vela 控制中心" overlay (M5a) that replaced the old
/// right-hand settings/diagnostics drawers.
class VelaShellPage extends StatefulWidget {
  const VelaShellPage({
    super.key,
    required this.controller,
    this.startupArgs = const <String>[],
    this.imeGuard,
    this.cursorController,
    this.thumbnailService,
    this.recentThumbCache,
    this.shortcutCoordinator,
    this.appearanceStore,
    this.profileBackupService,
    this.profileExportPicker,
    this.profileImportPicker,
    this.localDirectoryPicker,
    this.streamStoreFactory,
    this.streamRuleJsonPicker,
    this.onlineDiscoveryHeroLoader,
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;
  final PlatformImeGuard? imeGuard;
  final ShellCursorController? cursorController;
  final ThumbnailPreviewService? thumbnailService;
  final RecentThumbCache? recentThumbCache;
  final ShortcutCoordinator? shortcutCoordinator;
  final AppearanceStore? appearanceStore;

  /// `.vela-profile` transfer service and picker seams. The pickers return a
  /// target/source path and let headless integration tests drive the import
  /// without a native file dialog.
  final VelaProfileBackupService? profileBackupService;
  final Future<String?> Function()? profileExportPicker;
  final Future<String?> Function()? profileImportPicker;
  final Future<String?> Function()? localDirectoryPicker;
  final BangumiDiscoveryStore Function()? streamStoreFactory;
  final Future<List<String>?> Function()? streamRuleJsonPicker;
  final Future<List<BangumiSubjectCandidate>> Function()?
      onlineDiscoveryHeroLoader;

  @override
  State<VelaShellPage> createState() => _VelaShellPageState();
}

class _VelaShellPageState extends State<VelaShellPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final GlobalKey _stageKey = GlobalKey();
  final GlobalKey _homeBrandMarkKey = GlobalKey();
  final GlobalKey _topBrandKey = GlobalKey();
  bool _discoveryTabMounted = false;
  WorkspaceTab? _detailReturnTab;
  final StreamWorkspaceController _discoveryStreamController =
      StreamWorkspaceController();
  final WebViewPrewarmScheduler _webViewPrewarm = WebViewPrewarmScheduler();
  final ValueNotifier<int> _streamWorkspaceRefresh = ValueNotifier<int>(0);
  final FocusNode _shellFocusNode = FocusNode();
  final FocusNode _danmakuFocusNode = FocusNode();

  final ValueNotifier<double> _uiFps = ValueNotifier<double>(0.0);
  final ValueNotifier<int> _frameClock = ValueNotifier<int>(0);
  final ValueNotifier<bool> _curtainSuppressesLoading = ValueNotifier<bool>(false);
  late final ValueNotifier<bool> _mediaVisibleNotifier =
      ValueNotifier<bool>(widget.controller.mediaVisible);
  final DanmakuInlineSelectionController _inlineSelectionController =
      DanmakuInlineSelectionController();
  final ValueNotifier<bool> _altModifierPressed = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isPausedNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _inlineInteractionSuppressed =
      ValueNotifier<bool>(false);
  final ValueNotifier<DisplayHdrState> _displayHdrState =
      ValueNotifier<DisplayHdrState>(DisplayHdrState.unknown);
  StreamSubscription<DisplayHdrState>? _displayHdrSubscription;
  bool _lastShellDanmakuVisible = true;
  String? _lastShellMediaLocator;
  int _lastShellGeneration = 0;
  bool _osdSubtitleOcclusionVisible = false;
  int _osdSubtitleOcclusionHeight = 0;
  bool? _lastSentOsdOcclusionVisible;
  int? _lastSentOsdOcclusionHeight;
  int? _lastSentOsdOcclusionGeneration;
  String? _lastSentOsdOcclusionLocator;

  /// i/T media stats panel lifecycle. Deliberately a standalone
  /// [ValueNotifier]: toggling the panel only writes `.value` and must never
  /// call `setState` (the whole stage tree lives inside
  /// `ListenableBuilder(controller)` and the danmaku painter must survive).
  final ValueNotifier<MediaStatsOverlayMode> _statsOverlayMode =
      ValueNotifier<MediaStatsOverlayMode>(MediaStatsOverlayMode.hidden);
  final GlobalKey<MediaStatsOverlayState> _statsOverlayKey =
      GlobalKey<MediaStatsOverlayState>();

  late final Ticker _ticker;
  ShortcutCoordinator? _ownedShortcuts;
  AppearanceStore? _ownedAppearance;

  ShortcutCoordinator get _shortcuts =>
      widget.shortcutCoordinator ?? (_ownedShortcuts ??= ShortcutCoordinator());
  AppearanceStore get _appearance =>
      widget.appearanceStore ?? (_ownedAppearance ??= AppearanceStore());

  Duration _lastTick = Duration.zero;
  double _fpsWindow = 0.0;
  int _fpsFrames = 0;

  Timer? _osdHideTimer;
  final _osdVisible = ValueNotifier<bool>(true);
  int? _skipSuggestionChapterIndex;
  bool _osdInteractionLocked = false;
  bool _shellRouteCovered = false;

  int _osdEpoch = 0;

  bool get _effectiveAutoHideLocked =>
      widget.controller.mediaVisible &&
      (_osdInteractionLocked ||
          _queueDrawerOpen ||
          _searchDialogOpen ||
          _controlCenterOpen ||
          _commandPaletteOpen ||
          _shellRouteCovered);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final covered = ModalRoute.isCurrentOf(context) == false;
    if (covered == _shellRouteCovered) return;
    _shellRouteCovered = covered;
    _osdHideTimer?.cancel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.controller.mediaVisible) _bumpOsdVisibility();
    });
  }

  /// Mirrors the OSD overlay's popover state so shell-level Escape routing,
  /// title-bar clicks and drawer opening can dismiss it. Deliberately a plain
  /// handshake without listeners: a popover open/close must never rebuild the
  /// shell stage tree or the danmaku painter.
  final OsdPopoverController _osdPopover = OsdPopoverController();
  bool _lastMediaVisible = false;
  bool _lastIsPlaying = false;
  bool _lastIsPip = false;
  int _handledSearchPromptVersion = 0;
  int _handledGeometryRevision = 0;
  bool _searchDialogOpen = false;
  bool _queueDrawerOpen = false;
  bool _controlCenterOpen = false;
  bool _previewUpdate = false;
  bool _commandPaletteOpen = false;
  ControlCenterSection _controlCenterSection = ControlCenterSection.playback;
  bool _showControlCenterDiagnostics = false;

  String? _autoAdvancedCompletionKey;
  String? _advancingKey;
  Rect? _lastScheduledRect;
  double? _lastScheduledDpr;
  bool? _lastScheduledVisible;

  late final WorkspaceShellCoordinator _workspaceCoordinator =
      WorkspaceShellCoordinator(
        controller: widget.controller,
        appearanceStore: _appearance,
        localDirectoryPicker: widget.localDirectoryPicker,
        onlineDiscoveryHeroLoader: widget.onlineDiscoveryHeroLoader,
      );

  late final ShellShortcutDispatcher _shortcutDispatcher =
      ShellShortcutDispatcher(
        readController: () => widget.controller,
        readShortcuts: () => _shortcuts,
        isTextInputFocused: _isTextInputFocused,
        isDanmakuFocused: () => _danmakuFocusNode.hasFocus,
        isCommandPaletteOpen: () => _commandPaletteOpen,
        isControlCenterOpen: () => _controlCenterOpen,
        isSeriesDrawerOpen: () =>
            !widget.controller.mediaVisible &&
            _workspaceCoordinator.isDrawerOpen,
        isQueueDrawerOpen: () => _queueDrawerOpen,
        isSearchDialogOpen: () => _searchDialogOpen,
        isOsdPopoverOpen: () => _osdPopover.isOpen,
        isInlineDanmakuSelectionOpen: () =>
            _inlineSelectionController.hasSelection,
        onCloseInlineDanmakuSelection: _closeInlineDanmakuSelection,
        statsOverlayMode: _statsOverlayMode,
        statsOverlayKey: _statsOverlayKey,
        onCloseCommandPalette: _closeCommandPalette,
        onToggleCommandPalette: _toggleCommandPalette,
        onCloseControlCenter: _closeControlCenter,
        onCloseSeriesDrawer: _closeSeriesDrawer,
        onEscapeStreamWorkspace: () =>
            !widget.controller.mediaVisible &&
            _workspaceCoordinator.activeTab == WorkspaceTab.discovery &&
            _discoveryStreamController.handleEscape(),
        onToggleDiagnosticsCenter: _toggleDiagnosticsCenter,
        onCloseOsdPopover: _osdPopover.close,
        onCloseEpisodeQueue: _closeEpisodeQueue,
        onDismissTextInput: _dismissTextInput,
        onHideTextInputInControlCenter: () {
          FocusManager.instance.primaryFocus?.unfocus();
          unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
          _imeGuard.setImeEnabled(false);
        },
        onBumpOsdVisibility: _bumpOsdVisibility,
        onSpeedBoostChanged: () {
          if (mounted) setState(() {});
        },
      );

  late PlatformImeGuard _imeGuard;
  bool _ownsImeGuard = false;
  late ShellCursorController _cursorController;
  bool _ownsCursorController = false;
  bool _pointerInsideStage = false;
  late ThumbnailPreviewService _thumbnailService;
  bool _ownsThumbnailService = false;
  String? _lastSyncedThumbLocator;
  Duration _lastSyncedThumbDuration = Duration.zero;
  Future<void>? _thumbnailSourceChange;
  Future<void> Function()? _thumbnailBeforeShutdown;
  Timer? _prewarmTimer;
  String? _prewarmedThumbLocator;
  bool _thumbnailExiting = false;
  late final AppLifecycleListener _thumbnailLifecycle;
  late bool _splashDone = widget.startupArgs.isNotEmpty ||
      widget.controller.openingMediaNotifier.value.isOpening ||
      widget.controller.mediaVisible ||
      widget.controller.runtimePreferencesListenable.value
          .effectiveSkipStartupSplash;
  bool _startupSetupCompleted = false;
  bool _yieldedToOpening = false;
  late final Future<void> _startupSetup;
  late final _thumbnailLibmpvPath =
      widget.controller.runtimeConfig.resolveLibmpvPath();
  late final _homeCovers = HomeShelfCoverCoordinator(
    readController: () => widget.controller,
    readCache: () => widget.recentThumbCache ?? RecentThumbCache(),
    readLibmpvPath: () => _thumbnailLibmpvPath,
    readContext: () => context,
    isMounted: () => mounted,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_shortcuts.load());
    unawaited(_appearance.load());
    _workspaceCoordinator.attach();
    _initImeGuard();
    _initCursorController();
    _initThumbnailService();
    _thumbnailLifecycle = AppLifecycleListener(
      onExitRequested: _onThumbnailExitRequested,
      onDetach: () => unawaited(_onThumbnailExitRequested()),
    );
    _listenForThumbnailChanges(widget.controller);
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_syncImeWithFocus);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _attachDisplayHdrStream(widget.controller);
    _ticker = createTicker(_onTick);
    _statsOverlayMode.addListener(_syncFrameTicker);
    _syncFrameTicker();
    _lastIsPip = widget.controller.windowState.isPip;
    _lastShellDanmakuVisible = widget.controller.danmakuVisible;
    _lastShellMediaLocator = widget.controller.currentItem?.locator;
    _lastShellGeneration = widget.controller.qaPlaybackGeneration;
    _isPausedNotifier.value = !widget.controller.playbackState.isPlaying;
    widget.controller.addListener(_onControllerChanged);
    _bindNavigation(widget.controller);
    widget.controller.displayInfoListenable
        .addListener(_homeCovers.persistRecentTitle);
    widget.controller.skipSuggestionListenable
        .addListener(_onSkipSuggestionChanged);
    unawaited(widget.controller.loadPlaybackUiSettings());
    _startupSetup = widget.controller.initialize(
      startupArgs: widget.startupArgs,
      dismissEmptyStartup: _dismissStartupSplash,
    );
    unawaited(_startupSetup.then((_) {
      _startupSetupCompleted = true;
      if (mounted && _splashDone) {
        StartupTimingRecorder.instance.markHomePostersReady();
        unawaited(_homeCovers.backfillHomeCovers());
      }
    }));
    _syncThumbnailMediaSource();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      StartupTimingRecorder.instance.markAppFirstFrame();
      if (_splashDone) {
        StartupTimingRecorder.instance.markSplashFinished();
      }
      if (!mounted) return;
      _syncImeWithFocus();
      _workspaceCoordinator.scheduleInitialSync();
      if (widget.controller.webViewPrewarmAllowed &&
          Platform.isWindows &&
          !Platform.environment.containsKey('FLUTTER_TEST')) {
        _webViewPrewarm.schedule(widget.controller.prewarmWebView);
      }
      if (_splashDone) unawaited(_warnIfStorageIsTemporary());
      unawaited(widget.controller.danmakuBlockRuleStore.load());
      if (_splashDone && widget.startupArgs.isEmpty) {
        unawaited(_warmUpAfterSkippedSplash());
      }
    });
  }

  Future<void> _warnIfStorageIsTemporary() async {
    final controller = widget.controller;
    final library = controller.library;
    if (library == null) return;
    await library.ready();
    if (!mounted || widget.controller != controller ||
        !library.takeTemporaryStorageWarning()) {
      return;
    }
    controller.pushToast(
      '片库暂时不可用，本次使用临时存储',
      subtitle: '退出后，新的观看进度和弹幕绑定可能会丢失。',
      kind: VelaToastKind.warning,
      duration: const Duration(seconds: 8),
    );
  }

  Future<void> _warmUpAfterSkippedSplash() async {
    if (!WidgetsBinding.instance.hasScheduledFrame) {
      WidgetsBinding.instance.scheduleFrame();
    }
    try {
      await WidgetsBinding.instance.endOfFrame;
    } catch (_) {
      // Ignore scheduler teardown when unmounted mid-test.
    }
    if (!mounted) return;
    await widget.controller.ensureBackendWarmedUp();
  }

  bool _dismissStartupSplash() {
    if (!mounted || _splashDone) return false;
    StartupTimingRecorder.instance.markSplashFinished();
    if (_startupSetupCompleted) {
      StartupTimingRecorder.instance.markHomePostersReady();
    }
    _yieldedToOpening = widget.controller.openingMediaNotifier.value.isOpening;
    setState(() => _splashDone = true);
    unawaited(_warnIfStorageIsTemporary());
    return true;
  }

  Future<void> _finishStartupSplash() async {
    if (!_dismissStartupSplash()) return;
    // Let the destination paint before libmpv can do synchronous native work.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    unawaited(_homeCovers.backfillHomeCovers());
    await widget.controller.ensureBackendWarmedUp();
  }

  void _initImeGuard() {
    if (widget.imeGuard != null) {
      _imeGuard = widget.imeGuard!;
      _ownsImeGuard = false;
    } else {
      final useWin32 = !kIsWeb &&
          Platform.isWindows &&
          !Platform.environment.containsKey('FLUTTER_TEST');
      _imeGuard = useWin32 ? Win32ImeGuard() : const NoopImeGuard();
      _ownsImeGuard = true;
    }
  }

  void _initCursorController() {
    if (widget.cursorController != null) {
      _cursorController = widget.cursorController!;
      _ownsCursorController = false;
    } else {
      _cursorController = ShellCursorController();
      _ownsCursorController = true;
    }
  }

  void _initThumbnailService() {
    if (widget.thumbnailService != null) {
      _thumbnailService = widget.thumbnailService!;
      _ownsThumbnailService = false;
    } else {
      _thumbnailService = DefaultThumbnailPreviewService(
        decoder: LibmpvThumbnailFrameDecoder(
          libmpvPath: _thumbnailLibmpvPath,
        ),
      );
      _ownsThumbnailService = true;
    }
  }

  @override
  void didUpdateWidget(covariant VelaShellPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.shortcutCoordinator != widget.shortcutCoordinator) {
      unawaited(_shortcuts.load());
    }
    if (oldWidget.appearanceStore != widget.appearanceStore) {
      unawaited(_appearance.load());
    }
    if (oldWidget.imeGuard != widget.imeGuard) {
      if (_ownsImeGuard) {
        _imeGuard.dispose();
      }
      _initImeGuard();
      _syncImeWithFocus();
    }
    if (oldWidget.cursorController != widget.cursorController) {
      if (_ownsCursorController) {
        _cursorController.dispose();
      }
      _initCursorController();
      _syncPlaybackCursor();
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.appearanceStore != widget.appearanceStore) {
      _workspaceCoordinator.rebind(
        controller: widget.controller,
        appearanceStore: _appearance,
      );
    }
    if (oldWidget.controller != widget.controller) {
      final previous = oldWidget.controller;
      final current = widget.controller;
      _attachDisplayHdrStream(current);
      _clearInlineSelection();
      _lastShellDanmakuVisible = current.danmakuVisible;
      _lastShellMediaLocator = current.currentItem?.locator;
      _lastShellGeneration = current.qaPlaybackGeneration;
      _osdInteractionLocked = false;
      _osdHideTimer?.cancel();
      final epoch = ++_osdEpoch;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && epoch == _osdEpoch && current.mediaVisible) {
          _bumpOsdVisibility();
        }
      });
      _isPausedNotifier.value = !current.playbackState.isPlaying;
      _prewarmTimer?.cancel();
      _prewarmedThumbLocator = null;
      previous.observeTelemetry(false);
      previous.removeListener(_onControllerChanged);
      previous.playbackQueueCoordinator.onLogicalNavigation = null;
      _bindNavigation(current);
      _advancingKey = null;
      previous.displayInfoListenable.removeListener(_homeCovers.persistRecentTitle);
      previous.skipSuggestionListenable.removeListener(_onSkipSuggestionChanged);
      _unlistenForThumbnailChanges(previous);
      _homeCovers.onControllerChanged();
      current.addListener(_onControllerChanged);
      current.displayInfoListenable.addListener(_homeCovers.persistRecentTitle);
      current.skipSuggestionListenable.addListener(_onSkipSuggestionChanged);
      _listenForThumbnailChanges(current);
      _handledSearchPromptVersion = current.danmakuSearchPromptVersion;
      _autoAdvancedCompletionKey = null;
      _lastIsPip = current.windowState.isPip;
      _mediaVisibleNotifier.value = current.mediaVisible;
    }
    if (oldWidget.thumbnailService != widget.thumbnailService) {
      _releaseThumbnailService();
      _initThumbnailService();
      _lastSyncedThumbLocator = null;
      _lastSyncedThumbDuration = Duration.zero;
      _thumbnailSourceChange = null;
      _prewarmedThumbLocator = null;
    }
    if (oldWidget.controller != widget.controller) {
      _onControllerChanged();
      _onSkipSuggestionChanged();
    } else {
      _syncThumbnailMediaSource();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _clearAltModifierAndSelection();
    }
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      _shortcutDispatcher.cancelHeldShortcuts();
    }
    if (state == AppLifecycleState.resumed && mounted) {
      final textFocused = _isTextInputFocused();
      final guard = _imeGuard;
      if (guard is Win32ImeGuard) {
        guard.setImeEnabled(textFocused, force: true);
      } else {
        guard.setImeEnabled(textFocused);
      }
      _syncPlaybackCursor(forceRefresh: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(_syncImeWithFocus);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _displayHdrSubscription?.cancel();
    _displayHdrSubscription = null;
    unawaited(
      widget.controller.setOsdSubtitleOcclusion(
        visible: false,
        occludedHeightPx: 0,
      ),
    );
    _inlineSelectionController.dispose();
    _altModifierPressed.dispose();
    _isPausedNotifier.dispose();
    _inlineInteractionSuppressed.dispose();
    _displayHdrState.dispose();
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.playbackQueueCoordinator.onLogicalNavigation = null;
    widget.controller.displayInfoListenable
        .removeListener(_homeCovers.persistRecentTitle);
    widget.controller.skipSuggestionListenable
        .removeListener(_onSkipSuggestionChanged);
    widget.controller.cancelHoldCompare();
    _webViewPrewarm.cancel();
    _osdHideTimer?.cancel();
    _osdVisible.dispose();
    _homeCovers.dispose();
    _workspaceCoordinator.dispose();
    _shortcutDispatcher.dispose();
    _statsOverlayMode.removeListener(_syncFrameTicker);
    widget.controller.observeTelemetry(false);
    _ticker.dispose();
    _uiFps.dispose();
    _frameClock.dispose();
    _curtainSuppressesLoading.dispose();
    _mediaVisibleNotifier.dispose();
    _streamWorkspaceRefresh.dispose();
    _statsOverlayMode.dispose();
    _shellFocusNode.dispose();
    _danmakuFocusNode.dispose();
    _ownedShortcuts?.dispose();
    _ownedAppearance?.dispose();
    if (_ownsImeGuard) {
      _imeGuard.dispose();
    }
    if (_ownsCursorController) {
      _cursorController.dispose();
    }
    _thumbnailLifecycle.dispose();
    _unlistenForThumbnailChanges(widget.controller);
    _releaseThumbnailService();
    super.dispose();
  }

  bool _handleHardwareKey(KeyEvent event) {
    _syncAltModifierState();
    return false;
  }

  bool _isAltGrPressed() {
    final keyboard = HardwareKeyboard.instance;
    return keyboard.isControlPressed &&
        keyboard.isLogicalKeyPressed(LogicalKeyboardKey.altRight) &&
        !keyboard.isLogicalKeyPressed(LogicalKeyboardKey.altLeft);
  }

  bool _effectiveAltPressed() {
    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) return false;
    if (_controlCenterOpen ||
        _commandPaletteOpen ||
        _searchDialogOpen ||
        _queueDrawerOpen) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    if (!keyboard.isAltPressed) return false;
    return !_isAltGrPressed();
  }

  void _syncAltModifierState() {
    final next = _effectiveAltPressed();
    if (_altModifierPressed.value != next) {
      _altModifierPressed.value = next;
    }
    final paused = !widget.controller.playbackState.isPlaying;
    final suppress =
        (!paused && _isAltGrPressed()) ||
        _isTextInputFocused() ||
        _danmakuFocusNode.hasFocus;
    if (_inlineInteractionSuppressed.value != suppress) {
      _inlineInteractionSuppressed.value = suppress;
    }
  }

  void _clearInlineSelection() {
    _inlineSelectionController.clearSelection();
  }

  void _clearAltModifierAndSelection() {
    if (_altModifierPressed.value) _altModifierPressed.value = false;
    _clearInlineSelection();
  }

  void _closeInlineDanmakuSelection() {
    _clearInlineSelection();
  }

  void _handleInlineBlockKeyword(String text) {
    unawaited(
      widget.controller.danmakuSessionCoordinator.blockDanmakuKeyword(text),
    );
  }

  void _handleInlineBlockSimilar(String text) {
    unawaited(
      widget.controller.danmakuSessionCoordinator.blockDanmakuSimilar(text),
    );
  }

  void _handleInlineCopyText(String text) {
    _clearInlineSelection();
  }

  void _attachDisplayHdrStream(VelaPlayerController controller) {
    _displayHdrSubscription?.cancel();
    _displayHdrSubscription = null;
    final backend = controller.playerBackend;
    if (backend is! DisplayHdrStateProvider) {
      _displayHdrState.value = DisplayHdrState.unknown;
      return;
    }
    _displayHdrState.value = backend.displayHdrState;
    _displayHdrSubscription = backend.displayHdrStateStream.listen(
      (state) {
        if (mounted && _displayHdrState.value != state) {
          _displayHdrState.value = state;
        }
      },
      onError: (Object _) {},
    );
  }

  void _handleOsdOcclusionChanged(bool visible, int occludedHeightPx) {
    _osdSubtitleOcclusionVisible = visible;
    _osdSubtitleOcclusionHeight = visible ? occludedHeightPx : 0;
    _syncOsdSubtitleOcclusion();
  }

  void _syncOsdSubtitleOcclusion() {
    final ctrl = widget.controller;
    final visible =
        _osdSubtitleOcclusionVisible &&
        ctrl.mediaVisible &&
        !_controlCenterOpen &&
        !_commandPaletteOpen &&
        !_searchDialogOpen &&
        !_queueDrawerOpen;
    final height = visible ? _osdSubtitleOcclusionHeight : 0;
    final generation = ctrl.qaPlaybackGeneration;
    final locator = ctrl.currentItem?.locator;
    if (_lastSentOsdOcclusionVisible == visible &&
        _lastSentOsdOcclusionHeight == height &&
        _lastSentOsdOcclusionGeneration == generation &&
        _lastSentOsdOcclusionLocator == locator) {
      return;
    }
    _lastSentOsdOcclusionVisible = visible;
    _lastSentOsdOcclusionHeight = height;
    _lastSentOsdOcclusionGeneration = generation;
    _lastSentOsdOcclusionLocator = locator;
    unawaited(
      ctrl.setOsdSubtitleOcclusion(
        visible: visible,
        occludedHeightPx: height,
      ),
    );
  }

  DanmuApiSidecarClient? get _danmakuSidecarClient {
    final lifecycle = widget.controller.danmakuSessionCoordinator.sidecarLifecycle;
    return lifecycle is DanmuApiSidecarClient ? lifecycle : null;
  }

  Future<List<DanmakuSourceStatusSnapshot>>
  _loadDanmakuSourceStatuses() async {
    final client = _danmakuSidecarClient;
    if (client != null) return client.fetchSourceHealthSnapshots();
    return danmakuStatusSnapshotsFromSources(widget.controller.danmakuSources);
  }

  Future<void> _setDanmakuSourceEnabled(String sourceKey, bool enabled) async {
    await widget.controller.danmakuSessionCoordinator.toggleSourceEnabled(
      sourceKey,
      enabled,
    );
    final client = _danmakuSidecarClient;
    if (client != null && !sourceKey.startsWith('endpoint:')) {
      await client.setManagedSourceEnabled(sourceKey, enabled);
    }
  }

  Future<DanmakuSourceResetOutcome> _resetDanmakuBreakers() async {
    final client = _danmakuSidecarClient;
    if (client == null) {
      return const DanmakuSourceResetOutcome(
        clientReset: false,
        message: '弹幕服务暂时不可用，无法重置来源状态',
      );
    }
    final report = await client.resetBreakersAndReadBack();
    return DanmakuSourceResetOutcome(
      clientReset: report.clientReset,
      serverReset: report.serverReset,
      externalUntouched: report.externalUntouched,
      statuses: report.statuses,
      message: report.externalUntouched
          ? '当前使用外置弹幕服务：服务端状态不可控，已仅重置本机记录'
          : report.warningCode == 'restarted_legacy_sidecar'
          ? '已重置本机记录并重新连接内置弹幕服务'
          : null,
    );
  }

  Future<void> _applyDanmakuOutboundProxy(
    DanmakuOutboundProxyConfig config,
  ) async {
    final validation = config.validate();
    if (!validation.isValid) {
      throw ArgumentError(validation.errorCode ?? 'invalid_proxy');
    }
    final client = _danmakuSidecarClient;
    if (client != null) {
      final result = await client.applyOutboundProxy(config);
      const rejectedCodes = <String>{
        'empty_proxy_url',
        'invalid_characters',
        'query_or_fragment_forbidden',
        'invalid_proxy_url',
        'unsupported_scheme',
        'path_forbidden',
        'userinfo_forbidden',
        'proxy_credentials_forbidden',
        'embedded_credentials_forbidden',
        'invalid_port',
        'missing_port',
        'disposed',
      };
      if (!result.applied &&
          result.warningCode != null &&
          rejectedCodes.contains(result.warningCode)) {
        throw StateError(result.warningCode!);
      }
    }
    await widget.controller.settingsStore.setDanmakuOutboundProxy(config);
    if (mounted) setState(() {});
  }

  void _bindNavigation(VelaPlayerController controller) {
    controller.playbackQueueCoordinator.onLogicalNavigation =
        controller.danmakuSessionCoordinator.cancelLoad;
  }

  Future<void> _advanceCompleted(VelaPlayerController controller, String key) async {
    _advancingKey = key;
    try {
      await controller.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    } finally {
      if (mounted && widget.controller == controller && _advancingKey == key) {
        setState(() {
          _advancingKey = null;
          _autoAdvancedCompletionKey = key;
        });
        _syncPlaybackCursor();
      }
    }
  }

  void _onControllerChanged() {
    final mediaVisible = widget.controller.mediaVisible;
    _mediaVisibleNotifier.value = mediaVisible;
    final isPlaying = widget.controller.playbackState.isPlaying;
    _isPausedNotifier.value = !isPlaying;
    _syncAltModifierState();
    if (_lastShellDanmakuVisible != widget.controller.danmakuVisible) {
      _lastShellDanmakuVisible = widget.controller.danmakuVisible;
      if (!_lastShellDanmakuVisible) _clearInlineSelection();
    }
    final locator = widget.controller.currentItem?.locator;
    final changedMedia = _lastShellMediaLocator != locator ||
        _lastShellGeneration != widget.controller.qaPlaybackGeneration;
    if (_lastShellMediaLocator != locator) {
      _lastShellMediaLocator = locator;
      _clearInlineSelection();
    }
    final generation = widget.controller.qaPlaybackGeneration;
    if (_lastShellGeneration != generation) {
      _lastShellGeneration = generation;
      _clearInlineSelection();
    }
    if (!mediaVisible) _clearInlineSelection();
    _syncOsdSubtitleOcclusion();
    _homeCovers.syncRecentCover(wasMediaVisible: _lastMediaVisible);
    _homeCovers.persistRecentTitle();
    if (mediaVisible) {
      _workspaceCoordinator.closeDrawer();
    }
    if (!mediaVisible &&
        _statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      _statsOverlayMode.value = MediaStatsOverlayMode.hidden;
    }
    _syncFrameTicker();
    if (changedMedia || mediaVisible != _lastMediaVisible) {
      _osdHideTimer?.cancel();
      _osdInteractionLocked = false;
      final epoch = ++_osdEpoch;
      if (mediaVisible) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && epoch == _osdEpoch) _bumpOsdVisibility();
        });
      }
    }
    final visibilityChanged = mediaVisible != _lastMediaVisible;
    if (visibilityChanged && !mediaVisible) {
      _workspaceCoordinator.resumeHomeMedia();
      unawaited(_workspaceCoordinator.refresh());
      if (_discoveryTabMounted) {
        _streamWorkspaceRefresh.value++;
      }
    }
    if (mediaVisible != _lastMediaVisible || isPlaying != _lastIsPlaying) {
      _lastMediaVisible = mediaVisible;
      _lastIsPlaying = isPlaying;
      if (visibilityChanged) {
        if (!mediaVisible) {
          _shortcutDispatcher.cancelHeldShortcuts();
          if (_splashDone) unawaited(_homeCovers.backfillHomeCovers());
        }
      }
      if (mediaVisible && isPlaying) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bumpOsdVisibility();
        });
      }
    }

    if (mediaVisible || !widget.controller.openingMediaNotifier.value.isOpening) {
      _yieldedToOpening = false;
    }
    if (!mediaVisible && !_osdVisible.value) {
      _osdHideTimer?.cancel();
      _osdVisible.value = true;
    }
    if (!mediaVisible && _queueDrawerOpen) {
      _queueDrawerOpen = false;
    }
    if (!mediaVisible) {
      _pointerInsideStage = false;
    }

    final isPip = widget.controller.windowState.isPip;
    final enteredPip = isPip && !_lastIsPip;
    _lastIsPip = isPip;
    if (enteredPip) {
      // Entering PiP (Win32 SetWindowPos teleport) can bypass MouseRegion.onExit
      // and unmounts the danmaku send capsule. Dismiss popovers/focus/locks and
      // restart the 3s auto-hide timer so OSD and title bar hide synchronously.
      _osdPopover.close();
      if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
        _dismissTextInput();
      }

      if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bumpOsdVisibility();
        });
      } else {
        _bumpOsdVisibility();
      }
    }

    _syncPlaybackCursor();

    final playbackStatus = widget.controller.playbackState.status;
    if (playbackStatus == PlaybackStatus.completed &&
        widget.controller.autoNextEnabled &&
        widget.controller.playbackEndState?.canAutoAdvance == true) {
      final completionKey = '$generation:${widget.controller.playbackState.currentUri}';
      if (_autoAdvancedCompletionKey != completionKey && _advancingKey != completionKey) {
        unawaited(_advanceCompleted(widget.controller, completionKey));
      }
    } else if (playbackStatus != PlaybackStatus.completed || !widget.controller.autoNextEnabled) {
      _autoAdvancedCompletionKey = null;
      _advancingKey = null;
    }

    final promptVersion = widget.controller.danmakuSearchPromptVersion;
    if (promptVersion != _handledSearchPromptVersion) {
      _handledSearchPromptVersion = promptVersion;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_openDanmakuSearchDialog());
        }
      });
    }

    final geometryRevision = widget.controller.windowGeometryRevision;
    if (geometryRevision != _handledGeometryRevision) {
      _handledGeometryRevision = geometryRevision;
      _lastScheduledRect = null;
      _scheduleStageSync();
    }

    _syncThumbnailMediaSource();
  }

  String _thumbnailDiagnostics() {
    final service = _thumbnailService;
    return service is DefaultThumbnailPreviewService ? service.diagnostics : 'external';
  }

  void _listenForThumbnailChanges(VelaPlayerController controller) {
    controller.readThumbnailDiagnostics = _thumbnailDiagnostics;
    controller.playbackPreferencesNotifier.addListener(
      _syncThumbnailMediaSource,
    );
    controller.runtimePreferencesListenable.addListener(_syncThumbnailMediaSource);
    controller.openingMediaNotifier.addListener(_syncThumbnailMediaSource);
    controller.selfUpdate.progress.addListener(_syncThumbnailMediaSource);
    _thumbnailBeforeShutdown ??= _releaseThumbnailsBeforeShutdown;
    controller.selfUpdate.beforeShutdown = _thumbnailBeforeShutdown;
  }

  void _unlistenForThumbnailChanges(VelaPlayerController controller) {
    if (controller.readThumbnailDiagnostics == _thumbnailDiagnostics) {
      controller.readThumbnailDiagnostics = null;
    }
    controller.playbackPreferencesNotifier.removeListener(
      _syncThumbnailMediaSource,
    );
    controller.runtimePreferencesListenable.removeListener(_syncThumbnailMediaSource);
    controller.openingMediaNotifier.removeListener(_syncThumbnailMediaSource);
    controller.selfUpdate.progress.removeListener(_syncThumbnailMediaSource);
    final hook = _thumbnailBeforeShutdown;
    if (hook != null && identical(controller.selfUpdate.beforeShutdown, hook)) {
      controller.selfUpdate.beforeShutdown = null;
    }
  }

  Future<void> _releaseThumbnailsBeforeShutdown() async {
    // The progress listener already started the release when the update
    // entered `applying`; sync again so a missed phase edge cannot leave the
    // worker decoding while shutdown proceeds, then wait for the worker and
    // local file handles to be returned.
    _syncThumbnailMediaSource();
    await _thumbnailSourceChange;
  }

  Future<AppExitResponse> _onThumbnailExitRequested() async {
    _thumbnailExiting = true;
    _syncThumbnailMediaSource();
    // An applying notification may have started this release already.
    await _thumbnailSourceChange;
    return AppExitResponse.exit;
  }

  void _releaseThumbnailService() {
    _prewarmTimer?.cancel();
    _prewarmTimer = null;
    if (_ownsThumbnailService) {
      unawaited(_thumbnailService.dispose());
    } else {
      unawaited(_thumbnailService.setMediaSource(null));
    }
  }

  void _syncThumbnailMediaSource() {
    final ctrl = widget.controller;
    final applying =
        ctrl.selfUpdate.progress.value.phase == UpdatePhase.applying;
    final enabled =
        !_thumbnailExiting &&
        !applying &&
        ctrl.playbackPreferencesNotifier.value.seekThumbnailPreviewEnabled;
    final service = _thumbnailService;
    if (service is DefaultThumbnailPreviewService) {
      unawaited(service.setEnabled(enabled));
    }
    final locator = enabled && ctrl.mediaVisible ? ctrl.currentItem?.locator : null;
    final duration =
        locator != null ? ctrl.playbackState.duration : Duration.zero;
    if (_lastSyncedThumbLocator != locator ||
        _lastSyncedThumbDuration != duration) {
      _lastSyncedThumbLocator = locator;
      _lastSyncedThumbDuration = duration;
      _thumbnailSourceChange = service.setMediaSource(
        locator,
        duration: duration,
      );
    }

    final warmLocator = ctrl.playbackState.isPlaying &&
            !ctrl.openingMediaNotifier.value.isOpening &&
            !ctrl.runtimePreferencesListenable.value.lowMemoryMode
        ? locator
        : null;
    if (_prewarmedThumbLocator == warmLocator) return;
    _prewarmTimer?.cancel();
    _prewarmTimer = null;
    _prewarmedThumbLocator = warmLocator;
    if (warmLocator == null || service is! DefaultThumbnailPreviewService) return;
    _prewarmTimer = Timer(const Duration(milliseconds: 1500), () {
      _prewarmTimer = null;
      if (mounted && _lastSyncedThumbLocator == warmLocator &&
          ctrl.playbackState.isPlaying &&
          !ctrl.runtimePreferencesListenable.value.lowMemoryMode) {
        unawaited(service.prewarm());
      }
    });
  }

  Future<void> _openDanmakuSearchDialog() async {
    if (!mounted || _searchDialogOpen || !widget.controller.mediaVisible) return;
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    _searchDialogOpen = true;
    _syncOsdSubtitleOcclusion();

    _osdHideTimer?.cancel();
    _osdVisible.value = true;
    _syncPlaybackCursor();
    try {
      await showDialog<bool>(
        context: context,
        // No dimming scrim at all: modal barriers were the only in-app layer
        // capable of darkening the whole window if their transition froze.
        barrierColor: Colors.transparent,
        builder: (ctx) => DanmakuSearchDialog(
          controller: widget.controller,
          initialKeyword: widget.controller.suggestedSearchKeyword,
          guessedEpisodeNumber: widget.controller.currentIdentity?.episodeNumber,
          triggeredAutomatically: widget.controller.lastSearchPromptAuto,
          onFetchByDirectUrl: (rawUrl) => widget
              .controller
              .danmakuSessionCoordinator
              .loadCommentsByDirectUrl(rawUrl),
          sourceStatusSnapshots: danmakuStatusSnapshotsFromSources(
            widget.controller.danmakuSources,
          ),
        ),
      );
    } finally {
      _searchDialogOpen = false;
      _syncOsdSubtitleOcclusion();

      if (mounted) {
        _bumpOsdVisibility();
        _shellFocusNode.requestFocus();
      } else {
        _syncPlaybackCursor();
      }
    }
  }

  void _openEpisodeQueue() {
    if (!widget.controller.mediaVisible || _queueDrawerOpen) return;
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    // S-01: the drawer owns Escape through its own autofocus scope, so an open
    // OSD popover must be collapsed first instead of stacking two layers.
    _osdPopover.close();
    _dismissTextInput();

    _osdHideTimer?.cancel();
    setState(() {
      _queueDrawerOpen = true;
      _osdVisible.value = true;
    });
    _syncOsdSubtitleOcclusion();
    _syncPlaybackCursor();
  }

  void _closeEpisodeQueue() {
    if (!_queueDrawerOpen) return;
    setState(() => _queueDrawerOpen = false);

    _syncOsdSubtitleOcclusion();
    if (mounted) {
      _bumpOsdVisibility();
      _shellFocusNode.requestFocus();
    }
  }

  void _closeSeriesDrawer() {
    if (!_workspaceCoordinator.isDrawerOpen) return;
    _workspaceCoordinator.closeDrawer();
    if (mounted) {
      _shellFocusNode.requestFocus();
    }
  }

  void _openDiscoveryTab() {
    if (widget.controller.mediaVisible) return;
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    _osdPopover.close();
    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
      _dismissTextInput();
    }
    _workspaceCoordinator.closeDrawer();
    _discoveryTabMounted = true;
    _workspaceCoordinator.selectTab(WorkspaceTab.discovery);
  }

  void _openDiscoverySubject(BangumiSubjectCandidate subject) {
    if (widget.controller.mediaVisible) return;
    final currentTab = _workspaceCoordinator.activeTab;
    _detailReturnTab =
        (currentTab == WorkspaceTab.home || currentTab == WorkspaceTab.library)
            ? currentTab
            : null;
    _discoveryStreamController.openSubject(subject);
    _openDiscoveryTab();
  }

  void _handleDiscoveryWorkBack() {
    final returnTab = _detailReturnTab;
    _detailReturnTab = null;
    if (returnTab != null &&
        returnTab != WorkspaceTab.discovery &&
        _workspaceCoordinator.activeTab == WorkspaceTab.discovery) {
      _workspaceCoordinator.selectTab(returnTab);
    }
  }

  void _openOnlineSourcesSegment() {
    if (widget.controller.mediaVisible) return;
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    _osdPopover.close();
    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
      _dismissTextInput();
    }
    _workspaceCoordinator.closeDrawer();
    _workspaceCoordinator.selectSourcesSegment(WorkspaceSourcesSegment.online);
    _workspaceCoordinator.selectTab(WorkspaceTab.sources);
  }

  static const List<CommandPaletteEntry> _streamPaletteEntries =
      <CommandPaletteEntry>[
        CommandPaletteEntry(
          id: 'stream:discovery',
          kind: CommandPaletteEntryKind.recentWatch,
          title: '发现 / 在线番剧',
          subtitle: '打开在线番剧发现与系列指南',
          keywords: <String>['发现', '在线', '番剧', 'stream', 'discover'],
        ),
        CommandPaletteEntry(
          id: 'stream:rules',
          kind: CommandPaletteEntryKind.controlCenterSection,
          title: '播放来源设置（导入规则/仓库）',
          subtitle: '导入兼容规则或 HTTPS 仓库',
          keywords: <String>[
            '播放来源',
            '规则',
            '仓库',
            'HTTPS',
            'Kazumi',
            'stream',
            'rules',
          ],
        ),
      ];

  void _handleStreamPaletteEntry(CommandPaletteEntry entry) {
    if (entry.id == 'stream:discovery') {
      _openDiscoveryTab();
    } else if (entry.id == 'stream:rules') {
      _openOnlineSourcesSegment();
    }
  }

  Future<SqliteLibraryRepository?> _resolveStreamRepository() async {
    final library = widget.controller.library;
    if (library == null) return null;
    return library.resolveRepository();
  }

  StreamLocalBinding get _streamLocalBinding =>
      StreamLocalBinding(workspaceLibrary: widget.controller.workspaceLibrary);

  Widget _buildOnlineSourcesWorkspace(BuildContext context) => StreamWorkspace(
    key: const ValueKey<String>('stream-workspace-rules'),
    initialDestination: StreamWorkspaceDestination.rules,
    embedded: true,
    repositoryResolver: _resolveStreamRepository,
    storeFactory: widget.streamStoreFactory,
    pickRuleJsonFiles: widget.streamRuleJsonPicker,
    localBinding: _streamLocalBinding,
    webViewChallengeListenable: widget
        .controller
        .streamPlaybackSession
        .streamWebViewChallenge,
    onOpenWebViewChallenge: () => unawaited(
      widget.controller.streamPlaybackSession.openStreamWebViewChallenge(),
    ),
    onCancelWebViewChallenge: () =>
        widget.controller.cancelPendingStreamPlay(),
    playPhaseListenable: widget
        .controller
        .streamPlaybackSession
        .streamPlayPhase,
    onCancelPlayPhase: () => widget.controller.cancelPendingStreamPlay(),
    returnRefreshListenable: _streamWorkspaceRefresh,
  );

  /// Opens the centered "Vela 控制中心" on [section].
  ///
  /// Mirrors the old drawer handshake: the floating OSD card and the episode
  /// queue are single-modal layers, so they collapse before the centre mounts;
  /// the danmaku capsule releases focus (and its IME session) instead of eating
  /// the first Escape. Only the centre's own autofocus scope takes the keyboard
  /// afterwards; the shell keeps [FocusNode] in the ancestor chain but
  /// [_handleKeyEvent] swallows playback shortcuts while it is open.
  void _openControlCenter(
    ControlCenterSection section, {
    bool showDiagnostics = false,
  }) {
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    _osdPopover.close();
    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
      _dismissTextInput();
    }
    _osdHideTimer?.cancel();
    if (_queueDrawerOpen) {
      _queueDrawerOpen = false;
    }
    setState(() {
      _controlCenterOpen = true;
      _controlCenterSection = section;
      _showControlCenterDiagnostics = showDiagnostics;
      _osdVisible.value = true;
    });
    _syncOsdSubtitleOcclusion();
    _syncPlaybackCursor();
  }

  /// Closes the control centre and hands the keyboard back to the shell so the
  /// next Space / arrow key reaches the player again.
  void _closeControlCenter() {
    if (!_controlCenterOpen) return;
    setState(() => _controlCenterOpen = false);
    _syncOsdSubtitleOcclusion();
    if (mounted) {
      _bumpOsdVisibility();
      _shellFocusNode.requestFocus();
    }
  }

  /// Ctrl+Shift+D: open the diagnostics section, or close the centre if it is
  /// already showing (the old "toggle" habit, now with a single entry point).
  void _toggleDiagnosticsCenter() {
    if (_controlCenterOpen) {
      _closeControlCenter();
      return;
    }
    _openControlCenter(ControlCenterSection.updatesAndDiagnostics, showDiagnostics: true);
  }

  /// Ctrl+K command palette. Mounted as the shell Stack top layer only while
  /// open (zero resident cost); it owns its own FocusScope and search field.
  void _openCommandPalette() {
    if (_commandPaletteOpen) return;
    _clearAltModifierAndSelection();
    _shortcutDispatcher.cancelHeldShortcuts();
    _osdPopover.close();
    if (_queueDrawerOpen) {
      _queueDrawerOpen = false;
    }
    _osdHideTimer?.cancel();
    setState(() {
      _commandPaletteOpen = true;
      _osdVisible.value = true;
    });
    _syncOsdSubtitleOcclusion();
    _syncPlaybackCursor();
  }

  void _closeCommandPalette() {
    if (!_commandPaletteOpen) return;
    setState(() => _commandPaletteOpen = false);
    _syncOsdSubtitleOcclusion();
    if (mounted) {
      _bumpOsdVisibility();
      _shellFocusNode.requestFocus();
    }
  }

  void _toggleCommandPalette() {
    if (_commandPaletteOpen) {
      _closeCommandPalette();
    } else {
      _openCommandPalette();
    }
  }

  Future<VelaProfileBackupService?> _profileService() async {
    final library = widget.controller.library;
    if (library == null) return widget.profileBackupService;
    await library.ready();
    return library.backup;
  }

  Future<VelaProfileTransferResult?> _exportProfile() async {
    final service = await _profileService();
    if (!mounted || (service == null && widget.controller.library != null)) return null;
    return exportShellProfile(
      profileBackupService: service,
      picker: widget.profileExportPicker,
      confirmLanEndpoints: (inspection) async {
        if (!mounted) return false;
        final names = inspection.lanEndpointNames.join('、');
        final warning = inspection.warningMessage ??
            '备份包含家庭内网/局域网远端片源地址，请仅在可信设备间分享。';
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('导出配置备份'),
            content: Text(
              names.isEmpty ? warning : '$warning\n包含：$names\n是否继续导出？',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('继续导出'),
              ),
            ],
          ),
        );
        return confirmed == true;
      },
    );
  }

  Future<VelaProfileTransferResult?> _importProfile() async {
    final service = await _profileService();
    if (!mounted || (service == null && widget.controller.library != null)) return null;
    return importShellProfile(
      profileBackupService: service,
      picker: widget.profileImportPicker,
      onReload: () async {
        // Hot refresh every persisted layer without restarting the app.
        await _appearance.reload();
        await _shortcuts.reload();
        await widget.controller.reloadAfterProfileImport();
        final pipeline = widget.controller.danmakuPipeline;
        final library = widget.controller.library;
        if (pipeline is VelaDanmakuPipeline && library != null) {
          pipeline.applySourceStates(library.bindings.danmakuSourceStates);
        }
      },
    );
  }

  void _syncFrameTicker() {
    final ctrl = widget.controller;
    final observing = ctrl.diagnosticsVisible ||
        _statsOverlayMode.value != MediaStatsOverlayMode.hidden;
    ctrl.observeTelemetry(observing && ctrl.mediaVisible);
    final active = ctrl.mediaVisible && ctrl.playbackState.isPlaying &&
        (observing || ctrl.danmakuVisible);
    if (active == _ticker.isActive) return;
    if (active) {
      _lastTick = Duration.zero;
      _fpsWindow = 0;
      _fpsFrames = 0;
      _ticker.start();
    } else {
      _ticker.stop();
      _uiFps.value = 0;
    }
  }

  void _onTick(Duration elapsed) {
    final delta = (elapsed - _lastTick).inMicroseconds / 1000000.0;
    _lastTick = elapsed;
    if (delta <= 0) return;

    if (widget.controller.mediaVisible) {
      _frameClock.value = _frameClock.value + 1;
    }

    _fpsWindow += delta;
    _fpsFrames++;
    if (_fpsWindow >= 0.5) {
      _uiFps.value = _fpsFrames / _fpsWindow;
      _fpsWindow = 0.0;
      _fpsFrames = 0;
    }
  }

  void _onSkipSuggestionChanged() {
    final ctrl = widget.controller;
    final index = ctrl.skipSuggestionListenable.value?.chapter.index;
    if (index == _skipSuggestionChapterIndex) return;
    _skipSuggestionChapterIndex = index;
    if (index != null && ctrl.mediaVisible) _bumpOsdVisibility();
  }

  void _bumpOsdVisibility() {
    _osdVisible.value = true;
    _osdHideTimer?.cancel();
    _syncPlaybackCursor();
    if (_effectiveAutoHideLocked || !widget.controller.mediaVisible) {
      return;
    }
    _osdHideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted ||
          !widget.controller.mediaVisible ||
          _effectiveAutoHideLocked) {
        return;
      }
      _osdVisible.value = false;
      _syncPlaybackCursor();
    });
  }

  bool get _hasBlockingCursorOverlay =>
      _osdPopover.isOpen ||
      _controlCenterOpen ||
      _commandPaletteOpen ||
      (!widget.controller.mediaVisible && _workspaceCoordinator.isDrawerOpen) ||
      _queueDrawerOpen ||
      _searchDialogOpen ||
      _isPlaybackEndPageVisible(widget.controller);

  bool _isPlaybackEndPageVisible(VelaPlayerController ctrl) {
    final endState = ctrl.playbackEndState;
    if (endState == null) return false;
    return !ctrl.autoNextEnabled || !endState.canAutoAdvance || _advancingKey == null;
  }

  void _syncPlaybackCursor({int? deviceId, bool forceRefresh = false}) {
    _cursorController.sync(
      mediaVisible: widget.controller.mediaVisible,
      osdVisible: _osdVisible.value,
      autoHideLocked: _effectiveAutoHideLocked,
      hasBlockingOverlay: _hasBlockingCursorOverlay,
      textInputFocused: _isTextInputFocused() || _danmakuFocusNode.hasFocus,
      pointerInsideStage: _pointerInsideStage,
      deviceId: deviceId,
      forceRefresh: forceRefresh,
    );
  }

  void _handleStagePointerEnter(int deviceId) {
    _pointerInsideStage = true;
    _syncPlaybackCursor(deviceId: deviceId);
  }

  void _handleStagePointerHover(int deviceId) {
    _pointerInsideStage = true;
    _cursorController.recordDevice(deviceId);
    _bumpOsdVisibility();
  }

  void _handleStagePointerExit(int deviceId) {
    _pointerInsideStage = false;
    _syncPlaybackCursor(deviceId: deviceId);
  }

  void _scheduleStageSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _stageKey.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      final topLeft = box.localToGlobal(Offset.zero);
      final rect = topLeft & box.size;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final visible = widget.controller.mediaVisible;
      if (_lastScheduledRect == rect &&
          _lastScheduledDpr == dpr &&
          _lastScheduledVisible == visible) {
        return;
      }
      _lastScheduledRect = rect;
      _lastScheduledDpr = dpr;
      _lastScheduledVisible = visible;
      unawaited(widget.controller.syncStageBounds(rect, dpr));
    });
  }

  /// Generic text-input guard: true when the primary focus belongs to any
  /// EditableText (the focus node may sit on the EditableText itself or on a
  /// descendant inside its subtree), not just the danmaku capsule.
  bool _isTextInputFocused() {
    final focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return false;
    if (focusContext.widget is EditableText) return true;
    var insideEditable = false;
    focusContext.visitAncestorElements((element) {
      if (element.widget is EditableText) {
        insideEditable = true;
        return false;
      }
      return true;
    });
    return insideEditable;
  }

  void _syncImeWithFocus() {
    if (!mounted) return;
    final textInputFocused = _isTextInputFocused();
    _imeGuard.setImeEnabled(textInputFocused);
    if (textInputFocused) {
      _shortcutDispatcher.cancelHeldShortcuts();
      _clearAltModifierAndSelection();
    } else {
      _syncAltModifierState();
    }
    _syncPlaybackCursor();
  }

  void _dismissTextInput() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && _isTextInputFocused()) {
      primary.unfocus();
    } else if (_danmakuFocusNode.hasFocus) {
      _danmakuFocusNode.unfocus();
    }
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    _imeGuard.setImeEnabled(false);
    _shellFocusNode.requestFocus();
    _syncPlaybackCursor();
  }

  @override
  Widget build(BuildContext context) {
    if (context.getInheritedWidgetOfExactType<VelaAppearanceScope>() != null) {
      return _buildShell();
    }
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: _appearance.preferencesListenable,
      child: _buildShell(),
      builder: (context, appearance, child) =>
          ValueListenableBuilder<AppRuntimePreferences>(
            valueListenable: widget.controller.runtimePreferencesListenable,
            child: child,
            builder: (context, runtime, shell) => VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                appearance,
                runtimePreferences: runtime,
              ),
              child: shell!,
            ),
          ),
    );
  }

  Widget _buildShell() {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {

        _scheduleStageSync();
        return Focus(
          focusNode: _shellFocusNode,
          autofocus: true,
          onKeyEvent: _shortcutDispatcher.handleKeyEvent,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Positioned.fill(child: _buildStage(ctrl)),
                Positioned.fill(
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _curtainSuppressesLoading,
                    builder: (context, suppressed, _) => PlaybackLoadingOverlay(
                      openingMediaNotifier: ctrl.openingMediaNotifier,
                      suppressed: suppressed,
                    ),
                  ),
                ),
                if (ctrl.mediaVisible)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _osdVisible,
                      child: CustomTitleBar(
                        controller: ctrl,
                        onBlankTap: () => _osdPopover.close(),
                        onBarHover: _bumpOsdVisibility,
                        onOpenInAppUpdate: () => _openControlCenter(
                          ControlCenterSection.updatesAndDiagnostics,
                        ),
                      ),
                      builder: (context, visible, titleBar) {
                        final show = visible || !ctrl.mediaVisible;
                        return IgnorePointer(
                          key: const ValueKey<String>('shell-title-bar-hit'),
                          ignoring: !show,
                          child: AnimatedSlide(
                            offset: show ? Offset.zero : const Offset(0, -1.1),
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            child: AnimatedOpacity(
                              key: const ValueKey<String>(
                                'shell-title-bar-opacity',
                              ),
                              opacity: show ? 1.0 : 0.0,
                              duration: const Duration(milliseconds: 180),
                              curve: Curves.easeOutCubic,
                              child: titleBar,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                if (!ctrl.mediaVisible)
                  Positioned.fill(
                    key: const ValueKey<String>('shell-series-drawer-host'),
                    child: ListenableBuilder(
                      listenable: Listenable.merge(<Listenable>[
                        _workspaceCoordinator,
                        _appearance.preferencesListenable,
                      ]),
                      builder: (context, _) => Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          WorkspaceSeriesDrawer(
                            isOpen: _workspaceCoordinator.isDrawerOpen,
                            model: _workspaceCoordinator.drawerModel,
                            topOffset:
                                _appearance.preferences.navLayout ==
                                    WorkspaceNavLayout.sidebar
                                ? WorkspaceWindowChromeStrip.barHeight
                                : WorkspaceTopBar.barHeight,
                            closeOnEscape:
                                !_commandPaletteOpen && !_controlCenterOpen,
                            onClose: _closeSeriesDrawer,
                            onPrimaryPlay: (model) => unawaited(
                              _workspaceCoordinator.playDrawerPrimary(model),
                            ),
                            onPlayVersion: (ep, key) => unawaited(
                              _workspaceCoordinator.playDrawerEpisode(ep, version: key),
                            ),
                            onPlayEpisode: (ep) => unawaited(
                              _workspaceCoordinator.playDrawerEpisode(ep),
                            ),
                            onPlayFromFirst: (model) => unawaited(
                              _workspaceCoordinator.playDrawerFromFirst(model),
                            ),
                            onSelectSource: (key) => unawaited(
                              _workspaceCoordinator.selectDrawerSource(key),
                            ),
                            onPreferenceChanged: (pref) => unawaited(
                              _workspaceCoordinator.saveSeriesPreference(pref),
                            ),
                            onRebindBangumi: (model) => unawaited(
                              _workspaceCoordinator.openRebindBangumiDialog(
                                context,
                                model,
                              ),
                            ),
                            onMergeSeries: (model) => unawaited(
                              _workspaceCoordinator.openMergeSeriesDialog(
                                context,
                                model,
                              ),
                            ),
                            onRevertMerge: (model) => unawaited(
                              _workspaceCoordinator.revertDrawerMerge(model),
                            ),
                            onRefreshDanmaku: (model) => unawaited(
                              _workspaceCoordinator.refreshDrawerDanmaku(model),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                // Embedded "发现" tab host: lazily mounted on first visit and
                // kept alive across tab switches and playback (TickerMode off
                // whenever inactive or mediaVisible == true).
                Positioned.fill(
                  key: const ValueKey<String>('shell-discovery-workspace-host'),
                  child: ListenableBuilder(
                    listenable: Listenable.merge(<Listenable>[
                      _workspaceCoordinator,
                      _appearance.preferencesListenable,
                    ]),
                    builder: (context, _) {
                      final discoveryActive = !ctrl.mediaVisible &&
                          _workspaceCoordinator.activeTab ==
                              WorkspaceTab.discovery;
                      if (discoveryActive) {
                        _discoveryTabMounted = true;
                      }
                      if (!_discoveryTabMounted) {
                        return const SizedBox.shrink();
                      }
                      final prefs = _appearance.preferences;
                      final isSidebar =
                          prefs.navLayout == WorkspaceNavLayout.sidebar;
                      final tokens = VelaVisualTokens.fromPreferences(prefs);
                      final streamWidget = StreamWorkspace(
                        key: const ValueKey<String>(
                          'stream-workspace-discovery',
                        ),
                        initialDestination:
                            StreamWorkspaceDestination.discovery,
                        embedded: true,
                        topSafeInset: isSidebar
                            ? WorkspaceWindowChromeStrip.barHeight
                            : 0.0,
                        controller: _discoveryStreamController,
                        onWorkBack: _handleDiscoveryWorkBack,
                        onOpenOnlineSources: _openOnlineSourcesSegment,
                        repositoryResolver: _resolveStreamRepository,
                        storeFactory: widget.streamStoreFactory,
                        pickRuleJsonFiles: widget.streamRuleJsonPicker,
                        localBinding: _streamLocalBinding,
                        fallbackDetailEpisodeKey: provisionalEpisodeKey,
                        onPlayIntent: widget.controller.openStreamPlay,
                        onPlayLocalTarget: (target) async {
                          await widget.controller.openLogicalEpisode(
                            target.logicalEpisodeKey,
                            preferredSource: target.source,
                          );
                        },
                        webViewChallengeListenable: widget
                            .controller
                            .streamPlaybackSession
                            .streamWebViewChallenge,
                        onOpenWebViewChallenge: () => unawaited(
                          widget.controller.streamPlaybackSession
                              .openStreamWebViewChallenge(),
                        ),
                        onCancelWebViewChallenge: () =>
                            widget.controller.cancelPendingStreamPlay(),
                        playPhaseListenable: widget
                            .controller
                            .streamPlaybackSession
                            .streamPlayPhase,
                        onCancelPlayPhase: () =>
                            widget.controller.cancelPendingStreamPlay(),
                        returnRefreshListenable: _streamWorkspaceRefresh,
                        onFavoritesChanged: () =>
                            unawaited(_workspaceCoordinator.refresh()),
                      );
                      return Offstage(
                        key: const ValueKey<String>('stream-workspace-host'),
                        offstage: !discoveryActive,
                        child: TickerMode(
                          enabled: discoveryActive,
                          child: isSidebar
                              ? Padding(
                                  padding: const EdgeInsets.only(
                                    left: WorkspaceSidebar.barWidth,
                                  ),
                                  child: ColoredBox(
                                    color: tokens.oledPureBlack
                                        ? Colors.black
                                        : const Color(0xFF0F1117),
                                    child: streamWidget,
                                  ),
                                )
                              : Padding(
                                  padding: EdgeInsets.only(
                                    top: prefs.minimalHideTopBar
                                        ? 0
                                        : WorkspaceTopBar.barHeight,
                                  ),
                                  child: streamWidget,
                                ),
                        ),
                      );
                    },
                  ),
                ),
                if (!ctrl.mediaVisible)
                  Positioned.fill(
                    child: ValueListenableBuilder<AppearancePreferences>(
                      valueListenable: _appearance.preferencesListenable,
                      builder: (context, appearance, _) {
                        void handleTabSelected(WorkspaceTab tab) {
                          _detailReturnTab = null;
                          if (_workspaceCoordinator.activeTab ==
                                  WorkspaceTab.discovery &&
                              tab != WorkspaceTab.discovery &&
                              !ctrl.mediaVisible) {
                            widget.controller.cancelPendingStreamPlay();
                          }
                          if (tab == WorkspaceTab.discovery) {
                            _discoveryTabMounted = true;
                          }
                          _workspaceCoordinator.selectTab(tab);
                        }

                        final hideBrand =
                            !_splashDone &&
                            !appearance.minimalHideTopBar &&
                            (ctrl.library != null ||
                                ctrl.workspaceLibrary.currentRepository !=
                                    null);
                        if (appearance.navLayout ==
                            WorkspaceNavLayout.sidebar) {
                          return Stack(
                            fit: StackFit.expand,
                            children: <Widget>[
                              Positioned(
                                top: 0,
                                left: 0,
                                bottom: 0,
                                width: WorkspaceSidebar.barWidth,
                                child: ListenableBuilder(
                                  listenable: _workspaceCoordinator,
                                  builder: (context, _) => WorkspaceSidebar(
                                    activeTab: _workspaceCoordinator.activeTab,
                                    brandTarget: _topBrandKey,
                                    hideBrand: hideBrand,
                                    onTabSelected: handleTabSelected,
                                    onSearchTap: _openCommandPalette,
                                    onOpenSettings: () => _openControlCenter(
                                      ControlCenterSection.playback,
                                    ),
                                    onBeginWindowDrag: () =>
                                        unawaited(ctrl.beginWindowDrag()),
                                    onToggleMaximize: () =>
                                        unawaited(ctrl.toggleMaximizeWindow()),
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 0,
                                left: WorkspaceSidebar.barWidth,
                                right: 0,
                                child: WorkspaceWindowChromeStrip(
                                  onBeginWindowDrag: () =>
                                      unawaited(ctrl.beginWindowDrag()),
                                  onMinimizeWindow: () =>
                                      unawaited(ctrl.minimizeWindow()),
                                  onToggleMaximize: () =>
                                      unawaited(ctrl.toggleMaximizeWindow()),
                                  onCloseWindow: () =>
                                      unawaited(ctrl.closeWindow()),
                                  isMaximized: ctrl.windowState.isMaximized,
                                  isFullscreen: ctrl.windowState.isFullscreen,
                                ),
                              ),
                            ],
                          );
                        }
                        return Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              child: ListenableBuilder(
                                listenable: _workspaceCoordinator,
                                builder: (context, _) => WorkspaceTopBar(
                                  activeTab: _workspaceCoordinator.activeTab,
                                  brandTarget: _topBrandKey,
                                  hideBrand: hideBrand,
                                  onTabSelected: handleTabSelected,
                                  onSearchTap: _openCommandPalette,
                                  onImportTap: () => unawaited(
                                    _workspaceCoordinator.openImportDialog(
                                      context,
                                    ),
                                  ),
                                  onOpenSettings: () => _openControlCenter(
                                    ControlCenterSection.playback,
                                  ),
                                  onBeginWindowDrag: () =>
                                      unawaited(ctrl.beginWindowDrag()),
                                  onMinimizeWindow: () =>
                                      unawaited(ctrl.minimizeWindow()),
                                  onToggleMaximize: () =>
                                      unawaited(ctrl.toggleMaximizeWindow()),
                                  onCloseWindow: () =>
                                      unawaited(ctrl.closeWindow()),
                                  isMaximized: ctrl.windowState.isMaximized,
                                  isFullscreen: ctrl.windowState.isFullscreen,
                                  minimalHideTopBar:
                                      appearance.minimalHideTopBar,
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                if (_controlCenterOpen)
                  Positioned.fill(
                    child: NotificationListener<PreviewUpdateRequest>(
                      onNotification: (_) {
                        _closeControlCenter();
                        setState(() => _previewUpdate = true);
                        return true;
                      },
                      child: ControlCenterOverlay(
                        onHistory: () {
                          _closeControlCenter();
                          unawaited(_workspaceCoordinator.showHistory(context));
                        },
                        onResetMatches: () => confirmWorkspaceReset(
                          context, _workspaceCoordinator.resetAutoMatchedMetadata),
                        controller: ctrl,
                        shortcutCoordinator: _shortcuts,
                        appearanceStore: _appearance,
                        enhancementStatus: ctrl.enhancementStatus,
                        initialSection: _controlCenterSection,
                        initialShowDiagnostics: _showControlCenterDiagnostics,
                        onClose: _closeControlCenter,
                        onImportRuntime: ctrl.importEnhancementRuntime,
                        onRemoveRuntime: ctrl.removeEnhancementRuntime,
                        onSetEnhancementEnabled: ctrl.setEnhancementEnabled,
                        onSelectEnhancementPreset: ctrl.setEnhancementPreset,
                        onRefreshPreflight: ctrl.refreshEnhancementPreflight,
                        uiFps: _uiFps,
                        managedRuntimeState: ctrl.managedRuntimeState,
                        enhancementDownloadState: ctrl.enhancementDownloadState,
                        onStartManagedInstall: ctrl.startManagedRuntimeInstall,
                        onInstallRifeAddon: ctrl.installManagedRifeAddon,
                        onPauseManagedDownload: ctrl.pauseManagedRuntimeDownload,
                        onResumeManagedDownload: ctrl.resumeManagedRuntimeDownload,
                        onCancelManagedDownload: ctrl.cancelManagedRuntimeDownload,
                        onSwitchRuntimeSource: ctrl.switchEnhancementRuntimeSource,
                        onUninstallManagedRuntime: ctrl.uninstallManagedRuntime,
                        onClearDownloadCache: ctrl.clearEnhancementDownloadCache,
                        onSetProxyOverride: ctrl.setEnhancementProxyOverride,
                        onExportProfile: _exportProfile,
                        onImportProfile: _importProfile,
                        availableChainOptions: ctrl.availableChainOptionsNotifier,
                        slotBindings: ctrl.slotBindingsNotifier,
                        onBindSlot: ctrl.setSlotBinding,
                        danmakuProxyConfig:
                            ctrl.settingsStore.danmakuOutboundProxy,
                        onApplyDanmakuProxy: _applyDanmakuOutboundProxy,
                        offlineArchiveMaxBytes: ctrl
                            .danmakuSessionCoordinator
                            .offlineArchiveMaxBytes,
                        onSetOfflineArchiveMaxBytes: ctrl
                            .danmakuSessionCoordinator
                            .setOfflineArchiveMaxBytes,
                        onClearOfflineArchive: ctrl
                            .danmakuSessionCoordinator
                            .clearOfflineArchive,
                        onRefreshOfflineArchiveStats: ctrl
                            .danmakuSessionCoordinator
                            .getOfflineArchiveStats,
                        onSetDanmakuSourceEnabled: _setDanmakuSourceEnabled,
                        onResetDanmakuBreakers: _resetDanmakuBreakers,
                        onRefreshDanmakuSourceStatuses:
                            _loadDanmakuSourceStatuses,
                        externalDanmakuService:
                            ctrl.sidecarLifecycle?.state ==
                            SidecarLifecycleState.external,
                      ),
                    ),
                  ),
                ListenableBuilder(
                  listenable: ctrl.enhancementCoordinator.busyNotifier,
                  builder: (context, _) => ctrl.enhancementCoordinator.busy
                      ? IgnorePointer(
                          key: const ValueKey('enhancement-busy-indicator'),
                          child: Center(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: VelaAppearanceScope.of(context)
                                    .surfaceColor.withValues(alpha: 0.6),
                                borderRadius: VelaVisualTokensFlutterX.cardRadius,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(14),
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                  color: VelaAppearanceScope.of(context).accentColor,
                                ),
                              ),
                            ),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                _episodeFeedback(ctrl),
                if (_commandPaletteOpen)
                  Positioned.fill(
                    child: CommandPaletteOverlay(
                      entries: buildShellCommandPaletteEntries(
                        ctrl,
                        seriesItems: _workspaceCoordinator.paletteSeries,
                        sourceItems: _workspaceCoordinator.paletteSources,
                        extraEntries: _streamPaletteEntries,
                      ),
                      onSelected: (entry) => handleShellCommandPaletteSelected(
                        controller: ctrl,
                        entry: entry,
                        onOpenControlCenter: _openControlCenter,
                        onOpenSeries: (canonicalId) => unawaited(
                          _workspaceCoordinator.openSeriesFromCommandPalette(
                            canonicalId,
                          ),
                        ),
                        onOpenSource: (endpointId) => unawaited(
                          _workspaceCoordinator.openSourceFromCommandPalette(
                            endpointId,
                          ),
                        ),
                        onUnhandledEntry: _handleStreamPaletteEntry,
                      ),
                      onClose: _closeCommandPalette,
                    ),
                  ),
                ValueListenableBuilder<VelaToastMessage?>(
                  key: const ValueKey('shell-toast'),
                  valueListenable: ctrl.toastListenable,
                  builder: (context, toast, _) => VelaLeftSlideToast(toast: toast, positionInShell: true),
                ),
                if (_splashDone)
                  Positioned.fill(
                    key: ObjectKey(ctrl.selfUpdate),
                    child: ListenableBuilder(
                      listenable: Listenable.merge([_workspaceCoordinator, ctrl.openingMediaNotifier]),
                      builder: (context, _) => WorkspaceUpdateNotice(
                        controller: ctrl,
                        obscured: _controlCenterOpen || _commandPaletteOpen ||
                            _workspaceCoordinator.isDrawerOpen,
                        preview: _previewUpdate,
                        dismissPreview: () => setState(() => _previewUpdate = false),
                        onSettings: () => _openControlCenter(ControlCenterSection.updatesAndDiagnostics),
                      ),
                    ),
                  ),
                if (!_splashDone)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ValueListenableBuilder<AppRuntimePreferences>(
                        valueListenable: ctrl.runtimePreferencesListenable,
                        builder: (context, runtimePrefs, _) => VelaStartupSplash(
                          skip: widget.startupArgs.isNotEmpty ||
                              ctrl.mediaVisible ||
                              runtimePrefs.effectiveSkipStartupSplash,
                          destinationKey: !_appearance.preferences.minimalHideTopBar &&
                              (ctrl.library != null || ctrl.workspaceLibrary.currentRepository != null)
                              ? _topBrandKey : _homeBrandMarkKey,
                          workspaceFlight: ctrl.library != null ||
                              ctrl.workspaceLibrary.currentRepository != null,
                          prepareHome: (context) async {
                            await _homeCovers.prepareStartupCovers(
                              context,
                              startupSetup: _startupSetup,
                              splashDone: () => _splashDone,
                            );
                            StartupTimingRecorder.instance
                                .markHomePostersReady();
                          },
                          onFinished: () => unawaited(_finishStartupSplash()),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildStage(VelaPlayerController ctrl) {
    return LayoutBuilder(
      key: _stageKey,
      builder: (context, constraints) {
        _scheduleStageSync();
        return CinemaCurtainTransition(
          mediaVisible: ctrl.mediaVisible,
          mediaVisibleListenable: _mediaVisibleNotifier,
          openingMediaNotifier: ctrl.openingMediaNotifier,
          playbackStateListenable: ctrl.playbackPositionListenable,
          onSuppressLoadingOverlayChanged: (suppressed) {
            if (mounted) _curtainSuppressesLoading.value = suppressed;
          },
          homeBuilder: (context) {
            if (_yieldedToOpening && ctrl.openingMediaNotifier.value.isOpening) {
              return const ColoredBox(color: Color(0xFF0D0D0D));
            }
            return HomeLandingSlot(
              controller: ctrl,
              appearance: _appearance.preferencesListenable,
              thumbnails: _homeCovers.thumbnails,
              ambientTintArgb: _homeCovers.ambientTintArgb,
              brandMarkKey: _homeBrandMarkKey,
              hideBrandMark: !_splashDone,
              onOpenControlCenter: () =>
                  _openControlCenter(ControlCenterSection.playback),
              // A standalone player without a library cannot save sources.
              workspaceCoordinator: ctrl.library == null &&
                      ctrl.workspaceLibrary.currentRepository == null
                  ? null
                  : _workspaceCoordinator,
              onOpenCommandPalette: _openCommandPalette,
              onImportTap: () =>
                  unawaited(_workspaceCoordinator.openImportDialog(context)),
              onOpenDiscoverySubject: _openDiscoverySubject,
              onlineSourcesBuilder: _buildOnlineSourcesWorkspace,
            );
          },
          playbackBuilder: (context) => _buildPlaybackStage(ctrl),
        );
      },
    );
  }

  Future<void> _chooseEpisodeSource(
    VelaPlayerController ctrl,
    StreamPlayIntent intent,
    StreamPlayChapter chapter,
  ) async {
    final binding = ctrl.streamPlaybackSession.streamSessionBinding;
    final attempt = binding.attempt;
    await showDialog<void>(
      context: context,
      builder: (_) => WorkSourceProbeSheet(
        workTitle: chapter.seriesTitle,
        target: chapter.query,
        rules: intent.rules,
        keywords: chapter.query.aliases,
        probePool: const StreamSourceProbePool(),
        onPlayItem: (choice) async {
          bool current() =>
              mounted &&
              widget.controller == ctrl &&
              binding.attempt == attempt &&
              identical(binding.lastIntent, intent);
          if (!current()) return;
          final q = chapter.query;
          bool? useSeason;
          if (q.seasonEpisodeNumber != null && q.seasonEpisodeNumber != q.episodeNumber) {
            useSeason = await showDialog<bool>(
              context: context,
              builder: (ctx) => SimpleDialog(
                title: const Text('确认此来源的集号'),
                children: [
                  for (final relative in [false, true])
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(ctx, relative),
                      child: Text(
                        '第${relative ? q.seasonEpisodeNumber : q.episodeNumber}集（${relative ? "本季" : "连续"}编号）',
                      ),
                    ),
                ],
              ),
            );
            if (useSeason == null || !current()) return;
          }
          await binding.navigate(
            StreamPlayIntent(
              useSeasonNumbering: useSeason,
              workId: intent.workId,
              chapters: intent.chapters,
              selectedEpisode: intent.selectedEpisode,
              rules: intent.rules,
              sourceMode: intent.sourceMode,
              manualRuleId: choice.ruleId,
              manualWorkKeyword: choice.keyword,
              manualWorkIndex: choice.workIndex,
              ruleNetworkRevision: choice.ruleNetworkRevision,
              readEnabledRules: binding.readEnabledRules ?? intent.readEnabledRules,
              manualWorkItem: choice.item,
              recentResumeGuard: intent.recentResumeGuard,
              onVerifiedPlayback: intent.onVerifiedPlayback,
            ),
          );
        },
      ),
    );
  }

  Widget _episodeFeedback(VelaPlayerController ctrl) {
    final session = ctrl.streamPlaybackSession;
    final binding = session.streamSessionBinding;
    return ListenableBuilder(
      listenable: Listenable.merge([session.streamPlayPhase, binding.navigationResult, binding.challenge]),
      builder: (context, _) {
        final phase = session.streamPlayPhase.value;
        final result = binding.navigationResult.value;
        final intent = binding.lastIntent;
        final failed =
            result?.outcome == StreamSessionOutcome.failed || result?.outcome == StreamSessionOutcome.selectionRequired;
        final detached =
            binding.confirmedIntent != null &&
            (!ctrl.mediaVisible || ctrl.playbackState.status == PlaybackStatus.error);
        final ended =
            detached && intent?.automatic == true && (failed || result?.outcome == StreamSessionOutcome.cancelled);
        if (intent == null || (!failed && !ended && (phase == null || (!ctrl.mediaVisible && !detached)))) {
          return const SizedBox.shrink();
        }
        final chapter = intent.chapters.where((c) => c.episode == intent.selectedEpisode).firstOrNull;
        if (chapter == null) return const SizedBox.shrink();
        final tokens = VelaAppearanceScope.of(context);
        final label =
            phase?.label ??
            result?.message ??
            (result?.outcome == StreamSessionOutcome.cancelled ? '已取消切集' : '切集失败，请重试或换源');
        final feedback = Align(
          alignment: const Alignment(0, -0.65),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Material(
              key: const ValueKey('stream-episode-feedback'),
              color: tokens.insetSurfaceColor.withValues(alpha: .97),
              borderRadius: BorderRadius.circular(24),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.center,
                  children: [
                    if (phase != null)
                      const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        '${chapter.displayTitle} · $label',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                    if (binding.challenge.value != null)
                      TextButton(onPressed: binding.openWebViewChallengeWindow, child: const Text('打开验证')),
                    if (phase != null) TextButton(onPressed: ctrl.cancelPendingStreamPlay, child: const Text('取消')),
                    if (failed || ended) ...[
                      TextButton(onPressed: () => binding.navigate(intent), child: const Text('重试')),
                      if (intent.sourceMode != StreamSourceMode.localOnly && intent.rules.isNotEmpty)
                        TextButton(
                          onPressed: () => _chooseEpisodeSource(ctrl, intent, chapter),
                          child: Text(result?.outcome == StreamSessionOutcome.selectionRequired ? '确认季集 / 换源' : '换源'),
                        ),
                      IconButton(
                        tooltip: '关闭提示',
                        onPressed: binding.dismissNavigationResult,
                        icon: const Icon(Icons.close, size: 16),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
        if (!ended) return feedback;
        // The backend stopped. Resolve fresh leases from the last confirmed catalogue.
        final previous = binding.confirmedIntent!;
        final finished = previous.chapters.firstWhere((c) => c.episode == previous.selectedEpisode);
        return Stack(
          fit: StackFit.expand,
          children: [
            PlaybackEndOverlay(
              currentTitle: finished.displayTitle,
              onReplay: () => binding.openLogicalEpisode(finished.episode, automatic: false),
              onHome: () {
                binding.dismissNavigationResult();
                if (ctrl.mediaVisible) unawaited(ctrl.closeCurrentMedia());
              },
              onOpenQueue: () => showDialog<void>(
                context: context,
                builder: (ctx) => SimpleDialog(
                  title: const Text('选集'),
                  children: [
                    for (final row in previous.chapters)
                      SimpleDialogOption(
                        onPressed: () {
                          Navigator.pop(ctx);
                          unawaited(binding.openLogicalEpisode(row.episode, automatic: false));
                        },
                        child: Text(row.displayTitle),
                      ),
                  ],
                ),
              ),
            ),
            feedback,
          ],
        );
      },
    );
  }

  Widget _buildPlaybackStage(VelaPlayerController ctrl) {
    final state = ctrl.playbackState;
        final autoAdvance = _advancingKey != null;
        final showEndPage = _isPlaybackEndPageVisible(ctrl);

        return ValueListenableBuilder<bool>(
          valueListenable: _cursorController.shouldHideListenable,
          builder: (context, hideCursor, stageChild) {
            return MouseRegion(
              key: const ValueKey<String>('playback-stage-mouse-region'),
              cursor: hideCursor ? SystemMouseCursors.none : MouseCursor.defer,
              onEnter: (event) => _handleStagePointerEnter(event.device),
              onHover: (event) => _handleStagePointerHover(event.device),
              onExit: (event) => _handleStagePointerExit(event.device),
              child: stageChild,
            );
          },
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // Pure alpha=0 cutout revealing Plan B Win32 Vulkan VideoHostWindow.
              Positioned.fill(
                child: Listener(
                  onPointerSignal: _shortcutDispatcher.handlePointerSignal,
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () {
                      if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
                        _dismissTextInput();
                        return;
                      }
                      _shellFocusNode.requestFocus();
                      unawaited(ctrl.togglePlayPause());
                      _bumpOsdVisibility();
                    },
                    onDoubleTap: _shortcutDispatcher.handleDoubleTap,
                    onLongPressStart: (_) {
                      if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
                        return;
                      }
                      _shellFocusNode.requestFocus();
                      _shortcutDispatcher.startPointerBoost();
                      _bumpOsdVisibility();
                    },
                    onLongPressEnd: (_) =>
                        _shortcutDispatcher.releasePointerBoost(),
                    onLongPressCancel: _shortcutDispatcher.releasePointerBoost,
                    // Keep the Plan B cutout transparent across fullscreen.
                    child: const ColoredBox(
                      key: ValueKey<String>('plan-b-stage-cutout'),
                      color: Color(0x01000000),
                    ),
                  ),
                ),
              ),
              ValueListenableBuilder<DisplayHdrState>(
                valueListenable: _displayHdrState,
                builder: (context, displayHdrState, _) =>
                    ValueListenableBuilder<bool>(
                      valueListenable: _inlineInteractionSuppressed,
                      builder: (context, suppressed, _) =>
                          DanmakuCanvasOverlay(
                            key: const ValueKey<String>(
                              'danmaku-canvas-overlay',
                            ),
                            repaintListenable: _frameClock,
                            pipeline: ctrl.danmakuPipeline,
                            positionProvider: () => ctrl.interpolatedPosition,
                            visible: ctrl.danmakuVisible,
                            opacity: ctrl.danmakuOpacity,
                            displayAreaFraction: ctrl.danmakuDisplayArea,
                            fontScale: ctrl.danmakuFontScale,
                            scrollSpeed: ctrl.danmakuScrollSpeed,
                            scaleWithScreen: ctrl.danmakuScaleWithScreen,
                            avoidSubtitles: ctrl.danmakuAvoidSubtitles,
                            fontFamily: ctrl.danmakuFontFamily,
                            bold: ctrl.danmakuBold,
                            strokeStyle: ctrl.danmakuStrokeStyle,
                            topFadeHeight: ctrl.mediaVisible
                                ? CustomTitleBar.playbackScrimHeight
                                : 0.0,
                            topFadeVisibleListenable: _osdVisible,
                            topPadding: ctrl.windowState.isFullscreen
                                ? 12.0
                                : 28.0,
                            maxVisibleLanes:
                                ctrl.danmakuPipeline is VelaDanmakuPipeline
                                ? (ctrl.danmakuPipeline as VelaDanmakuPipeline)
                                    .filterConfig
                                    .maxVisibleLanes
                                : 12,
                            inlineInteractionEnabled:
                                ctrl
                                    .danmakuSessionCoordinator
                                    .inlineInteractionEnabled &&
                                !suppressed,
                            isPaused: !state.isPlaying,
                            isPausedListenable: _isPausedNotifier,
                            isAltModifierListenable: _altModifierPressed,
                            displayHdrState: displayHdrState,
                            hdrAdaptiveEnabled: ctrl
                                .danmakuSessionCoordinator
                                .hdrAdaptiveEnabled,
                            hdrAdaptiveStrength: ctrl
                                .danmakuSessionCoordinator
                                .hdrAdaptiveStrength,
                            selectionController: _inlineSelectionController,
                            onBlockKeyword: _handleInlineBlockKeyword,
                            onBlockSimilar: _handleInlineBlockSimilar,
                            onCopyText: _handleInlineCopyText,
                          ),
                    ),
              ),
              // i/T media stats panel: isolated RepaintBoundary + standalone
              // ValueListenableBuilder so mode flips never rebuild the stage
              // cutout or the DanmakuCanvasOverlay above.
              Positioned(
                top: 60,
                left: 18,
                child: RepaintBoundary(
                  child: ValueListenableBuilder<MediaStatsOverlayMode>(
                    valueListenable: _statsOverlayMode,
                    builder: (context, mode, _) {
                      return MediaStatsOverlay(
                        key: _statsOverlayKey,
                        controller: ctrl,
                        mode: mode,
                        uiFpsListenable: _uiFps,
                        enhancementStatus: ctrl.enhancementStatus,
                        onClose: () => _statsOverlayMode.value =
                            MediaStatsOverlayMode.hidden,
                      );
                    },
                  ),
                ),
              ),
              Positioned(
                top: 18,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: ValueListenableBuilder<HoldCompareState>(
                      valueListenable: ctrl.holdCompareListenable,
                      child: _shortcutDispatcher.isSpeedBoosting
                          ? ShellSpeedBoostBadge(_shortcutDispatcher.boostRate)
                          : null,
                      builder: (context, compare, boostBadge) =>
                          compare.isComparing
                              ? const ShellSpeedBoostBadge.original()
                              : boostBadge ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
              ),
              if (showEndPage)
                Positioned.fill(
                  child: PlaybackEndOverlay(
                    currentTitle: ctrl.currentItem?.displayTitle ?? '当前视频',
                    onReplay: () => unawaited(ctrl.replayCurrentMedia()),
                    onOpenQueue: _openEpisodeQueue,
                    onHome: () => unawaited(ctrl.closeCurrentMedia()),
                  ),
                ),
              Align(
                alignment: Alignment.bottomCenter,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _osdVisible,
                  builder: (context, visible, _) => PlaybackOsdOverlay(
                    key: ValueKey(_osdEpoch),
                    controller: ctrl,
                    visible: visible && !_queueDrawerOpen,
                    danmakuFocusNode: _danmakuFocusNode,
                    onUserInteraction: _bumpOsdVisibility,
                    onOpenEpisodeQueue: _openEpisodeQueue,
                    queueDrawerOpen: _queueDrawerOpen,
                    onOpenSettings: () =>
                        _openControlCenter(ControlCenterSection.playback),
                    settingsDrawerOpen: _controlCenterOpen,
                    onOpenEnhancementCenter: () =>
                        _openControlCenter(ControlCenterSection.enhancement),
                    thumbnailService: _thumbnailService,
                    popoverController: _osdPopover,
                    onLockAutoHideChanged: (locked) {
                      if (!mounted || !ctrl.mediaVisible ||
                          _osdInteractionLocked == locked) {
                        return;
                      }
                      _osdInteractionLocked = locked;
                      _bumpOsdVisibility();
                    },
                    onOcclusionChanged: _handleOsdOcclusionChanged,
                  ),
                ),
              ),
              // Bilibili-style pause watermark: floats just above the right end of the
              // bar while the OSD is visible, then settles into the corner.
              if (ctrl.mediaVisible &&
                  !state.isPlaying &&
                  !autoAdvance &&
                  !showEndPage &&
                  !_queueDrawerOpen &&
                  !_controlCenterOpen)
                ValueListenableBuilder<bool>(
                  valueListenable: _osdVisible,
                  builder: (context, visible, badge) => AnimatedPositioned(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    right: 25,
                    bottom: visible ? 94 : 12,
                    child: badge!,
                  ),
                  child: ShellPausedBadge(
                    key: const ValueKey<String>('stage-paused-badge'),
                    onTap: () {
                      _bumpOsdVisibility();
                      unawaited(ctrl.togglePlayPause());
                    },
                  ),
                ),
              if (_queueDrawerOpen)
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: ctrl,
                    onClose: _closeEpisodeQueue,
                  ),
                ),
            ],
          ),
        );
  }
}
