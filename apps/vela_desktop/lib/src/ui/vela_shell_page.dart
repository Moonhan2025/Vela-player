import 'dart:async';
import 'dart:io' show File, Platform;
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart'
    show
        CommandPaletteEntry,
        CommandPaletteEntryKind,
        HoldCompareState,
        AppearancePreferences,
        MediaTitleSanitizer,
        MouseDoubleClickAction,
        MouseWheelAction,
        PlaybackStatus,
        ShortcutAction,
        ShortcutChord,
        UpdatePhase,
        VelaVisualTokens;

import '../app/appearance_store.dart';
import '../app/shortcut_coordinator.dart';
import '../app/vela_player_controller.dart';
import '../config/vela_profile_backup_service.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/libmpv_thumbnail_worker.dart';
import '../playback/thumbnail_preview_service.dart';
import '../playback/win32_ime_guard.dart';
import 'appearance_tokens_ext.dart';
import 'command_palette_overlay.dart';
import 'control_center/control_center.dart';
import 'custom_title_bar.dart';
import 'danmaku_canvas_overlay.dart';
import 'danmaku_search_dialog.dart';
import 'home_landing_slot.dart';
import 'home_shelf_cover_coordinator.dart';
import 'episode_queue_drawer.dart';
import 'media_stats_overlay.dart';
import 'playback_end_overlay.dart';
import 'playback_loading_overlay.dart';
import 'playback_osd_overlay.dart';
import 'vela_startup_splash.dart';
import 'vela_toast.dart';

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
    this.thumbnailService,
    this.recentThumbCache,
    this.shortcutCoordinator,
    this.appearanceStore,
    this.profileBackupService,
    this.profileExportPicker,
    this.profileImportPicker,
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;
  final PlatformImeGuard? imeGuard;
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

  @override
  State<VelaShellPage> createState() => _VelaShellPageState();
}

