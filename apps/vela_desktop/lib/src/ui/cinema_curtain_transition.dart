import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart'
    show PlaybackState, PlaybackStatus, VelaMotionTokens;

import '../app/playback_orchestrator/index.dart';
import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';
import 'vela_loading_indicator.dart';

/// A spring sampled on the same normalized clock as the opacity handshake.
class _DepthCurve extends Curve {
  final _spring = SpringSimulation(
    toSpringDescription(VelaMotionTokens.smooth),
    0,
    1,
    0,
  );
  @override
  double transformInternal(double t) => _spring.x(.42 * t) / _spring.x(.42);
}

/// Phases of [CinemaCurtainTransition]'s home <-> playback Cinema Dissolve.
enum CinemaCurtainPhase {
  idleHome,
  dimmingToBlack,
  curtainHolding,
  liftingCurtain,
  idlePlayback,
  returningHome,
}

/// Non-stage layers (drawer, retained discovery host, and navigation) share
/// the curtain's clock. Keep the retained trees mounted throughout playback.
class CinemaWorkspaceLayers extends StatelessWidget {
  const CinemaWorkspaceLayers({
    super.key,
    required this.opacity,
    required this.suppressed,
    required this.children,
  });
  final Animation<double> opacity;
  final ValueListenable<bool> suppressed;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final light = VelaAppearanceScope.of(context).isLight;
    return ValueListenableBuilder<bool>(
      valueListenable: suppressed,
      builder: (_, blocked, child) => IgnorePointer(
        ignoring: light && blocked,
        child: ExcludeFocus(excluding: light && blocked, child: child!),
      ),
      child: FadeTransition(
        opacity: light ? opacity : kAlwaysCompleteAnimation,
        child: Stack(fit: StackFit.expand, children: children),
      ),
    );
  }
}

