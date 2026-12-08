import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart'
    show AppearancePreferences, PlaybackState, PlaybackStatus, VelaVisualTokens;

import '../app/vela_player_controller.dart' show MediaOpeningState;
import 'appearance_tokens_ext.dart';

/// Phases of [CinemaCurtainTransition]'s home <-> playback Cinema Dissolve.
enum CinemaCurtainPhase {
  idleHome,
  dimmingToBlack,
  curtainHolding,
  liftingCurtain,
  idlePlayback,
  returningHome,
}

/// Unified Cinema Dissolve transition between the home stage and playback stage.
///
/// Obeys ADR-001's zero-bleed-through invariant:
/// - `dimmingToBlack` (~160 ms, `Curves.easeOutCubic`): keeps the opaque home
///   mounted over an opaque backdrop while home scales `1.0 -> 0.97` and dims
///   under an opaque `#000000` curtain.
/// - `curtainHolding`: holds opaque `#000000` curtain while playback mounts
///   behind it until the real first frame is ready (`!isOpening && mediaVisible
///   && (playing | paused | completed | position > 0 | duration > 0)`) or
///   [maxHoldTimeout] (1500 ms). If opening exceeds [loadingRevealDelay]
///   (450 ms), gently fades in a restrained loading indicator on the curtain.
/// - `liftingCurtain` (~140 ms, `Curves.easeOutCubic`): fades the curtain from
///   `1.0 -> 0.0` revealing playback, then detaches the curtain (`idlePlayback`).
/// - `returningHome` (~140 ms, `Curves.easeOutCubic`): fades & scales home in
///   (`0.985 -> 1.0`, `opacity 0 -> 1`) over an opaque `stageMaskColor` (or
///   `#000000` under OLED) backdrop so desktop never bleeds through.
/// - Under `reduceMotion`, every transition cuts in 0 ms with zero tickers.
class CinemaCurtainTransition extends StatefulWidget {
  const CinemaCurtainTransition({
    super.key,
    required this.mediaVisible,
    this.mediaVisibleListenable,
    required this.openingMediaNotifier,
    required this.playbackStateListenable,
    required this.homeBuilder,
    required this.playbackBuilder,
    this.onSuppressLoadingOverlayChanged,
    this.dimDuration = defaultDimDuration,
    this.liftDuration = defaultLiftDuration,
    this.returnDuration = defaultReturnDuration,
    this.loadingRevealDelay = defaultLoadingRevealDelay,
    this.maxHoldTimeout = defaultMaxHoldTimeout,
  });

  static const Duration defaultDimDuration = Duration(milliseconds: 160);
  static const Duration defaultLiftDuration = Duration(milliseconds: 140);
  static const Duration defaultReturnDuration = Duration(milliseconds: 140);
  static const Duration defaultLoadingRevealDelay = Duration(milliseconds: 450);
  static const Duration defaultMaxHoldTimeout = Duration(milliseconds: 1500);

  final bool mediaVisible;
  final ValueListenable<bool>? mediaVisibleListenable;
  final ValueListenable<MediaOpeningState> openingMediaNotifier;
  final ValueListenable<PlaybackState> playbackStateListenable;
  final WidgetBuilder homeBuilder;
  final WidgetBuilder playbackBuilder;
  final ValueChanged<bool>? onSuppressLoadingOverlayChanged;

  final Duration dimDuration;
  final Duration liftDuration;
  final Duration returnDuration;
  final Duration loadingRevealDelay;
  final Duration maxHoldTimeout;

  @override
  State<CinemaCurtainTransition> createState() =>
      CinemaCurtainTransitionState();
}