class _VelaShellPageState extends State<VelaShellPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final GlobalKey _stageKey = GlobalKey();
  final GlobalKey _homeBrandMarkKey = GlobalKey();
  final FocusNode _shellFocusNode = FocusNode();
  final FocusNode _danmakuFocusNode = FocusNode();

  final ValueNotifier<double> _uiFps = ValueNotifier<double>(0.0);
  final ValueNotifier<int> _frameClock = ValueNotifier<int>(0);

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
  bool _autoHideLocked = false;

  /// Mirrors the OSD overlay's popover state so shell-level Escape routing,
  /// title-bar clicks and drawer opening can dismiss it. Deliberately a plain
  /// handshake without listeners: a popover open/close must never rebuild the
  /// shell stage tree or the danmaku painter.
  final OsdPopoverController _osdPopover = OsdPopoverController();
  bool _lastMediaVisible = false;
  bool _lastIsPlaying = false;
  int _handledSearchPromptVersion = 0;
  int _handledGeometryRevision = 0;
  bool _searchDialogOpen = false;
  bool _queueDrawerOpen = false;
  bool _controlCenterOpen = false;
  bool _commandPaletteOpen = false;
  ControlCenterSection _controlCenterSection = ControlCenterSection.playback;
  bool _showControlCenterDiagnostics = false;
  bool _autoHideLockedBeforeQueue = false;
  String? _autoAdvancedCompletionKey;
  bool _speedBoosting = false;
  double _preBoostRate = 1.0;
  double _boostRate = 2.0;
  PhysicalKeyboardKey? _seekForwardKey;
  Timer? _seekForwardHoldTimer;
  bool _pointerBoosting = false;
  PhysicalKeyboardKey? _compareKey;
  Rect? _lastScheduledRect;
  double? _lastScheduledDpr;
  bool? _lastScheduledVisible;

  late PlatformImeGuard _imeGuard;
  bool _ownsImeGuard = false;
  late ThumbnailPreviewService _thumbnailService;
  bool _ownsThumbnailService = false;
  String? _lastSyncedThumbLocator;
  Duration _lastSyncedThumbDuration = Duration.zero;
  Future<void>? _thumbnailSourceChange;
  Future<void> Function()? _thumbnailBeforeShutdown;
  String? _prewarmedThumbLocator;
  bool _thumbnailExiting = false;
  late final AppLifecycleListener _thumbnailLifecycle;
  late bool _splashDone = widget.startupArgs.isNotEmpty;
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
    _initImeGuard();
    _initThumbnailService();
    _thumbnailLifecycle = AppLifecycleListener(
      onExitRequested: _onThumbnailExitRequested,
      onDetach: () => unawaited(_onThumbnailExitRequested()),
    );
    _listenForThumbnailChanges(widget.controller);
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_syncImeWithFocus);
    _ticker = createTicker(_onTick);
    _syncFrameTicker();
    widget.controller.addListener(_onControllerChanged);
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
      if (mounted && _splashDone) unawaited(_homeCovers.backfillHomeCovers());
    }));
    _syncThumbnailMediaSource();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncImeWithFocus();
    });
  }

  bool _dismissStartupSplash() {
    if (!mounted || _splashDone) return false;
    setState(() => _splashDone = true);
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
    if (oldWidget.controller != widget.controller) {
      final previous = oldWidget.controller;
      final current = widget.controller;
      previous.removeListener(_onControllerChanged);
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
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      _cancelHeldShortcuts();
    }
    if (state == AppLifecycleState.resumed && mounted) {
      final textFocused = _isTextInputFocused();
      final guard = _imeGuard;
      if (guard is Win32ImeGuard) {
        guard.setImeEnabled(textFocused, force: true);
      } else {
        guard.setImeEnabled(textFocused);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(_syncImeWithFocus);
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.displayInfoListenable
        .removeListener(_homeCovers.persistRecentTitle);
    widget.controller.skipSuggestionListenable
        .removeListener(_onSkipSuggestionChanged);
    widget.controller.cancelHoldCompare();
    _osdHideTimer?.cancel();
    _osdVisible.dispose();
    _homeCovers.dispose();
    _seekForwardHoldTimer?.cancel();
    _ticker.dispose();
    _uiFps.dispose();
    _frameClock.dispose();
    _statsOverlayMode.dispose();
    _shellFocusNode.dispose();
    _danmakuFocusNode.dispose();
    _ownedShortcuts?.dispose();
    _ownedAppearance?.dispose();
    if (_ownsImeGuard) {
      _imeGuard.dispose();
    }
    _thumbnailLifecycle.dispose();
    _unlistenForThumbnailChanges(widget.controller);
    _releaseThumbnailService();
    super.dispose();
  }

  void _onControllerChanged() {
    final mediaVisible = widget.controller.mediaVisible;
    final isPlaying = widget.controller.playbackState.isPlaying;
    _homeCovers.syncRecentCover(wasMediaVisible: _lastMediaVisible);
    _homeCovers.persistRecentTitle();
    if (!mediaVisible &&
        _statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      _statsOverlayMode.value = MediaStatsOverlayMode.hidden;
    }
    final visibilityChanged = mediaVisible != _lastMediaVisible;
    if (mediaVisible != _lastMediaVisible || isPlaying != _lastIsPlaying) {
      _lastMediaVisible = mediaVisible;
      _lastIsPlaying = isPlaying;
      if (visibilityChanged) {
        _syncFrameTicker();
        if (!mediaVisible) {
          _cancelHeldShortcuts();
          if (_splashDone) unawaited(_homeCovers.backfillHomeCovers());
        }
      }
      if (mediaVisible && isPlaying) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bumpOsdVisibility();
        });
      }
    }

    if (!mediaVisible && !_osdVisible.value) {
      _osdHideTimer?.cancel();
      _osdVisible.value = true;
    }
    if (!mediaVisible && _queueDrawerOpen) {
      _queueDrawerOpen = false;
      _autoHideLocked = _autoHideLockedBeforeQueue;
    }
    if (!mediaVisible) {
      // Returning home must never carry an auto-hide lock into the next
      // episode. Any lock still held here was taken by a surface that is gone
      // with the stage (OSD hover / popover / search modal), so clearing it is
      // always safe — otherwise the next episode's OSD would stay pinned open.
      _autoHideLocked = false;
      _autoHideLockedBeforeQueue = false;
    }

    final playbackStatus = widget.controller.playbackState.status;
    if (playbackStatus == PlaybackStatus.completed &&
        widget.controller.autoNextEnabled &&
        widget.controller.hasNextLocalEpisode) {
      final completionKey = widget.controller.playbackState.currentUri ??
          widget.controller.currentItem?.locator ??
          '';
      if (_autoAdvancedCompletionKey != completionKey) {
        _autoAdvancedCompletionKey = completionKey;
        unawaited(widget.controller.playNextLocalEpisode(
          silent: true,
          respectSkipNonMainFeature: true,
        ));
      }
    } else if (playbackStatus != PlaybackStatus.completed ||
        !widget.controller.autoNextEnabled) {
      _autoAdvancedCompletionKey = null;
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

  void _listenForThumbnailChanges(VelaPlayerController controller) {
    controller.playbackPreferencesNotifier.addListener(
      _syncThumbnailMediaSource,
    );
    controller.openingMediaNotifier.addListener(_syncThumbnailMediaSource);
    controller.selfUpdate.progress.addListener(_syncThumbnailMediaSource);
    _thumbnailBeforeShutdown ??= _releaseThumbnailsBeforeShutdown;
    controller.selfUpdate.beforeShutdown = _thumbnailBeforeShutdown;
  }

  void _unlistenForThumbnailChanges(VelaPlayerController controller) {
    controller.playbackPreferencesNotifier.removeListener(
      _syncThumbnailMediaSource,
    );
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

    if (locator == null) {
      _prewarmedThumbLocator = null;
    } else if (service is DefaultThumbnailPreviewService &&
        !ctrl.openingMediaNotifier.value.isOpening &&
        _prewarmedThumbLocator != locator) {
      _prewarmedThumbLocator = locator;
      unawaited(service.prewarm());
    }
  }

  Future<void> _openDanmakuSearchDialog() async {
    if (!mounted || _searchDialogOpen || !widget.controller.mediaVisible) return;
    _cancelHeldShortcuts();
    _searchDialogOpen = true;
    // The modal only borrows the lock: whatever held it before (OSD hover or
    // popover) must get it back untouched when the dialog closes.
    final prevAutoHideLocked = _autoHideLocked;
    _autoHideLocked = true;
    _osdHideTimer?.cancel();
    _osdVisible.value = true;
    try {
      await showDialog<bool>(
        context: context,
        // No dimming scrim at all: modal barriers were the only in-app layer
        // capable of darkening the whole window if their transition froze.
        barrierColor: Colors.transparent,
        builder: (ctx) => DanmakuSearchDialog(
          controller: widget.controller,
          initialKeyword: widget.controller.suggestedSearchKeyword,
          guessedEpisodeNumber: widget.controller.currentIdentity?.episodeIndex,
          triggeredAutomatically: widget.controller.lastSearchPromptAuto,
        ),
      );
    } finally {
      _searchDialogOpen = false;
      // Restore the previous holder instead of blindly unlocking, so the queue
      // drawer (another lock holder) is never clobbered; a media close during
      // the modal still ends up unlocked.
      if (!_queueDrawerOpen) {
        _autoHideLocked =
            widget.controller.mediaVisible ? prevAutoHideLocked : false;
      }
      if (mounted) {
        _bumpOsdVisibility();
        _shellFocusNode.requestFocus();
      }
    }
  }

  void _openEpisodeQueue() {
    if (!widget.controller.mediaVisible || _queueDrawerOpen) return;
    _cancelHeldShortcuts();
    // S-01: the drawer owns Escape through its own autofocus scope, so an open
    // OSD popover must be collapsed first instead of stacking two layers.
    _osdPopover.close();
    _dismissTextInput();
    _autoHideLockedBeforeQueue = _autoHideLocked;
    _autoHideLocked = true;
    _osdHideTimer?.cancel();
    setState(() {
      _queueDrawerOpen = true;
      _osdVisible.value = true;
    });
  }

  void _closeEpisodeQueue() {
    if (!_queueDrawerOpen) return;
    setState(() => _queueDrawerOpen = false);
    _autoHideLocked = _autoHideLockedBeforeQueue;
    if (mounted) {
      _bumpOsdVisibility();
      _shellFocusNode.requestFocus();
    }
  }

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
    _cancelHeldShortcuts();
    _osdPopover.close();
    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
      _dismissTextInput();
    }
    _osdHideTimer?.cancel();
    if (_queueDrawerOpen) {
      _queueDrawerOpen = false;
      _autoHideLocked = _autoHideLockedBeforeQueue;
    }
    setState(() {
      _controlCenterOpen = true;
      _controlCenterSection = section;
      _showControlCenterDiagnostics = showDiagnostics;
      _osdVisible.value = true;
    });
  }

  /// Closes the control centre and hands the keyboard back to the shell so the
  /// next Space / arrow key reaches the player again.
  void _closeControlCenter() {
    if (!_controlCenterOpen) return;
    setState(() => _controlCenterOpen = false);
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
    _cancelHeldShortcuts();
    _osdPopover.close();
    if (_queueDrawerOpen) {
      _queueDrawerOpen = false;
      _autoHideLocked = _autoHideLockedBeforeQueue;
    }
    _osdHideTimer?.cancel();
    setState(() {
      _commandPaletteOpen = true;
      _osdVisible.value = true;
    });
  }

  void _closeCommandPalette() {
    if (!_commandPaletteOpen) return;
    setState(() => _commandPaletteOpen = false);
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

  /// Opaque entry ids: `recent:<locator>`, `slot:<slotIndex>`,
  /// `custom-slot:<customSlotId>`, `section:<sectionName>`.
  List<CommandPaletteEntry> _buildCommandPaletteEntries() {
    final ctrl = widget.controller;
    final activeSpec = ctrl.activeSlotSpec;
    return [
      for (final entry in ctrl.recentWatch.take(8))
        CommandPaletteEntry(
          id: 'recent:${entry.locator}',
          kind: CommandPaletteEntryKind.recentWatch,
          title: '继续观看 · ${entry.displayTitle}',
          subtitle: MediaTitleSanitizer.stripDirectory(entry.locator),
          keywords: const ['续播', '最近观看'],
        ),
      for (final slot in ctrl.qualitySlots)
        if (slot.customSlotId case final customId?)
          CommandPaletteEntry(
            id: 'custom-slot:$customId',
            kind: CommandPaletteEntryKind.qualitySlot,
            title: '扩展画质槽 · ${slot.name}',
            subtitle: '自定义槽',
            keywords: ['画质', '扩展槽', '自定义', slot.name],
            isActive: activeSpec.customSlotId == customId,
          )
        else
          CommandPaletteEntry(
            id: 'slot:${slot.slotIndex}',
            kind: CommandPaletteEntryKind.qualitySlot,
            title: '画质槽 S${slot.slotIndex}',
            subtitle: slot.name,
            keywords: const ['画质', '槽位', '切换'],
            isActive:
                activeSpec.customSlotId == null && slot.slotIndex == ctrl.activeSlot,
          ),
      for (final section in ControlCenterSection.values)
        CommandPaletteEntry(
          id: 'section:${section.name}',
          kind: CommandPaletteEntryKind.controlCenterSection,
          title: '设置 · ${section.label}',
          keywords: [section.label],
        ),
    ];
  }

  void _handleCommandPaletteSelected(CommandPaletteEntry entry) {
    final ctrl = widget.controller;
    final id = entry.id;
    if (id.startsWith('recent:')) {
      final locator = id.substring('recent:'.length);
      final recent = ctrl.recentEntryForLocator(locator);
      if (recent != null) unawaited(ctrl.openRecentEntry(recent));
    } else if (id.startsWith('custom-slot:')) {
      final customId = id.substring('custom-slot:'.length);
      if (customId.isNotEmpty) unawaited(ctrl.selectCustomSlot(customId));
    } else if (id.startsWith('slot:')) {
      final index = int.tryParse(id.substring('slot:'.length));
      if (index != null) unawaited(ctrl.switchQualitySlot(index));
    } else if (id.startsWith('section:')) {
      final name = id.substring('section:'.length);
      for (final section in ControlCenterSection.values) {
        if (section.name == name) {
          _openControlCenter(section);
          break;
        }
      }
    }
  }

  Future<VelaProfileTransferResult?> _exportProfile() async {
    final service = widget.profileBackupService ?? VelaProfileBackupService();
    String? path;
    final picker = widget.profileExportPicker;
    if (picker != null) {
      path = await picker();
    } else {
      final location = await getSaveLocation(
        suggestedName: 'vela-profile.vela-profile',
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(label: 'Vela 配置文件', extensions: <String>['vela-profile']),
        ],
      );
      path = location?.path;
    }
    if (path == null) return null;
    return service.exportToFile(File(path));
  }

  Future<VelaProfileTransferResult?> _importProfile() async {
    final service = widget.profileBackupService ?? VelaProfileBackupService();
    String? path;
    final picker = widget.profileImportPicker;
    if (picker != null) {
      path = await picker();
    } else {
      final file = await openFile(
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(label: 'Vela 配置文件', extensions: <String>['vela-profile']),
        ],
      );
      path = file?.path;
    }
    if (path == null) return null;
    final result = await service.importFromFile(File(path));
    if (result.success && result.needsReload) {
      // Hot refresh every persisted layer without restarting the app.
      await _appearance.reload();
      await _shortcuts.reload();
      await widget.controller.reloadAfterProfileImport();
    }
    return result;
  }

  void _syncFrameTicker() {
    if (widget.controller.mediaVisible == _ticker.isActive) return;
    if (widget.controller.mediaVisible) {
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
    if (_autoHideLocked || !widget.controller.mediaVisible) {
      return;
    }
    _osdHideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _autoHideLocked) {
        return;
      }
      _osdVisible.value = false;
    });
  }

  void _startSpeedBoost() {
    if (_speedBoosting) return;
    // Speed lock engaged (enhancement active, not allowed): long-press
    // boost must not take effect at all.
    if (widget.controller.speedLocked) return;
    _preBoostRate = widget.controller.playbackState.rate;
    final preferred =
        widget.controller.playbackPreferencesNotifier.value.holdBoostRate;
    _boostRate = _preBoostRate < preferred ? preferred : _preBoostRate;
    if (_boostRate != _preBoostRate) {
      unawaited(widget.controller.setRate(_boostRate));
    }
    setState(() => _speedBoosting = true);
  }

  void _endSpeedBoost() {
    if (!_speedBoosting) return;
    setState(() => _speedBoosting = false);
    // controller.setRate clamps through the speed-lock gate, so a stale
    // `_preBoostRate > 1x` can never be poured back while locked.
    unawaited(widget.controller.setRate(_preBoostRate));
  }

  void _beginSeekForwardHold(PhysicalKeyboardKey key) {
    if (_seekForwardKey != null) return;
    _seekForwardKey = key;
    _seekForwardHoldTimer = Timer(const Duration(milliseconds: 250), () {
      _seekForwardHoldTimer = null;
      _startSpeedBoost();
    });
  }

  void _releaseSeekForwardHold({required bool allowTap}) {
    final tapped = _seekForwardHoldTimer != null;
    _seekForwardHoldTimer?.cancel();
    _seekForwardHoldTimer = null;
    _seekForwardKey = null;
    if (!_pointerBoosting) _endSpeedBoost();
    if (allowTap && tapped) {
      unawaited(widget.controller.seekBy(const Duration(seconds: 5)));
      _bumpOsdVisibility();
    }
  }

  void _releasePointerBoost() {
    _pointerBoosting = false;
    if (_seekForwardKey == null || _seekForwardHoldTimer != null) {
      _endSpeedBoost();
    }
  }

  void _cancelHeldShortcuts() {
    _compareKey = null;
    widget.controller.cancelHoldCompare();
    _pointerBoosting = false;
    _releaseSeekForwardHold(allowTap: false);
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
    if (textInputFocused) _cancelHeldShortcuts();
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
  }

  static bool _matchesKey(
    KeyEvent event,
    LogicalKeyboardKey logical,
    PhysicalKeyboardKey physical,
  ) =>
      event.logicalKey == logical || event.physicalKey == physical;

  KeyEventResult _handleEscape(bool textInputFocused) {
    // S-01 Esc ladder gains a new top rung: an open command palette always
    // closes first and must never cascade into the centre / stats / fullscreen
    // rungs below it.
    if (_commandPaletteOpen) {
      _closeCommandPalette();
      return KeyEventResult.handled;
    }
    if (_controlCenterOpen) {
      if (textInputFocused) {
        FocusManager.instance.primaryFocus?.unfocus();
        unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
        _imeGuard.setImeEnabled(false);
      } else {
        _closeControlCenter();
      }
    } else if (_osdPopover.isOpen) {
      _osdPopover.close();
      if (textInputFocused && !_danmakuFocusNode.hasFocus) {
        _dismissTextInput();
      }
    } else if (_danmakuFocusNode.hasFocus || textInputFocused) {
      _dismissTextInput();
    } else if (_queueDrawerOpen) {
      _closeEpisodeQueue();
    } else if (_statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      _statsOverlayMode.value = MediaStatsOverlayMode.hidden;
    } else if (widget.controller.windowState.isFullscreen) {
      unawaited(widget.controller.toggleFullscreen());
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final ctrl = widget.controller;
    final key = event.physicalKey;
    final textInputFocused = _isTextInputFocused();
    final editing = _danmakuFocusNode.hasFocus || textInputFocused;

    // The key that started a hold also ends it. Its modifiers or binding may
    // have changed while it was pressed.
    if (event is KeyUpEvent) {
      if (key == _compareKey) {
        _compareKey = null;
        if (event.synthesized) {
          ctrl.cancelHoldCompare();
        } else {
          ctrl.handleHoldCompareKeyUp();
        }
        return KeyEventResult.handled;
      }
      if (key == _seekForwardKey) {
        _releaseSeekForwardHold(
          allowTap: !event.synthesized && !editing && !_controlCenterOpen &&
              !_queueDrawerOpen && !_searchDialogOpen && ctrl.mediaVisible,
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent || event.synthesized) {
      return KeyEventResult.ignored;
    }

    if (_matchesKey(
      event,
      LogicalKeyboardKey.escape,
      PhysicalKeyboardKey.escape,
    )) {
      return _handleEscape(textInputFocused);
    }
    // While the palette is open every other key belongs to its search field
    // and list — except a genuine Ctrl+K toggle-off. No playback shortcut may
    // leak through this rung.
    if (_commandPaletteOpen) {
      if (_shortcuts.resolveKeyEvent(event) ==
          ShortcutAction.openCommandPalette) {
        _toggleCommandPalette();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_searchDialogOpen) return KeyEventResult.ignored;

    final statsOpen = _statsOverlayMode.value != MediaStatsOverlayMode.hidden;
    final action = _shortcuts.resolveKeyEvent(
      event,
      filter: (action) => switch (action) {
        ShortcutAction.statsPagePrev || ShortcutAction.statsPageNext => statsOpen,
        _ => true,
      },
    );
    if (action == null) return KeyEventResult.ignored;
    // Preserve the shell fallback when the OSD capsule still has focus
    // underneath the control centre. Editable panes own their own input.
    final diagnosticsOverOsdInput = _controlCenterOpen && _danmakuFocusNode.hasFocus;
    if (editing && !diagnosticsOverOsdInput) return KeyEventResult.ignored;
    if (_controlCenterOpen &&
        action != ShortcutAction.openDiagnostics &&
        action != ShortcutAction.openCommandPalette) {
      return KeyEventResult.ignored;
    }
    if (!ctrl.mediaVisible &&
        action.qualitySlotIndex == null &&
        action != ShortcutAction.openDiagnostics &&
        action != ShortcutAction.toggleFullscreen &&
        action != ShortcutAction.openCommandPalette) {
      return KeyEventResult.ignored;
    }

    switch (action) {
      case ShortcutAction.togglePlayPause:
        unawaited(ctrl.togglePlayPause());
        _bumpOsdVisibility();
      case ShortcutAction.seekBackward:
        unawaited(ctrl.seekBy(const Duration(seconds: -5)));
        _bumpOsdVisibility();
      case ShortcutAction.seekForward:
        if (!_queueDrawerOpen) _beginSeekForwardHold(key);
        _bumpOsdVisibility();
      case ShortcutAction.volumeUp:
        unawaited(ctrl.setVolume(ctrl.playbackState.volume + 5));
        _bumpOsdVisibility();
      case ShortcutAction.volumeDown:
        unawaited(ctrl.setVolume(ctrl.playbackState.volume - 5));
        _bumpOsdVisibility();
      case ShortcutAction.toggleMute:
        unawaited(ctrl.toggleMute());
        _bumpOsdVisibility();
      case ShortcutAction.speedUp:
        unawaited(ctrl.stepSpeed(faster: true));
      case ShortcutAction.speedDown:
        unawaited(ctrl.stepSpeed(faster: false));
      case ShortcutAction.speedReset:
        unawaited(ctrl.resetSpeed());
      case ShortcutAction.frameStepForward:
        unawaited(ctrl.stepFrame(forward: true));
      case ShortcutAction.frameStepBackward:
        unawaited(ctrl.stepFrame(forward: false));
      case ShortcutAction.cycleQualitySlot:
        unawaited(ctrl.cycleQualitySlot());
      case ShortcutAction.holdCompareOriginal:
        if (_compareKey == null && !_queueDrawerOpen) {
          _compareKey = key;
          ctrl.handleHoldCompareKeyDown();
        }
      case ShortcutAction.cycleAudioTrack:
        unawaited(ctrl.cycleAudioTrack());
      case ShortcutAction.cycleSubtitleTrack:
        unawaited(ctrl.cycleSubtitleTrack());
      case ShortcutAction.previousChapter:
        unawaited(ctrl.previousChapter());
      case ShortcutAction.nextChapter:
        unawaited(ctrl.nextChapter());
      case ShortcutAction.skipChapterSegment:
        unawaited(ctrl.skipCurrentChapterSegment());
      case ShortcutAction.takeScreenshot:
        unawaited(ctrl.captureScreenshot());
      case ShortcutAction.subDelayDecrease:
        unawaited(ctrl.adjustSubDelay(-0.1));
      case ShortcutAction.subDelayIncrease:
        unawaited(ctrl.adjustSubDelay(0.1));
      case ShortcutAction.audioDelayDecrease:
        unawaited(ctrl.adjustAudioDelay(-0.05));
      case ShortcutAction.audioDelayIncrease:
        unawaited(ctrl.adjustAudioDelay(0.05));
      case ShortcutAction.toggleStats:
        _toggleStats(key);
      case ShortcutAction.statsPagePrev:
        _statsOverlayKey.currentState?.cyclePage(-1);
      case ShortcutAction.statsPageNext:
        _statsOverlayKey.currentState?.cyclePage(1);
      case ShortcutAction.toggleDanmaku:
        ctrl.toggleDanmakuVisible();
        _bumpOsdVisibility();
      case ShortcutAction.jumpToNextDanmakuBurst:
        unawaited(ctrl.jumpToNextDanmakuBurst());
        _bumpOsdVisibility();
      case ShortcutAction.openDanmakuSearch:
        _osdPopover.close();
        ctrl.openManualDanmakuSearch();
      case ShortcutAction.toggleFullscreen:
        unawaited(ctrl.toggleFullscreen());
        _bumpOsdVisibility();
      case ShortcutAction.openDiagnostics:
        _toggleDiagnosticsCenter();
      case ShortcutAction.openCommandPalette:
        _toggleCommandPalette();
      case ShortcutAction.emergencyPassthrough:
      case ShortcutAction.switchQualitySlot1:
      case ShortcutAction.switchQualitySlot2:
      case ShortcutAction.switchQualitySlot3:
      case ShortcutAction.switchQualitySlot4:
      case ShortcutAction.switchQualitySlot5:
      case ShortcutAction.switchQualitySlot6:
      case ShortcutAction.switchQualitySlot7:
      case ShortcutAction.switchQualitySlot8:
      case ShortcutAction.switchQualitySlot9:
        unawaited(ctrl.switchQualitySlot(action.qualitySlotIndex!));
    }
    return KeyEventResult.handled;
  }

  void _toggleStats(PhysicalKeyboardKey key) {
    // The primary binding (I by default) toggles temporary stats. The
    // secondary binding (T by default) toggles pinned stats.
    final keyboard = HardwareKeyboard.instance;
    final chord = ShortcutChord(
      usbHidUsage: key.usbHidUsage,
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      meta: keyboard.isMetaPressed,
    );
    final binding = _shortcuts.config.bindingFor(ShortcutAction.toggleStats);
    final mode = _statsOverlayMode.value;
    if (binding.secondary == chord) {
      _statsOverlayMode.value = mode == MediaStatsOverlayMode.pinned
          ? MediaStatsOverlayMode.hidden
          : MediaStatsOverlayMode.pinned;
    } else {
      _statsOverlayMode.value = mode == MediaStatsOverlayMode.hidden
          ? MediaStatsOverlayMode.temporary
          : MediaStatsOverlayMode.hidden;
    }
  }

  void _handleStagePointerSignal(PointerSignalEvent event) {
    final ctrl = widget.controller;
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dy == 0 ||
        !ctrl.mediaVisible ||
        _controlCenterOpen ||
        _commandPaletteOpen ||
        _queueDrawerOpen ||
        _searchDialogOpen ||
        _osdPopover.isOpen ||
        _statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      return;
    }
    final action = _shortcuts.config.mouseWheelAction;
    if (action == MouseWheelAction.none) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final delta = event.scrollDelta.dy < 0 ? 5 : -5;
      switch (action) {
        case MouseWheelAction.volume:
          unawaited(ctrl.setVolume(ctrl.playbackState.volume + delta));
        case MouseWheelAction.seek:
          unawaited(ctrl.seekBy(Duration(seconds: delta)));
        case MouseWheelAction.none:
          return;
      }
      _bumpOsdVisibility();
    });
  }

  void _handleStageDoubleTap() {
    final ctrl = widget.controller;
    if (ctrl.windowState.isPip) {
      unawaited(ctrl.togglePictureInPicture());
    } else {
      switch (_shortcuts.config.mouseDoubleClickAction) {
        case MouseDoubleClickAction.toggleFullscreen:
          unawaited(ctrl.toggleFullscreen());
        case MouseDoubleClickAction.togglePlayPause:
          unawaited(ctrl.togglePlayPause());
        case MouseDoubleClickAction.none:
          return;
      }
    }
    _bumpOsdVisibility();
  }

  @override
  Widget build(BuildContext context) {
    if (context.getInheritedWidgetOfExactType<VelaAppearanceScope>() != null) {
      return _buildShell();
    }
    return ValueListenableBuilder<AppearancePreferences>(
      valueListenable: _appearance.preferencesListenable,
      child: _buildShell(),
      builder: (context, appearance, child) => VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(appearance),
        child: child!,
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
          onKeyEvent: _handleKeyEvent,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Positioned.fill(child: _buildStage(ctrl)),
                Positioned.fill(
                  child: PlaybackLoadingOverlay(
                    openingMediaNotifier: ctrl.openingMediaNotifier,
                  ),
                ),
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
                            key: const ValueKey<String>('shell-title-bar-opacity'),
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
                // Centered split control centre (M5a). Mounted above the whole
                // stage/title bar instead of the old right-hand drawers; it
                // owns its own focus scope and is the single settings entry.
                if (_controlCenterOpen)
                  Positioned.fill(
                    child: ControlCenterOverlay(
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
                if (_commandPaletteOpen)
                  Positioned.fill(
                    child: CommandPaletteOverlay(
                      entries: _buildCommandPaletteEntries(),
                      onSelected: _handleCommandPaletteSelected,
                      onClose: _closeCommandPalette,
                    ),
                  ),
                Positioned(
                  top: 56,
                  left: 18,
                  child: ValueListenableBuilder<VelaToastMessage?>(
                    valueListenable: ctrl.toastListenable,
                    builder: (context, toast, _) => VelaLeftSlideToast(toast: toast),
                  ),
                ),
                if (!_splashDone)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: VelaStartupSplash(
                        skip: widget.startupArgs.isNotEmpty || ctrl.mediaVisible,
                        destinationKey: _homeBrandMarkKey,
                        prepareHome: (context) =>
                            _homeCovers.prepareStartupCovers(
                              context,
                              startupSetup: _startupSetup,
                              splashDone: () => _splashDone,
                            ),
                        onFinished: () => unawaited(_finishStartupSplash()),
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
        if (!ctrl.mediaVisible) {
          return HomeLandingSlot(
            controller: ctrl,
            appearance: _appearance.preferencesListenable,
            thumbnails: _homeCovers.thumbnails,
            ambientTintArgb: _homeCovers.ambientTintArgb,
            brandMarkKey: _homeBrandMarkKey,
            hideBrandMark: !_splashDone,
            onOpenControlCenter: () =>
                _openControlCenter(ControlCenterSection.playback),
          );
        }

        final state = ctrl.playbackState;
        final endState = ctrl.playbackEndState;
        final completed = endState != null;
        final hasNextEpisode = endState?.canAutoAdvance ?? false;
        final autoAdvance = ctrl.autoNextEnabled && hasNextEpisode;
        final showEndPage = completed && !autoAdvance;

        return MouseRegion(
          onHover: (_) => _bumpOsdVisibility(),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // Pure alpha=0 cutout revealing Plan B Win32 Vulkan VideoHostWindow.
              Positioned.fill(
                child: Listener(
                  onPointerSignal: _handleStagePointerSignal,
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
                    onDoubleTap: _handleStageDoubleTap,
                    onLongPressStart: (_) {
                      if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
                        return;
                      }
                      _shellFocusNode.requestFocus();
                      _pointerBoosting = true;
                      _startSpeedBoost();
                      _bumpOsdVisibility();
                    },
                    onLongPressEnd: (_) => _releasePointerBoost(),
                    onLongPressCancel: _releasePointerBoost,
                    // Keep the Plan B cutout transparent across fullscreen.
                    child: const ColoredBox(
                      key: ValueKey<String>('plan-b-stage-cutout'),
                      color: Color(0x01000000),
                    ),
                  ),
                ),
              ),
              IgnorePointer(
                child: DanmakuCanvasOverlay(
                  repaintListenable: _frameClock,
                  pipeline: ctrl.danmakuPipeline,
                  positionProvider: () => ctrl.interpolatedPosition,
                  visible: ctrl.danmakuVisible && !ctrl.usesMpvDanmaku,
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
                  topPadding: ctrl.windowState.isFullscreen ? 12.0 : 28.0,
                  maxVisibleLanes: ctrl.danmakuPipeline is VelaDanmakuPipeline
                      ? (ctrl.danmakuPipeline as VelaDanmakuPipeline)
                          .filterConfig
                          .maxVisibleLanes
                      : 12,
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
                      child: _speedBoosting ? _SpeedBoostBadge(_boostRate) : null,
                      builder: (context, compare, boostBadge) =>
                          compare.isComparing
                              ? const _SpeedBoostBadge.original()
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
                      _autoHideLocked = locked;
                      if (!locked) _bumpOsdVisibility();
                    },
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
                  child: _PausedBadge(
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
      },
    );
  }
}

class _PausedBadge extends StatefulWidget {
  const _PausedBadge({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  State<_PausedBadge> createState() => _PausedBadgeState();
}

class _PausedBadgeState extends State<_PausedBadge> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.85 + 0.15 * t, child: child),
        );
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedScale(
            scale: _hovered ? 1.05 : 1.0,
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: _hovered ? 1.0 : 0.9,
              duration: const Duration(milliseconds: 140),
              child: const SizedBox(
                width: 58,
                height: 56,
                child: CustomPaint(painter: _PauseTvWatermarkPainter()),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A TV-shaped pause watermark (rounded body, two antennae, rounded play
/// cutout). Deliberately shaped differently from Bililili's mascot logo.
class _PauseTvWatermarkPainter extends CustomPainter {
  const _PauseTvWatermarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final body = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(w * 0.03, h * 0.26, w * 0.94, h * 0.70),
          Radius.circular(h * 0.15),
        ),
      );

    final cx = w * 0.52;
    final cy = h * 0.61;
    final half = h * 0.18;
    final play = Path()
      ..moveTo(cx - half * 0.72, cy - half)
      ..quadraticBezierTo(
        cx - half * 0.95,
        cy - half * 1.02,
        cx - half * 0.38,
        cy - half * 0.72,
      )
      ..lineTo(cx + half * 0.92, cy - half * 0.10)
      ..quadraticBezierTo(cx + half * 1.12, cy, cx + half * 0.92, cy + half * 0.10)
      ..lineTo(cx - half * 0.38, cy + half * 0.72)
      ..quadraticBezierTo(
        cx - half * 0.95,
        cy + half * 1.02,
        cx - half * 0.72,
        cy + half,
      )
      ..close();
    final shape = Path.combine(PathOperation.difference, body, play);

    final antennaLeft = <Offset>[
      Offset(w * 0.40, h * 0.26),
      Offset(w * 0.30, h * 0.05),
    ];
    final antennaRight = <Offset>[
      Offset(w * 0.62, h * 0.26),
      Offset(w * 0.71, h * 0.02),
    ];
    final antennaLeftPath = Path()..addPolygon(antennaLeft, false);
    final antennaRightPath = Path()..addPolygon(antennaRight, false);
    final strokeWidth = h * 0.062;

    final shadowFill = Paint()
      ..color = const Color(0x59000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final shadowStroke = Paint()
      ..color = const Color(0x59000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    final whiteFill = Paint()..color = const Color(0xF7FFFFFF);
    final whiteStroke = Paint()
      ..color = const Color(0xF7FFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.save();
    canvas.translate(0, 2.2);
    canvas.drawPath(shape, shadowFill);
    canvas.drawPath(antennaLeftPath, shadowStroke);
    canvas.drawPath(antennaRightPath, shadowStroke);
    canvas.restore();

    canvas.drawPath(shape, whiteFill);
    canvas.drawPath(antennaLeftPath, whiteStroke);
    canvas.drawPath(antennaRightPath, whiteStroke);
  }

  @override
  bool shouldRepaint(covariant _PauseTvWatermarkPainter oldDelegate) => false;
}

class _SpeedBoostBadge extends StatelessWidget {
  const _SpeedBoostBadge(double rate) : boostRate = rate;
  const _SpeedBoostBadge.original() : boostRate = null;

  final double? boostRate;

  @override
  Widget build(BuildContext context) {
    final rate = boostRate;
    final rateLabel = rate != null && rate == rate.truncateToDouble()
        ? rate.toInt().toString()
        : '$rate';
    final tokens = VelaAppearanceScope.of(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: tokens.effectiveDuration(const Duration(milliseconds: 160)),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.9 + 0.1 * t, child: child),
        );
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xCC101218),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x33FFFFFF)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              rate == null
                  ? Icons.compare_rounded
                  : Icons.keyboard_double_arrow_right_rounded,
              size: 16,
              color: tokens.accentColor,
            ),
            const SizedBox(width: 4),
            Text(
              rate == null ? '原画对比中 (S0)' : '${rateLabel}x 快进中',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