/// Unified Cinema Dissolve transition between the home stage and playback stage.
///
/// Obeys ADR-001's zero-bleed-through invariant:
/// - `dimmingToBlack` (110 ms light, 160 ms dark): keeps the opaque home
///   mounted over an opaque backdrop while home scales `1.0 -> 0.97` and dims
///   under the opaque curtain (`#0A0B0F` light or pure black dark).
/// - `curtainHolding`: holds the opaque curtain while playback mounts
///   behind it until the real first frame is ready (`!isOpening && mediaVisible
///   && (playing | paused | completed | position > 0 | duration > 0)`) or
///   [maxHoldTimeout] (1500 ms). If opening exceeds [loadingRevealDelay]
///   (450 ms), gently fades in a restrained loading indicator on the curtain.
///   Without a visible host, a light workspace falls back to the opaque home
///   on timeout. The same opening request cannot restart that timeout.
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
    this.workspaceOpacity,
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
  final ProxyAnimation? workspaceOpacity;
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
    with SingleTickerProviderStateMixin {
  final _homeSlotKey = GlobalKey();
  // Keep the live video subtree independent of curtain theme changes.
  final _playbackSlotKey = GlobalKey();
  Widget? _playbackSlot;

  // Dim, lift and return are mutually exclusive. Only the active transition
  // owns a clock. Hold is event-driven, with two one-shot deadlines.
  late final _motion = AnimationController(vsync: this)..addListener(_tick);
  late final _ease = _motion.drive(CurveTween(curve: Curves.easeOutCubic));
  late final _lift = ReverseAnimation(_ease);
  late final _depth = _motion.drive(CurveTween(curve: _DepthCurve()));
  late final _dimScale = _depth.drive(Tween(begin: 1.0, end: .97));
  late final _returnScale = _depth.drive(Tween(begin: .985, end: 1.0));
  Duration? _firstFrame;
  Timer? _reveal;
  Timer? _timeout;
  bool _timedOut = false;
  bool _revealed = false;
  bool _dimPainted = false;
  bool _light = false;
  bool _reduce = false;
  MediaOpeningState? _expired;
  bool? _suppressed;
  MediaOpeningState? _request;
  late Listenable _signals;
  CinemaCurtainPhase _phase = CinemaCurtainPhase.idleHome;

  CinemaCurtainPhase get phase => _phase;
  bool get isAnimating => _motion.isAnimating;
  bool get isLoadingIndicatorVisible => _revealed;

  double get curtainOpacity => switch (_phase) {
    CinemaCurtainPhase.dimmingToBlack => _ease.value,
    CinemaCurtainPhase.curtainHolding => 1,
    CinemaCurtainPhase.liftingCurtain => _lift.value,
    _ => 0,
  };
  double get homeScale => switch (_phase) {
    CinemaCurtainPhase.dimmingToBlack => _dimScale.value,
    CinemaCurtainPhase.returningHome => _returnScale.value,
    _ => 1,
  };
  double get homeOpacity => switch (_phase) {
    CinemaCurtainPhase.idleHome || CinemaCurtainPhase.dimmingToBlack => 1,
    CinemaCurtainPhase.returningHome => _ease.value,
    _ => 0,
  };

  bool get _visible =>
      widget.mediaVisibleListenable?.value ?? widget.mediaVisible;
  bool get _opening => widget.openingMediaNotifier.value.isOpening;
  bool get _waiting =>
      _phase == CinemaCurtainPhase.dimmingToBlack ||
      _phase == CinemaCurtainPhase.curtainHolding;

  bool get _ready {
    if (!_visible || _opening) return false;
    final state = widget.playbackStateListenable.value;
    return state.status == PlaybackStatus.playing ||
        state.status == PlaybackStatus.paused ||
        state.status == PlaybackStatus.completed ||
        state.position > Duration.zero ||
        state.duration > Duration.zero;
  }

  void _listen() {
    _signals = Listenable.merge([
      widget.mediaVisibleListenable,
      widget.openingMediaNotifier,
      widget.playbackStateListenable,
    ])..addListener(_sync);
  }

  @override
  void initState() {
    super.initState();
    _listen();
    if (_opening) {
      _enter(CinemaCurtainPhase.curtainHolding);
    } else if (_visible) {
      _phase = CinemaCurtainPhase.idlePlayback;
    }
    _syncWorkspace();
    _notifySuppression();
  }

  void _syncWorkspace() {
    widget.workspaceOpacity?.parent = switch (_phase) {
      CinemaCurtainPhase.idleHome => kAlwaysCompleteAnimation,
      CinemaCurtainPhase.dimmingToBlack => _lift,
      CinemaCurtainPhase.returningHome => _ease,
      _ => kAlwaysDismissedAnimation,
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _light = VelaAppearanceScope.of(context).isLight;
    _reduce =
        VelaAppearanceScope.of(context).reduceMotion ||
        MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(CinemaCurtainTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    _playbackSlot = null;
    if (widget.workspaceOpacity != oldWidget.workspaceOpacity) {
      oldWidget.workspaceOpacity?.parent = null;
      _syncWorkspace();
    }
    if (oldWidget.mediaVisibleListenable != widget.mediaVisibleListenable ||
        oldWidget.openingMediaNotifier != widget.openingMediaNotifier ||
        oldWidget.playbackStateListenable != widget.playbackStateListenable) {
      _signals.removeListener(_sync);
      _listen();
    }
    _sync();
  }

  void _notifySuppression() {
    final suppress =
        _waiting || (_phase == CinemaCurtainPhase.liftingCurtain && _revealed);
    if (suppress == _suppressed) return;
    _suppressed = suppress;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _suppressed == suppress) {
          widget.onSuppressLoadingOverlayChanged?.call(suppress);
        }
      });
    } else {
      widget.onSuppressLoadingOverlayChanged?.call(suppress);
    }
  }

  void _tick() {
    // A busy first frame can consume the entire transition before vsync starts.
    final start = _firstFrame;
    _firstFrame = null;
    if (_motion.value >= 1 ||
        (start != null &&
            SchedulerBinding.instance.currentSystemFrameTimeStamp - start >=
                _motion.duration!)) {
      if (!_light || _phase != CinemaCurtainPhase.returningHome || _motion.value < 1) {
        _sync(completed: true);
        return;
      }
      // Deliver the last light navigation opacity before detaching the proxy.
      // Switching to an equal value inside this tick would skip its listener.
      scheduleMicrotask(() {
        if (mounted && _phase == CinemaCurtainPhase.returningHome && _motion.value >= 1) {
          _sync(completed: true);
        }
      });
    }
  }

  void _cancelTimers() {
    _reveal?.cancel();
    _timeout?.cancel();
  }

  void _enter(CinemaCurtainPhase next) {
    final continuingDim =
        _phase == CinemaCurtainPhase.dimmingToBlack &&
        next == CinemaCurtainPhase.curtainHolding &&
        (!_opening || identical(_request, widget.openingMediaNotifier.value));
    _motion.stop();
    _firstFrame = null;
    _phase = next;
    _dimPainted = false;
    _timedOut = false;
    if (!continuingDim) {
      _cancelTimers();
      if (next != CinemaCurtainPhase.liftingCurtain) _revealed = false;
      if (_waiting) {
        _request = widget.openingMediaNotifier.value;
        _reveal = Timer(widget.loadingRevealDelay, () {
          setState(() => _revealed = true);
        });
      }
    }
    if (next == CinemaCurtainPhase.curtainHolding) {
      _timeout = Timer(widget.maxHoldTimeout, () {
        _timedOut = true;
        _sync();
      });
    }
    final duration = switch (next) {
      CinemaCurtainPhase.dimmingToBlack =>
        _light &&
                widget.dimDuration == CinemaCurtainTransition.defaultDimDuration
            ? const Duration(milliseconds: 110)
            : widget.dimDuration,
      CinemaCurtainPhase.liftingCurtain => widget.liftDuration,
      CinemaCurtainPhase.returningHome => widget.returnDuration,
      _ => null,
    };
    if (duration != null) {
      _motion.duration = duration;
      _motion.reset();
      // The first home frame mounts at opacity zero before the first step.
      if (!_light || next != CinemaCurtainPhase.returningHome) {
        _firstFrame = SchedulerBinding.instance.currentSystemFrameTimeStamp;
      }
      _motion.forward();
    }
    _syncWorkspace();
    _notifySuppression();
    setState(() {});
  }

  void _sync({bool completed = false}) {
    if (_expired != null) {
      if (!_visible && identical(_expired, widget.openingMediaNotifier.value)) {
        return;
      }
      _expired = null;
    }
    final newOpen =
        _opening && !identical(_request, widget.openingMediaNotifier.value);
    if (_waiting && newOpen) {
      // Never spend the new session's budget on an older open.
      _enter(_phase);
      return;
    }
    if (!_visible && !_opening) {
      if (_phase == CinemaCurtainPhase.idleHome) return;
      if (_phase == CinemaCurtainPhase.returningHome &&
          !_reduce &&
          !completed) {
        return;
      }
      final fromPlayback =
          _phase == CinemaCurtainPhase.idlePlayback ||
          _phase == CinemaCurtainPhase.liftingCurtain;
      _enter(
        fromPlayback && !_reduce
            ? CinemaCurtainPhase.returningHome
            : CinemaCurtainPhase.idleHome,
      );
      return;
    }

    switch (_phase) {
      case CinemaCurtainPhase.idlePlayback:
      case CinemaCurtainPhase.liftingCurtain:
        if (_visible) {
          if (_phase == CinemaCurtainPhase.liftingCurtain) {
            if (newOpen) {
              _enter(CinemaCurtainPhase.curtainHolding);
            } else if (_reduce || completed) {
              _enter(CinemaCurtainPhase.idlePlayback);
            }
          }
          return;
        }
        _enter(CinemaCurtainPhase.curtainHolding);
      case CinemaCurtainPhase.idleHome:
      case CinemaCurtainPhase.returningHome:
        if (!_reduce) {
          _enter(CinemaCurtainPhase.dimmingToBlack);
        } else {
          _enter(
            _ready
                ? CinemaCurtainPhase.idlePlayback
                : CinemaCurtainPhase.curtainHolding,
          );
        }
      case CinemaCurtainPhase.dimmingToBlack:
        if (!_reduce && !completed && (_light || _dimPainted || !_ready)) {
          return;
        }
        if (!_ready || (_light && !_reduce)) {
          _enter(CinemaCurtainPhase.curtainHolding);
          if (_light && _ready) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _phase == CinemaCurtainPhase.curtainHolding) {
                _sync();
              }
            });
          }
        } else {
          _liftWhenVisible();
        }
      case CinemaCurtainPhase.curtainHolding:
        if (_light && _timedOut && !_visible) {
          _expired = widget.openingMediaNotifier.value;
          _enter(CinemaCurtainPhase.idleHome);
        } else if (_ready || _timedOut) {
          _liftWhenVisible();
        }
    }
  }

  void _liftWhenVisible() {
    if (_visible) {
      _enter(
        _reduce
            ? CinemaCurtainPhase.idlePlayback
            : CinemaCurtainPhase.liftingCurtain,
      );
    }
  }

  @override
  void dispose() {
    _cancelTimers();
    _signals.removeListener(_sync);
    widget.workspaceOpacity?.parent = null;
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget home() =>
        KeyedSubtree(key: _homeSlotKey, child: widget.homeBuilder(context));
    final tokens = VelaAppearanceScope.of(context);
    Widget playback() {
      final stage = _playbackSlot ??= Builder(
        key: _playbackSlotKey,
        builder: widget.playbackBuilder,
      );
      return VelaDarkroomOverride(active: true, child: stage);
    }

    final scrim = ColoredBox(
      key: ValueKey('cinema-curtain-scrim'),
      color: tokens.curtainColor,
    );
    switch (_phase) {
      case CinemaCurtainPhase.idleHome:
        return home();
      case CinemaCurtainPhase.idlePlayback:
        return playback();
      case CinemaCurtainPhase.dimmingToBlack:
      case CinemaCurtainPhase.returningHome:
        final dim = _phase == CinemaCurtainPhase.dimmingToBlack;
        _dimPainted = dim;
        final content = ScaleTransition(
          scale: dim ? _dimScale : _returnScale,
          child: home(),
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              key: ValueKey(
                dim
                    ? 'cinema-curtain-home-backdrop'
                    : 'cinema-curtain-return-backdrop',
              ),
              color: tokens.isLight
                  ? tokens.curtainColor
                  : tokens.stageMaskColor,
            ),
            if (dim)
              content
            else
              FadeTransition(opacity: _ease, child: content),
            if (dim) FadeTransition(opacity: _ease, child: scrim),
          ],
        );
      case CinemaCurtainPhase.curtainHolding:
      case CinemaCurtainPhase.liftingCurtain:
        final lifting = _phase == CinemaCurtainPhase.liftingCurtain;
        final curtain = Stack(
          fit: StackFit.expand,
          children: [
            scrim,
            if (_revealed)
              IgnorePointer(
                child: TweenAnimationBuilder<double>(
                  duration: _reduce
                      ? Duration.zero
                      : const Duration(milliseconds: 180),
                  tween: Tween(begin: _reduce ? 1.0 : 0.0, end: 1.0),
                  curve: Curves.easeOut,
                  builder: (_, opacity, child) =>
                      Opacity(opacity: opacity, child: child),
                  child: VelaDarkroomOverride(
                    active: true,
                    child: _RestrainedCurtainLoader(
                      displayTitle: _request?.displayTitle ?? '',
                    ),
                  ),
                ),
              ),
          ],
        );
        return Stack(
          fit: StackFit.expand,
          children: [
            if (widget.mediaVisibleListenable case final visibility?)
              ValueListenableBuilder<bool>(
                valueListenable: visibility,
                builder: (_, visible, _) =>
                    visible ? playback() : const SizedBox.shrink(),
              )
            else if (_visible)
              playback(),
            if (lifting)
              IgnorePointer(
                child: FadeTransition(opacity: _lift, child: curtain),
              )
            else
              curtain,
          ],
        );
    }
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
            const VelaLoadingIndicator(size: 18),
            if (displayTitle.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: VelaAppearanceScope.of(context).textMutedColor,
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
