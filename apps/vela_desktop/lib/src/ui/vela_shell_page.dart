import 'dart:async';
import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart'
    show DisplayTitleSource, MediaItem, MediaSourceKind, PlaybackStatus;

import '../app/vela_player_controller.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/local_file_media_source_provider.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/libmpv_thumbnail_worker.dart';
import '../playback/thumbnail_preview_service.dart';
import '../playback/win32_ime_guard.dart';
import 'control_center/control_center.dart';
import 'custom_title_bar.dart';
import 'danmaku_canvas_overlay.dart';
import 'danmaku_search_dialog.dart';
import 'empty_stage_home.dart';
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
  });

  final VelaPlayerController controller;
  final List<String> startupArgs;
  final PlatformImeGuard? imeGuard;
  final ThumbnailPreviewService? thumbnailService;
  final RecentThumbCache? recentThumbCache;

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
  Duration _lastTick = Duration.zero;
  double _fpsWindow = 0.0;
  int _fpsFrames = 0;

  Timer? _osdHideTimer;
  bool _osdVisible = true;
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
  ControlCenterSection _controlCenterSection = ControlCenterSection.playback;
  bool _showControlCenterDiagnostics = false;
  bool _autoHideLockedBeforeQueue = false;
  String? _autoAdvancedCompletionKey;
  bool _speedBoosting = false;
  double _preBoostRate = 1.0;
  DateTime? _arrowRightDownAt;
  Rect? _lastScheduledRect;
  double? _lastScheduledDpr;
  bool? _lastScheduledVisible;

  late PlatformImeGuard _imeGuard;
  bool _ownsImeGuard = false;
  late ThumbnailPreviewService _thumbnailService;
  bool _ownsThumbnailService = false;
  String? _lastSyncedThumbLocator;
  Duration _lastSyncedThumbDuration = Duration.zero;
  late bool _splashDone = widget.startupArgs.isNotEmpty;
  late final Future<void> _startupSetup;
  late final _recentThumbCache = widget.recentThumbCache ?? RecentThumbCache();
  late final _thumbnailLibmpvPath =
      widget.controller.runtimeConfig.resolveLibmpvPath();
  Map<String, File> _homeThumbnails = const {};
  final _preparedThumbnails = <String, File>{};
  Future<void> _coverJobs = Future<void>.value();
  MediaItem? _coverItem;
  RecentWatchEntry? _coverEntry;
  Duration _coverPosition = Duration.zero;
  String? _coverRequestedKey;
  bool _coverFailed = false;
  ({String normalizedLocator, int? subjectId, String chineseTitle})?
      _matchedRecentTitle;

  @override
  void initState() {
    super.initState();
    _initImeGuard();
    _initThumbnailService();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addListener(_syncImeWithFocus);
    _ticker = createTicker(_onTick)..start();
    widget.controller.addListener(_onControllerChanged);
    widget.controller.displayInfoListenable.addListener(_persistRecentTitle);
    unawaited(widget.controller.loadPlaybackUiSettings());
    _startupSetup = widget.controller.initialize(
      startupArgs: widget.startupArgs,
      dismissEmptyStartup: _dismissStartupSplash,
    );
    unawaited(_startupSetup);
    _syncThumbnailMediaSource();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncImeWithFocus();
    });
  }

  Future<void> _prepareStartupCovers(BuildContext splashContext) async {
    const budget = Duration(milliseconds: 450);
    final watch = Stopwatch()..start();
    final historyReady = await _startupSetup
        .then((_) => true)
        .timeout(budget, onTimeout: () => false);
    if (!historyReady || !splashContext.mounted || _splashDone) return;
    final covers = await _recentThumbCache.precacheTopEntries(
      splashContext,
      widget.controller.historyStore.seriesEntries,
      timeout: budget - watch.elapsed,
    );
    if (!mounted || _splashDone) return;
    _preparedThumbnails.addAll(covers);
    setState(() => _homeThumbnails = covers);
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
    if (mounted) await widget.controller.ensureBackendWarmedUp();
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
    if (oldWidget.imeGuard != widget.imeGuard) {
      if (_ownsImeGuard) {
        _imeGuard.dispose();
      }
      _initImeGuard();
      _syncImeWithFocus();
    }
    if (oldWidget.thumbnailService != widget.thumbnailService) {
      if (_ownsThumbnailService) {
        unawaited(_thumbnailService.dispose());
      }
      _initThumbnailService();
      _lastSyncedThumbLocator = null;
      _lastSyncedThumbDuration = Duration.zero;
      _syncThumbnailMediaSource();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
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
    widget.controller.displayInfoListenable.removeListener(_persistRecentTitle);
    _osdHideTimer?.cancel();
    _ticker.dispose();
    _uiFps.dispose();
    _frameClock.dispose();
    _statsOverlayMode.dispose();
    _shellFocusNode.dispose();
    _danmakuFocusNode.dispose();
    if (_ownsImeGuard) {
      _imeGuard.dispose();
    }
    if (_ownsThumbnailService) {
      unawaited(_thumbnailService.dispose());
    }
    super.dispose();
  }

  void _onControllerChanged() {
    final mediaVisible = widget.controller.mediaVisible;
    final isPlaying = widget.controller.playbackState.isPlaying;
    _syncRecentCover();
    _persistRecentTitle();
    if (!mediaVisible &&
        _statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
      _statsOverlayMode.value = MediaStatsOverlayMode.hidden;
    }
    if (!mediaVisible && _speedBoosting) {
      _arrowRightDownAt = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _endSpeedBoost();
      });
    }
    if (mediaVisible != _lastMediaVisible || isPlaying != _lastIsPlaying) {
      _lastMediaVisible = mediaVisible;
      _lastIsPlaying = isPlaying;
      if (mediaVisible && isPlaying) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _bumpOsdVisibility();
        });
      }
    }

    if (!mediaVisible && !_osdVisible) {
      _osdHideTimer?.cancel();
      _osdVisible = true;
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
        unawaited(widget.controller.playNextLocalEpisode(silent: true));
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

  static String _normalizeTitleLocator(String locator) =>
      locator.trim().replaceAll('\\', '/').toLowerCase();

  ({int? subjectId, String chineseTitle})? _resolveMatchedRecentTitle(
    VelaPlayerController ctrl,
    String locator, {
    String? episodeKey,
  }) {
    final normalized = _normalizeTitleLocator(locator);
    final info = ctrl.displayInfoListenable.value;
    final currentLocator = ctrl.currentItem?.locator;
    final isCurrentItem = currentLocator != null &&
        _normalizeTitleLocator(currentLocator) == normalized;

    final candidates = <String?>[
      if (episodeKey != null && episodeKey.isNotEmpty) episodeKey,
      if (isCurrentItem) ctrl.currentIdentity?.episodeKey,
      ctrl.displayIdentityKeyFor(locator),
      normalized,
    ];

    for (final key in candidates) {
      if (key == null || key.isEmpty) continue;
      final display = info[key];
      if (display != null &&
          display.source == DisplayTitleSource.bangumiMatched &&
          display.primaryTitle.trim().isNotEmpty) {
        _matchedRecentTitle = (
          normalizedLocator: normalized,
          subjectId: display.bangumiSubjectId,
          chineseTitle: display.primaryTitle,
        );
        return (
          subjectId: display.bangumiSubjectId,
          chineseTitle: display.primaryTitle,
        );
      }
    }

    final cached = _matchedRecentTitle;
    if (cached != null && cached.normalizedLocator == normalized) {
      return (subjectId: cached.subjectId, chineseTitle: cached.chineseTitle);
    }
    return null;
  }

  void _persistRecentTitle({String? locator, String? episodeKey}) {
    final ctrl = widget.controller;
    final targetLocator =
        locator ?? (ctrl.mediaVisible ? ctrl.currentItem?.locator : null);
    if (targetLocator == null || targetLocator.trim().isEmpty) return;
    final entry = ctrl.recentEntryForLocator(targetLocator);
    // Capture any active Bangumi match even before historyStore inserts the
    // entry so closing/switching episodes never drops a fast match.
    final matched = _resolveMatchedRecentTitle(
      ctrl,
      targetLocator,
      episodeKey: episodeKey ?? entry?.episodeKey,
    );
    if (entry == null || matched == null) return;
    if (entry.bangumiSubjectId == matched.subjectId &&
        entry.bangumiChineseTitle == matched.chineseTitle) {
      return;
    }
    unawaited(ctrl.historyStore.updateRecentMetadata(
      targetLocator,
      bangumiSubjectId: matched.subjectId,
      bangumiChineseTitle: matched.chineseTitle,
    ));
  }

  void _syncRecentCover() {
    final ctrl = widget.controller;
    final item = ctrl.mediaVisible ? ctrl.currentItem : null;
    if (!identical(_coverItem, item)) {
      final previous = _coverEntry;
      final previousItem = _coverItem;
      if (previousItem != null) {
        _persistRecentTitle(
          locator: previousItem.locator,
          episodeKey: previous?.episodeKey,
        );
      }
      if (previous != null) {
        _requestRecentCover(previous, _coverPosition, onExit: true);
      }
      if (item == null ||
          (previousItem != null &&
              _normalizeTitleLocator(previousItem.locator) !=
                  _normalizeTitleLocator(item.locator))) {
        _matchedRecentTitle = null;
      }
      _coverItem = item;
      _coverEntry = null;
      _coverRequestedKey = null;
      _coverFailed = false;
      if (item == null) {
        _homeThumbnails = Map.unmodifiable(_preparedThumbnails);
      } else if (!_lastMediaVisible) {
        unawaited(_preparePlaybackCovers());
      }
    }
    if (item == null || item.kind != MediaSourceKind.localFile) return;

    _persistRecentTitle(locator: item.locator);
    final state = ctrl.playbackState;
    if (state.currentUri != item.locator ||
        state.duration <= Duration.zero ||
        (state.status != PlaybackStatus.playing &&
            state.status != PlaybackStatus.paused &&
            state.status != PlaybackStatus.completed)) {
      return;
    }
    final entry = ctrl.recentEntryForLocator(item.locator);
    if (entry == null) return;

    // Keep a safe position for close or episode switches, when the backend may
    // already have moved on. Avoid very late frames and seek-before-EOF races.
    final safeEnd = state.duration ~/ 2;
    const coverLimit = Duration(seconds: 30);
    final limit = safeEnd < coverLimit ? safeEnd : coverLimit;
    final position = state.position > limit ? limit : state.position;
    if (_coverEntry?.partialHash16Mb != entry.partialHash16Mb) {
      _coverRequestedKey = null;
      _coverFailed = false;
    }
    _coverEntry = entry;
    _coverPosition = position == Duration.zero && safeEnd > const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : position;
    if (_coverRequestedKey == null &&
        state.isPlaying && state.position > const Duration(seconds: 3)) {
      _requestRecentCover(entry, _coverPosition);
    }
  }

  Future<void> _preparePlaybackCovers() async {
    final covers = await _recentThumbCache.precacheTopEntries(
      context,
      widget.controller.historyStore.seriesEntries,
    );
    if (mounted) _preparedThumbnails.addAll(covers);
  }

  void _requestRecentCover(
    RecentWatchEntry entry,
    Duration position, {
    bool onExit = false,
  }) {
    final key = entry.thumbnailKey ?? entry.thumbnailSourceKey;
    if (_coverRequestedKey == key && !(onExit && _coverFailed)) return;
    _coverRequestedKey = key;
    final ctrl = widget.controller;
    final matchedTitle = _resolveMatchedRecentTitle(
      ctrl,
      entry.locator,
      episodeKey: entry.episodeKey,
    );
    _persistRecentTitle(locator: entry.locator, episodeKey: entry.episodeKey);
    final libmpvPath = _thumbnailLibmpvPath;
    if (libmpvPath == null) return;
    _coverJobs = _coverJobs.then((_) async {
      final file = await _recentThumbCache.store(
        key,
        (path) => LibmpvThumbnailFrameDecoder.writeRecentCoverJpeg(
          libmpvPath: libmpvPath,
          locator: entry.locator,
          position: position,
          temporaryPath: path,
        ),
      );
      if (file == null) {
        if (_coverEntry?.locator == entry.locator && _coverRequestedKey == key) {
          _coverFailed = true;
        }
        return;
      }
      final currentEntry = ctrl.recentEntryForLocator(entry.locator);
      await ctrl.historyStore.updateRecentMetadata(
        entry.locator,
        expectedThumbnailSourceKey: entry.thumbnailSourceKey,
        thumbnailKey: key,
        bangumiSubjectId:
            currentEntry?.bangumiSubjectId ?? matchedTitle?.subjectId,
        bangumiChineseTitle:
            currentEntry?.bangumiChineseTitle ?? matchedTitle?.chineseTitle,
      );
      if (!mounted) return;
      final latest = ctrl.recentEntryForLocator(entry.locator);
      if (latest?.thumbnailKey != key) return;
      final covers = await _recentThumbCache.precacheTopEntries(context, [latest!]);
      if (!mounted) return;
      _preparedThumbnails.addAll(covers);
      if (_preparedThumbnails.length > _recentThumbCache.maxEntries) {
        _preparedThumbnails.remove(_preparedThumbnails.keys.first);
      }
    });
  }

  void _syncThumbnailMediaSource() {
    final ctrl = widget.controller;
    final enabled = ctrl.playbackPreferencesNotifier.value.seekThumbnailPreviewEnabled;
    final service = _thumbnailService;
    if (service is DefaultThumbnailPreviewService) service.setEnabled(enabled);
    final locator = enabled && ctrl.mediaVisible ? ctrl.currentItem?.locator : null;
    final duration =
        locator != null ? ctrl.playbackState.duration : Duration.zero;
    if (_lastSyncedThumbLocator == locator &&
        _lastSyncedThumbDuration == duration) {
      return;
    }
    _lastSyncedThumbLocator = locator;
    _lastSyncedThumbDuration = duration;
    unawaited(_thumbnailService.setMediaSource(locator, duration: duration));
  }

  Future<void> _openDanmakuSearchDialog() async {
    if (!mounted || _searchDialogOpen || !widget.controller.mediaVisible) return;
    _searchDialogOpen = true;
    // The modal only borrows the lock: whatever held it before (OSD hover or
    // popover) must get it back untouched when the dialog closes.
    final prevAutoHideLocked = _autoHideLocked;
    _autoHideLocked = true;
    _osdHideTimer?.cancel();
    if (!_osdVisible) {
      setState(() => _osdVisible = true);
    }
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
    // S-01: the drawer owns Escape through its own autofocus scope, so an open
    // OSD popover must be collapsed first instead of stacking two layers.
    _osdPopover.close();
    _dismissTextInput();
    _autoHideLockedBeforeQueue = _autoHideLocked;
    _autoHideLocked = true;
    _osdHideTimer?.cancel();
    setState(() {
      _queueDrawerOpen = true;
      _osdVisible = true;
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
      _osdVisible = true;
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

  void _bumpOsdVisibility() {
    if (!_osdVisible) {
      setState(() => _osdVisible = true);
    }
    _osdHideTimer?.cancel();
    if (_autoHideLocked || !widget.controller.mediaVisible) {
      return;
    }
    _osdHideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || _autoHideLocked) {
        return;
      }
      setState(() => _osdVisible = false);
    });
  }

  void _startSpeedBoost() {
    if (_speedBoosting) return;
    // Speed lock engaged (enhancement active, not allowed): long-press 2x
    // boost must not take effect at all.
    if (widget.controller.speedLocked) return;
    _preBoostRate = widget.controller.playbackState.rate;
    if (_preBoostRate < 1.99) {
      unawaited(widget.controller.setRate(2.0));
    }
    setState(() => _speedBoosting = true);
  }

  void _endSpeedBoost() {
    if (!_speedBoosting) return;
    // controller.setRate clamps through the speed-lock gate, so a stale
    // `_preBoostRate > 1x` can never be poured back while locked.
    unawaited(widget.controller.setRate(_preBoostRate));
    setState(() => _speedBoosting = false);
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
    _imeGuard.setImeEnabled(_isTextInputFocused());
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

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final ctrl = widget.controller;
    if (event is KeyUpEvent) {
      if (_matchesKey(
            event,
            LogicalKeyboardKey.arrowRight,
            PhysicalKeyboardKey.arrowRight,
          ) &&
          _arrowRightDownAt != null) {
        final held = DateTime.now().difference(_arrowRightDownAt!);
        _arrowRightDownAt = null;
        _endSpeedBoost();
        if (held < const Duration(milliseconds: 250) && ctrl.mediaVisible) {
          unawaited(ctrl.seekBy(const Duration(seconds: 5)));
          _bumpOsdVisibility();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    final keys = HardwareKeyboard.instance;
    final hasCtrlAltMeta =
        keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed;
    final textInputFocused = _isTextInputFocused();
    final isEscape = _matchesKey(
      event,
      LogicalKeyboardKey.escape,
      PhysicalKeyboardKey.escape,
    );
    final isKeyD = _matchesKey(
      event,
      LogicalKeyboardKey.keyD,
      PhysicalKeyboardKey.keyD,
    );

    // While the control centre is open it owns the keyboard. Only Esc and
    // Ctrl+Shift+D may close it; every playback shortcut (Space/K, arrows,
    // I/T, 1-4, Ctrl+D search) is swallowed so the overlay can never toggle
    // playback, raise the search modal or switch slots. Text fields inside the
    // panes keep receiving input through the IME; this guard only eats the
    // bubbled key events.
    if (_controlCenterOpen) {
      if (isEscape) {
        if (textInputFocused) {
          FocusManager.instance.primaryFocus?.unfocus();
          unawaited(
            SystemChannels.textInput.invokeMethod<void>('TextInput.hide'),
          );
          _imeGuard.setImeEnabled(false);
          return KeyEventResult.handled;
        }
        _closeControlCenter();
        return KeyEventResult.handled;
      }
      if (isKeyD &&
          keys.isControlPressed &&
          keys.isShiftPressed &&
          !keys.isAltPressed &&
          !keys.isMetaPressed) {
        _closeControlCenter();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // S-01 dismiss order: OSD popover -> episode queue -> control centre ->
    // i/T stats panel -> fullscreen. The popover is the innermost layer and
    // wins the first Escape even while the danmaku capsule still owns the
    // focus (a mouse click on the style toggle does not blur the input) or
    // when the drawer/stats panel was opened later.
    if (isEscape && _osdPopover.isOpen) {
      _osdPopover.close();
      if (textInputFocused && !_danmakuFocusNode.hasFocus) {
        _dismissTextInput();
      }
      return KeyEventResult.handled;
    }

    if (_danmakuFocusNode.hasFocus || textInputFocused) {
      if (isEscape) {
        _dismissTextInput();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (_queueDrawerOpen && isEscape) {
      _closeEpisodeQueue();
      return KeyEventResult.handled;
    }

    // i/T media stats panel. Guarded by the generic text-input check (covers
    // the danmaku capsule and any dialog EditableText) and never hijacks
    // Ctrl/Alt/Meta combos. Mode flips only write the ValueNotifier — no
    // setState, so the stage tree and danmaku painter are untouched.
    final statsOpen = _statsOverlayMode.value != MediaStatsOverlayMode.hidden;
    if (statsOpen &&
        !hasCtrlAltMeta &&
        (_matchesKey(
              event,
              LogicalKeyboardKey.pageUp,
              PhysicalKeyboardKey.pageUp,
            ) ||
            _matchesKey(
              event,
              LogicalKeyboardKey.pageDown,
              PhysicalKeyboardKey.pageDown,
            ))) {
      final isPageDown = _matchesKey(
        event,
        LogicalKeyboardKey.pageDown,
        PhysicalKeyboardKey.pageDown,
      );
      _statsOverlayKey.currentState?.cyclePage(isPageDown ? 1 : -1);
      return KeyEventResult.handled;
    }

    final isKeyI = _matchesKey(
      event,
      LogicalKeyboardKey.keyI,
      PhysicalKeyboardKey.keyI,
    );
    final isKeyT = _matchesKey(
      event,
      LogicalKeyboardKey.keyT,
      PhysicalKeyboardKey.keyT,
    );
    if ((isKeyI || isKeyT) && ctrl.mediaVisible && !hasCtrlAltMeta) {
      if (isKeyI) {
        // i: hidden -> temporary; temporary/pinned -> close.
        _statsOverlayMode.value =
            _statsOverlayMode.value == MediaStatsOverlayMode.hidden
                ? MediaStatsOverlayMode.temporary
                : MediaStatsOverlayMode.hidden;
      } else {
        // T: hidden/temporary -> pinned; pinned -> close.
        _statsOverlayMode.value =
            _statsOverlayMode.value == MediaStatsOverlayMode.pinned
                ? MediaStatsOverlayMode.hidden
                : MediaStatsOverlayMode.pinned;
      }
      return KeyEventResult.handled;
    }

    if (!hasCtrlAltMeta &&
        (_matchesKey(
              event,
              LogicalKeyboardKey.space,
              PhysicalKeyboardKey.space,
            ) ||
            _matchesKey(
              event,
              LogicalKeyboardKey.keyK,
              PhysicalKeyboardKey.keyK,
            ))) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.togglePlayPause());
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.arrowLeft,
          PhysicalKeyboardKey.arrowLeft,
        )) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.seekBy(const Duration(seconds: -5)));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.arrowRight,
          PhysicalKeyboardKey.arrowRight,
        )) {
      if (ctrl.mediaVisible) {
        // Hold right arrow for 2x fast-forward; a short tap still seeks +5s.
        if (_arrowRightDownAt == null) {
          _arrowRightDownAt = DateTime.now();
          _startSpeedBoost();
        }
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.arrowUp,
          PhysicalKeyboardKey.arrowUp,
        )) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.setVolume(ctrl.playbackState.volume + 5));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.arrowDown,
          PhysicalKeyboardKey.arrowDown,
        )) {
      if (ctrl.mediaVisible) {
        unawaited(ctrl.setVolume(ctrl.playbackState.volume - 5));
        _bumpOsdVisibility();
        return KeyEventResult.handled;
      }
    } else if (!hasCtrlAltMeta &&
        (_matchesKey(
              event,
              LogicalKeyboardKey.f11,
              PhysicalKeyboardKey.f11,
            ) ||
            _matchesKey(
              event,
              LogicalKeyboardKey.keyF,
              PhysicalKeyboardKey.keyF,
            ))) {
      unawaited(ctrl.toggleFullscreen());
      _bumpOsdVisibility();
      return KeyEventResult.handled;
    } else if (isEscape) {
      // With the queue drawer closed, Escape dismisses the stats panel first
      // and only then falls through to the original fullscreen exit.
      if (_statsOverlayMode.value != MediaStatsOverlayMode.hidden) {
        _statsOverlayMode.value = MediaStatsOverlayMode.hidden;
        return KeyEventResult.handled;
      }
      if (ctrl.windowState.isFullscreen) {
        unawaited(ctrl.toggleFullscreen());
        return KeyEventResult.handled;
      }
    } else if (isKeyD) {
      // Ctrl+Shift+D toggles diagnostics from anywhere (even the empty home);
      // bare D (danmaku visibility) and Ctrl+D (manual search) keep their
      // existing semantics below.
      if (keys.isControlPressed &&
          keys.isShiftPressed &&
          !keys.isAltPressed &&
          !keys.isMetaPressed) {
        _toggleDiagnosticsCenter();
        return KeyEventResult.handled;
      }
      if (ctrl.mediaVisible) {
        if (keys.isControlPressed &&
            !keys.isShiftPressed &&
            !keys.isAltPressed &&
            !keys.isMetaPressed) {
          // Ctrl+D raises the manual search modal over the stage; the open OSD
          // card has to yield first instead of staying visible behind it.
          _osdPopover.close();
          ctrl.openManualDanmakuSearch();
          return KeyEventResult.handled;
        } else if (!hasCtrlAltMeta) {
          ctrl.toggleDanmakuVisible();
          _bumpOsdVisibility();
          return KeyEventResult.handled;
        }
      }
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.digit1,
          PhysicalKeyboardKey.digit1,
        )) {
      unawaited(ctrl.switchQualitySlot(0));
      return KeyEventResult.handled;
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.digit2,
          PhysicalKeyboardKey.digit2,
        )) {
      unawaited(ctrl.switchQualitySlot(1));
      return KeyEventResult.handled;
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.digit3,
          PhysicalKeyboardKey.digit3,
        )) {
      unawaited(ctrl.switchQualitySlot(2));
      return KeyEventResult.handled;
    } else if (!hasCtrlAltMeta &&
        _matchesKey(
          event,
          LogicalKeyboardKey.digit4,
          PhysicalKeyboardKey.digit4,
        )) {
      unawaited(ctrl.switchQualitySlot(3));
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        _scheduleStageSync();
        final titleBarVisible = !ctrl.mediaVisible || _osdVisible;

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
                  child: IgnorePointer(
                    key: const ValueKey<String>('shell-title-bar-hit'),
                    ignoring: !titleBarVisible,
                    child: AnimatedSlide(
                      offset: titleBarVisible
                          ? Offset.zero
                          : const Offset(0, -1.1),
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      child: AnimatedOpacity(
                        key: const ValueKey<String>('shell-title-bar-opacity'),
                        opacity: titleBarVisible ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 180),
                        curve: Curves.easeOutCubic,
                        child: CustomTitleBar(
                          controller: ctrl,
                          // A click on the empty title strip dismisses an
                          // open OSD popover; drag/double-click still
                          // belong to the window gestures underneath.
                          onBlankTap: () => _osdPopover.close(),
                        ),
                      ),
                    ),
                  ),
                ),
                // Centered split control centre (M5a). Mounted above the whole
                // stage/title bar instead of the old right-hand drawers; it
                // owns its own focus scope and is the single settings entry.
                if (_controlCenterOpen)
                  Positioned.fill(
                    child: ControlCenterOverlay(
                      controller: ctrl,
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
                      availableChainOptions: ctrl.availableChainOptionsNotifier,
                      slotBindings: ctrl.slotBindingsNotifier,
                      onBindSlot: ctrl.setSlotBinding,
                    ),
                  ),
                if (!_splashDone)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: VelaStartupSplash(
                        skip: widget.startupArgs.isNotEmpty || ctrl.mediaVisible,
                        destinationKey: _homeBrandMarkKey,
                        prepareHome: _prepareStartupCovers,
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
          return EmptyStageHome(
            controller: ctrl,
            thumbnails: _homeThumbnails,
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
                  onDoubleTap: () {
                    if (ctrl.windowState.isPip) {
                      unawaited(ctrl.togglePictureInPicture());
                    } else {
                      unawaited(ctrl.toggleFullscreen());
                    }
                    _bumpOsdVisibility();
                  },
                  onLongPressStart: (_) {
                    if (_isTextInputFocused() || _danmakuFocusNode.hasFocus) {
                      return;
                    }
                    _shellFocusNode.requestFocus();
                    _startSpeedBoost();
                    _bumpOsdVisibility();
                  },
                  onLongPressEnd: (_) => _endSpeedBoost(),
                  onLongPressCancel: _endSpeedBoost,
                  // Alpha=1 cutout; must stay transparent on every fullscreen
                  // transition, otherwise the native Vulkan host is covered.
                  child: const ColoredBox(
                    key: ValueKey<String>('plan-b-stage-cutout'),
                    color: Color(0x01000000),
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
                  topPadding: ctrl.windowState.isFullscreen ? 24.0 : 54.0,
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
              if (ctrl.busy)
                const IgnorePointer(
                  child: Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Color(0x9912141A),
                        borderRadius: BorderRadius.all(Radius.circular(12)),
                      ),
                      child: Padding(
                        padding: EdgeInsets.all(14),
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Color(0xFFFB7299),
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                top: 56,
                left: 18,
                child: VelaLeftSlideToast(toast: ctrl.activeToast),
              ),
              if (_speedBoosting)
                const Positioned(
                  top: 18,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(child: Center(child: _SpeedBoostBadge())),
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
                child: PlaybackOsdOverlay(
                  controller: ctrl,
                  visible: _osdVisible && !_queueDrawerOpen,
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
              // Bilibili-style pause watermark: floats just above the right end of the
              // bar while the OSD is visible, then settles into the corner.
              if (ctrl.mediaVisible &&
                  !state.isPlaying &&
                  !autoAdvance &&
                  !showEndPage &&
                  !_queueDrawerOpen &&
                  !_controlCenterOpen)
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  right: 25,
                  bottom: _osdVisible ? 94 : 12,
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
  const _SpeedBoostBadge();

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 160),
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
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.keyboard_double_arrow_right_rounded,
              size: 16,
              color: Color(0xFF00AEEC),
            ),
            SizedBox(width: 4),
            Text(
              '2x 快进中',
              style: TextStyle(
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