class CinemaCurtainTransitionState extends State<CinemaCurtainTransition>
    with TickerProviderStateMixin {
  static const Duration _loadingFadeDuration = Duration(milliseconds: 180);

  final GlobalKey _homeSlotKey = GlobalKey();
  final GlobalKey _playbackSlotKey = GlobalKey();

  late final AnimationController _dimController = AnimationController(
    vsync: this,
    duration: widget.dimDuration,
  );
  late final CurvedAnimation _dimCurve = CurvedAnimation(
    parent: _dimController,
    curve: Curves.easeOutCubic,
  );
  late final Animation<double> _homeDimScale = _dimCurve.drive(
    Tween<double>(begin: 1.0, end: 0.97),
  );

  late final AnimationController _liftController = AnimationController(
    vsync: this,
    duration: widget.liftDuration,
  );
  late final CurvedAnimation _liftCurve = CurvedAnimation(
    parent: _liftController,
    curve: Curves.easeOutCubic,
  );
  late final Animation<double> _liftCurtainOpacity = _liftCurve.drive(
    Tween<double>(begin: 1.0, end: 0.0),
  );

  late final AnimationController _returnController = AnimationController(
    vsync: this,
    duration: widget.returnDuration,
  );
  late final CurvedAnimation _returnCurve = CurvedAnimation(
    parent: _returnController,
    curve: Curves.easeOutCubic,
  );
  late final Animation<double> _returnHomeScale = _returnCurve.drive(
    Tween<double>(begin: 0.985, end: 1.0),
  );

  late final AnimationController _loadingFadeController = AnimationController(
    vsync: this,
    duration: _loadingFadeDuration,
  );
  late final CurvedAnimation _loadingOpacity = CurvedAnimation(
    parent: _loadingFadeController,
    curve: Curves.easeOut,
  );

  CinemaCurtainPhase _phase = CinemaCurtainPhase.idleHome;
  Timer? _loadingRevealTimer;
  Timer? _fallbackLiftTimer;
  static final VelaVisualTokens _defaultTokens =
      VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);

  bool _loadingIndicatorRevealed = false;
  bool _fallbackTimedOut = false;
  bool _sawPlaybackInSession = false;
  bool _dimPainted = false;
  bool? _lastSuppressed;
  Duration _dimStartedFrameStamp = Duration.zero;
  Duration _liftStartedFrameStamp = Duration.zero;
  Duration _returnStartedFrameStamp = Duration.zero;
  bool _checkedFirstDimTick = false;
  bool _checkedFirstLiftTick = false;
  bool _checkedFirstReturnTick = false;
  bool _reduceMotion = false;

  /// Current transition phase (exposed for tests).
  CinemaCurtainPhase get phase => _phase;

  /// Whether any transition ticker is currently active (0% idle wakeup check).
  bool get isAnimating =>
      _dimController.isAnimating ||
      _liftController.isAnimating ||
      _returnController.isAnimating ||
      _loadingFadeController.isAnimating;

  /// Whether the restrained slow-open loading indicator is currently shown.
  bool get isLoadingIndicatorVisible => _loadingIndicatorRevealed;

  /// Current curtain scrim opacity (`0.0` at idle).
  double get curtainOpacity => switch (_phase) {
    CinemaCurtainPhase.idleHome ||
    CinemaCurtainPhase.idlePlayback ||
    CinemaCurtainPhase.returningHome => 0.0,
    CinemaCurtainPhase.dimmingToBlack => _dimCurve.value,
    CinemaCurtainPhase.curtainHolding => 1.0,
    CinemaCurtainPhase.liftingCurtain => _liftCurtainOpacity.value,
  };

  /// Current home scale (`1.0` at rest).
  double get homeScale => switch (_phase) {
    CinemaCurtainPhase.dimmingToBlack => _homeDimScale.value,
    CinemaCurtainPhase.returningHome => _returnHomeScale.value,
    _ => 1.0,
  };

  /// Current home opacity (`1.0` at rest on home).
  double get homeOpacity => switch (_phase) {
    CinemaCurtainPhase.idleHome || CinemaCurtainPhase.dimmingToBlack => 1.0,
    CinemaCurtainPhase.returningHome => _returnCurve.value,
    CinemaCurtainPhase.curtainHolding ||
    CinemaCurtainPhase.liftingCurtain ||
    CinemaCurtainPhase.idlePlayback => 0.0,
  };

  bool get _effectiveMediaVisible =>
      widget.mediaVisibleListenable?.value ?? widget.mediaVisible;

  bool get _isOpening => widget.openingMediaNotifier.value.isOpening;

  bool get _isFirstFrameReady {
    if (!_effectiveMediaVisible) return false;
    if (_isOpening) return false;
    final state = widget.playbackStateListenable.value;
    return state.status == PlaybackStatus.playing ||
        state.status == PlaybackStatus.paused ||
        state.status == PlaybackStatus.completed ||
        state.position > Duration.zero ||
        state.duration > Duration.zero;
  }

  @override
  void initState() {
    super.initState();
    _dimController.addListener(_handleDimTick);
    _dimController.addStatusListener(_handleDimStatus);
    _liftController.addListener(_handleLiftTick);
    _liftController.addStatusListener(_handleLiftStatus);
    _returnController.addListener(_handleReturnTick);
    _returnController.addStatusListener(_handleReturnStatus);
    _attachListenables(
      mediaVisible: widget.mediaVisibleListenable,
      opening: widget.openingMediaNotifier,
      playback: widget.playbackStateListenable,
    );

    if (_effectiveMediaVisible && !_isOpening) {
      _phase = CinemaCurtainPhase.idlePlayback;
      _sawPlaybackInSession = true;
    } else if (_isOpening || _effectiveMediaVisible) {
      if (_effectiveMediaVisible && _isFirstFrameReady) {
        _phase = CinemaCurtainPhase.idlePlayback;
        _sawPlaybackInSession = true;
      } else {
        _enterCurtainHolding(startLoadingTimer: true);
      }
    }
    _notifySuppressIfNeeded();
  }

  void _syncTokensWithoutDepending() {
    if (!mounted) return;
    final tokens =
        context.getInheritedWidgetOfExactType<VelaAppearanceScope>()?.tokens ??
        _defaultTokens;
    _reduceMotion = tokens.reduceMotion;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasReduceMotion = _reduceMotion;
    _syncTokensWithoutDepending();
    if (_reduceMotion && !wasReduceMotion) {
      _reconcileState(fromBuild: true);
    }
  }

  @override
  void didUpdateWidget(covariant CinemaCurtainTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dimDuration != widget.dimDuration) {
      _dimController.duration = widget.dimDuration;
    }
    if (oldWidget.liftDuration != widget.liftDuration) {
      _liftController.duration = widget.liftDuration;
    }
    if (oldWidget.returnDuration != widget.returnDuration) {
      _returnController.duration = widget.returnDuration;
    }
    if (oldWidget.mediaVisibleListenable != widget.mediaVisibleListenable ||
        oldWidget.openingMediaNotifier != widget.openingMediaNotifier ||
        oldWidget.playbackStateListenable != widget.playbackStateListenable) {
      _detachListenables(
        mediaVisible: oldWidget.mediaVisibleListenable,
        opening: oldWidget.openingMediaNotifier,
        playback: oldWidget.playbackStateListenable,
      );
      _attachListenables(
        mediaVisible: widget.mediaVisibleListenable,
        opening: widget.openingMediaNotifier,
        playback: widget.playbackStateListenable,
      );
    }
    _reconcileState(fromBuild: true);
  }

  void _attachListenables({
    required ValueListenable<bool>? mediaVisible,
    required ValueListenable<MediaOpeningState> opening,
    required ValueListenable<PlaybackState> playback,
  }) {
    mediaVisible?.addListener(_handleSignalChanged);
    opening.addListener(_handleSignalChanged);
    playback.addListener(_handleSignalChanged);
  }

  void _detachListenables({
    required ValueListenable<bool>? mediaVisible,
    required ValueListenable<MediaOpeningState> opening,
    required ValueListenable<PlaybackState> playback,
  }) {
    mediaVisible?.removeListener(_handleSignalChanged);
    opening.removeListener(_handleSignalChanged);
    playback.removeListener(_handleSignalChanged);
  }

  void _handleSignalChanged() {
    if (!mounted) return;
    _reconcileState(fromBuild: false);
  }

  void _handleDimTick() {
    if (_checkedFirstDimTick ||
        !mounted ||
        _phase != CinemaCurtainPhase.dimmingToBlack) {
      return;
    }
    _checkedFirstDimTick = true;
    final elapsed =
        SchedulerBinding.instance.currentSystemFrameTimeStamp -
        _dimStartedFrameStamp;
    if (elapsed >= widget.dimDuration) {
      _dimController.stop();
      _dimController.value = 1.0;
      _reconcileState(fromBuild: false);
    }
  }

  void _handleLiftTick() {
    if (_checkedFirstLiftTick ||
        !mounted ||
        _phase != CinemaCurtainPhase.liftingCurtain) {
      return;
    }
    _checkedFirstLiftTick = true;
    final elapsed =
        SchedulerBinding.instance.currentSystemFrameTimeStamp -
        _liftStartedFrameStamp;
    if (elapsed >= widget.liftDuration) {
      _enterIdlePlayback(fromBuild: false);
    }
  }

  void _handleReturnTick() {
    if (_checkedFirstReturnTick ||
        !mounted ||
        _phase != CinemaCurtainPhase.returningHome) {
      return;
    }
    _checkedFirstReturnTick = true;
    final elapsed =
        SchedulerBinding.instance.currentSystemFrameTimeStamp -
        _returnStartedFrameStamp;
    if (elapsed >= widget.returnDuration) {
      _abortToIdleHome(fromBuild: false);
    }
  }

  void _handleDimStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        mounted &&
        _phase == CinemaCurtainPhase.dimmingToBlack) {
      _reconcileState(fromBuild: false);
    }
  }

  void _handleLiftStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        mounted &&
        _phase == CinemaCurtainPhase.liftingCurtain) {
      _reconcileState(fromBuild: false);
    }
  }

  void _handleReturnStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed &&
        mounted &&
        _phase == CinemaCurtainPhase.returningHome) {
      _reconcileState(fromBuild: false);
    }
  }

  void _cancelTimers() {
    _loadingRevealTimer?.cancel();
    _loadingRevealTimer = null;
    _fallbackLiftTimer?.cancel();
    _fallbackLiftTimer = null;
  }

  void _resetAllAnimations() {
    _dimController.stop();
    _dimController.value = 0.0;
    _liftController.stop();
    _liftController.value = 0.0;
    _returnController.stop();
    _returnController.value = 0.0;
    _loadingFadeController.stop();
    _loadingFadeController.value = 0.0;
    _loadingIndicatorRevealed = false;
  }

  void _startLoadingRevealTimer() {
    _loadingRevealTimer?.cancel();
    _loadingIndicatorRevealed = false;
    _loadingFadeController.stop();
    _loadingFadeController.value = 0.0;
    _loadingRevealTimer = Timer(widget.loadingRevealDelay, () {
      _loadingRevealTimer = null;
      if (!mounted) return;
      if (_phase != CinemaCurtainPhase.curtainHolding &&
          _phase != CinemaCurtainPhase.dimmingToBlack) {
        return;
      }
      _loadingIndicatorRevealed = true;
      if (_reduceMotion) {
        _loadingFadeController.value = 1.0;
      } else {
        _loadingFadeController.forward(from: 0.0);
      }
      setState(() {});
    });
  }

  void _startFallbackLiftTimer() {
    _fallbackLiftTimer?.cancel();
    _fallbackTimedOut = false;
    _fallbackLiftTimer = Timer(widget.maxHoldTimeout, () {
      _fallbackLiftTimer = null;
      if (!mounted || _phase != CinemaCurtainPhase.curtainHolding) return;
      _fallbackTimedOut = true;
      _reconcileState(fromBuild: false);
    });
  }

  void _commitPhase(CinemaCurtainPhase next, {required bool fromBuild}) {
    final changed = _phase != next;
    _phase = next;
    _notifySuppressIfNeeded();
    if (!fromBuild && changed && mounted) {
      setState(() {});
    }
  }

  void _notifySuppressIfNeeded() {
    final suppress =
        _phase == CinemaCurtainPhase.dimmingToBlack ||
        _phase == CinemaCurtainPhase.curtainHolding;
    if (_lastSuppressed == suppress) return;
    _lastSuppressed = suppress;
    final callback = widget.onSuppressLoadingOverlayChanged;
    if (callback == null) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _lastSuppressed == suppress) {
          callback(suppress);
        }
      });
    } else {
      callback(suppress);
    }
  }

  void _enterDimmingToBlack({bool fromBuild = false}) {
    _cancelTimers();
    _resetAllAnimations();
    _fallbackTimedOut = false;
    _sawPlaybackInSession = false;
    _dimPainted = false;
    _dimStartedFrameStamp =
        SchedulerBinding.instance.currentSystemFrameTimeStamp;
    _checkedFirstDimTick = false;
    _startLoadingRevealTimer();
    _dimController.forward(from: 0.0);
    _commitPhase(CinemaCurtainPhase.dimmingToBlack, fromBuild: fromBuild);
  }

  void _enterCurtainHolding({
    required bool startLoadingTimer,
    bool fromBuild = false,
  }) {
    _dimController.stop();
    _dimController.value = 1.0;
    _liftController.stop();
    _liftController.value = 0.0;
    _returnController.stop();
    _returnController.value = 0.0;
    _fallbackTimedOut = false;
    if (startLoadingTimer) {
      _sawPlaybackInSession = false;
      _startLoadingRevealTimer();
    }
    _startFallbackLiftTimer();
    _commitPhase(CinemaCurtainPhase.curtainHolding, fromBuild: fromBuild);
  }

  void _enterLiftingCurtain({bool fromBuild = false}) {
    _cancelTimers();
    _dimController.stop();
    _dimController.value = 0.0;
    _returnController.stop();
    _returnController.value = 0.0;
    _sawPlaybackInSession = true;
    _liftStartedFrameStamp =
        SchedulerBinding.instance.currentSystemFrameTimeStamp;
    _checkedFirstLiftTick = false;
    _liftController.forward(from: 0.0);
    _commitPhase(CinemaCurtainPhase.liftingCurtain, fromBuild: fromBuild);
  }

  void _enterIdlePlayback({bool fromBuild = false}) {
    _cancelTimers();
    _resetAllAnimations();
    _fallbackTimedOut = false;
    _sawPlaybackInSession = true;
    _commitPhase(CinemaCurtainPhase.idlePlayback, fromBuild: fromBuild);
  }

  void _enterReturningHome({bool fromBuild = false}) {
    _cancelTimers();
    _resetAllAnimations();
    _fallbackTimedOut = false;
    _sawPlaybackInSession = false;
    _returnStartedFrameStamp =
        SchedulerBinding.instance.currentSystemFrameTimeStamp;
    _checkedFirstReturnTick = false;
    _returnController.forward(from: 0.0);
    _commitPhase(CinemaCurtainPhase.returningHome, fromBuild: fromBuild);
  }

  void _abortToIdleHome({bool fromBuild = false}) {
    _cancelTimers();
    _resetAllAnimations();
    _fallbackTimedOut = false;
    _sawPlaybackInSession = false;
    _commitPhase(CinemaCurtainPhase.idleHome, fromBuild: fromBuild);
  }

  void _reconcileState({required bool fromBuild}) {
    _syncTokensWithoutDepending();
    final mediaVisible = _effectiveMediaVisible;
    if (_isFirstFrameReady) {
      _sawPlaybackInSession = true;
    }

    switch (_phase) {
      case CinemaCurtainPhase.idleHome:
        if (_isOpening || mediaVisible) {
          if (_reduceMotion) {
            if (mediaVisible && (_isFirstFrameReady || !_isOpening)) {
              _enterIdlePlayback(fromBuild: fromBuild);
            } else {
              _enterCurtainHolding(
                startLoadingTimer: true,
                fromBuild: fromBuild,
              );
            }
          } else {
            _enterDimmingToBlack(fromBuild: fromBuild);
          }
        }

      case CinemaCurtainPhase.dimmingToBlack:
        if (!_isOpening && !mediaVisible) {
          if (_sawPlaybackInSession && !_reduceMotion) {
            _enterReturningHome(fromBuild: fromBuild);
          } else {
            _abortToIdleHome(fromBuild: fromBuild);
          }
        } else if (_reduceMotion) {
          if (mediaVisible && (_isFirstFrameReady || !_isOpening)) {
            _enterIdlePlayback(fromBuild: fromBuild);
          } else {
            _enterCurtainHolding(
              startLoadingTimer: false,
              fromBuild: fromBuild,
            );
          }
        } else if (!_dimPainted && mediaVisible && _isFirstFrameReady) {
          _enterLiftingCurtain(fromBuild: fromBuild);
        } else if (_dimController.isCompleted) {
          if (mediaVisible && (_isFirstFrameReady || _fallbackTimedOut)) {
            _enterLiftingCurtain(fromBuild: fromBuild);
          } else {
            _enterCurtainHolding(
              startLoadingTimer: false,
              fromBuild: fromBuild,
            );
          }
        }

      case CinemaCurtainPhase.curtainHolding:
        if (!_isOpening && !mediaVisible) {
          if (_sawPlaybackInSession && !_reduceMotion) {
            _enterReturningHome(fromBuild: fromBuild);
          } else {
            _abortToIdleHome(fromBuild: fromBuild);
          }
        } else if (mediaVisible && (_isFirstFrameReady || _fallbackTimedOut)) {
          if (_reduceMotion) {
            _enterIdlePlayback(fromBuild: fromBuild);
          } else {
            _enterLiftingCurtain(fromBuild: fromBuild);
          }
        }

      case CinemaCurtainPhase.liftingCurtain:
        if (!mediaVisible) {
          if (_isOpening) {
            if (_reduceMotion) {
              _enterCurtainHolding(
                startLoadingTimer: true,
                fromBuild: fromBuild,
              );
            } else {
              _enterDimmingToBlack(fromBuild: fromBuild);
            }
          } else if (_reduceMotion) {
            _abortToIdleHome(fromBuild: fromBuild);
          } else {
            _enterReturningHome(fromBuild: fromBuild);
          }
        } else if (_reduceMotion || _liftController.isCompleted) {
          _enterIdlePlayback(fromBuild: fromBuild);
        }

      case CinemaCurtainPhase.idlePlayback:
        if (!mediaVisible) {
          if (_isOpening) {
            if (_reduceMotion) {
              _enterCurtainHolding(
                startLoadingTimer: true,
                fromBuild: fromBuild,
              );
            } else {
              _enterDimmingToBlack(fromBuild: fromBuild);
            }
          } else if (_reduceMotion) {
            _abortToIdleHome(fromBuild: fromBuild);
          } else {
            _enterReturningHome(fromBuild: fromBuild);
          }
        }

      case CinemaCurtainPhase.returningHome:
        if (_isOpening || mediaVisible) {
          if (_reduceMotion) {
            if (mediaVisible && (_isFirstFrameReady || !_isOpening)) {
              _enterIdlePlayback(fromBuild: fromBuild);
            } else {
              _enterCurtainHolding(
                startLoadingTimer: true,
                fromBuild: fromBuild,
              );
            }
          } else {
            _enterDimmingToBlack(fromBuild: fromBuild);
          }
        } else if (_reduceMotion || _returnController.isCompleted) {
          _abortToIdleHome(fromBuild: fromBuild);
        }
    }
  }

  @override
  void dispose() {
    _cancelTimers();
    _detachListenables(
      mediaVisible: widget.mediaVisibleListenable,
      opening: widget.openingMediaNotifier,
      playback: widget.playbackStateListenable,
    );
    _dimController.removeListener(_handleDimTick);
    _dimController.removeStatusListener(_handleDimStatus);
    _liftController.removeListener(_handleLiftTick);
    _liftController.removeStatusListener(_handleLiftStatus);
    _returnController.removeListener(_handleReturnTick);
    _returnController.removeStatusListener(_handleReturnStatus);
    _dimCurve.dispose();
    _dimController.dispose();
    _liftCurve.dispose();
    _liftController.dispose();
    _returnCurve.dispose();
    _returnController.dispose();
    _loadingOpacity.dispose();
    _loadingFadeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mediaVisible = _effectiveMediaVisible;

    Widget buildHomeSlot() => KeyedSubtree(
      key: _homeSlotKey,
      child: widget.homeBuilder(context),
    );

    Widget buildPlaybackSlot() => KeyedSubtree(
      key: _playbackSlotKey,
      child: widget.playbackBuilder(context),
    );

    switch (_phase) {
      case CinemaCurtainPhase.idleHome:
        return buildHomeSlot();

      case CinemaCurtainPhase.idlePlayback:
        return buildPlaybackSlot();

      case CinemaCurtainPhase.dimmingToBlack:
        _dimPainted = true;
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Positioned.fill(
              child: _ActiveBackdropLayer(
                layerKey: const ValueKey<String>('cinema-curtain-home-backdrop'),
                onTokens: _handleActiveTokensChanged,
              ),
            ),
            Positioned.fill(
              child: ScaleTransition(
                scale: _homeDimScale,
                alignment: Alignment.center,
                child: buildHomeSlot(),
              ),
            ),
            Positioned.fill(
              child: FadeTransition(
                opacity: _dimCurve,
                child: const ColoredBox(
                  key: ValueKey<String>('cinema-curtain-scrim'),
                  color: Color(0xFF000000),
                ),
              ),
            ),
          ],
        );

      case CinemaCurtainPhase.curtainHolding:
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            if (mediaVisible)
              Positioned.fill(child: buildPlaybackSlot())
            else
              const Positioned.fill(child: SizedBox.expand()),
            Positioned.fill(
              child: _ActiveCurtainTokenProbe(
                onTokens: _handleActiveTokensChanged,
                child: const ColoredBox(
                  key: ValueKey<String>('cinema-curtain-scrim'),
                  color: Color(0xFF000000),
                ),
              ),
            ),
            if (_loadingIndicatorRevealed)
              Positioned.fill(
                child: IgnorePointer(
                  child: FadeTransition(
                    opacity: _loadingOpacity,
                    child: _RestrainedCurtainLoader(
                      displayTitle:
                          widget.openingMediaNotifier.value.displayTitle,
                    ),
                  ),
                ),
              ),
          ],
        );

      case CinemaCurtainPhase.liftingCurtain:
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Positioned.fill(child: buildPlaybackSlot()),
            Positioned.fill(
              child: IgnorePointer(
                child: FadeTransition(
                  opacity: _liftCurtainOpacity,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      _ActiveCurtainTokenProbe(
                        onTokens: _handleActiveTokensChanged,
                        child: const ColoredBox(
                          key: ValueKey<String>('cinema-curtain-scrim'),
                          color: Color(0xFF000000),
                        ),
                      ),
                      if (_loadingIndicatorRevealed)
                        FadeTransition(
                          opacity: _loadingOpacity,
                          child: _RestrainedCurtainLoader(
                            displayTitle:
                                widget.openingMediaNotifier.value.displayTitle,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );

      case CinemaCurtainPhase.returningHome:
        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Positioned.fill(
              child: _ActiveBackdropLayer(
                layerKey: const ValueKey<String>('cinema-curtain-return-backdrop'),
                onTokens: _handleActiveTokensChanged,
              ),
            ),
            Positioned.fill(
              child: FadeTransition(
                opacity: _returnCurve,
                child: ScaleTransition(
                  scale: _returnHomeScale,
                  alignment: Alignment.center,
                  child: buildHomeSlot(),
                ),
              ),
            ),
          ],
        );
    }
  }

  void _handleActiveTokensChanged(VelaVisualTokens tokens) {
    final wasReduceMotion = _reduceMotion;
    _reduceMotion = tokens.reduceMotion;
    if (_reduceMotion && !wasReduceMotion) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _reduceMotion) {
          _reconcileState(fromBuild: false);
        }
      });
    }
  }
}

class _ActiveCurtainTokenProbe extends StatelessWidget {
  const _ActiveCurtainTokenProbe({
    required this.onTokens,
    required this.child,
  });

  final ValueChanged<VelaVisualTokens> onTokens;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    onTokens(VelaAppearanceScope.of(context));
    return child;
  }
}

class _ActiveBackdropLayer extends StatelessWidget {
  const _ActiveBackdropLayer({
    required this.layerKey,
    required this.onTokens,
  });

  final Key layerKey;
  final ValueChanged<VelaVisualTokens> onTokens;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    onTokens(tokens);
    final color =
        tokens.oledPureBlack ? const Color(0xFF000000) : tokens.stageMaskColor;
    return ColoredBox(key: layerKey, color: color);
  }
}

class _RestrainedCurtainLoader extends StatelessWidget {
  const _RestrainedCurtainLoader({required this.displayTitle});

  final String displayTitle;

  @override
  Widget build(BuildContext context) {
    return Center(
      key: const ValueKey<String>('cinema-curtain-loading-indicator'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: Colors.white54,
              ),
            ),
            if (displayTitle.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white54,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w400,
                  letterSpacing: 0.3,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
