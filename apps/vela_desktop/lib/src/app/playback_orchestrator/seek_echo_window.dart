import 'package:vela_core/vela_core.dart';

/// PlaybackState has no seek ID. Only this window owns the previous targets
/// and the position that could be either a stale echo or a new acknowledgement.
final class SeekEchoWindow {
  static const _windowMs = 2000;
  int _generation = -1;
  int _until = 0;
  Duration? _target;
  Duration? _held;
  var _oldTargets = <Duration>{};
  ({int until, Set<Duration> targets})? _previous;
  void Function()? _release;
  bool _succeeded = false;

  bool active(int generation, int now) => _generation == generation && now < _until;
  bool get hasHeld => _held != null;
  Duration base(Duration position) => _target ?? position;

  void clear({bool rejected = false}) {
    final previous = rejected ? _previous : null;
    if (previous == null) _generation = -1;
    _until = previous?.until ?? 0;
    _oldTargets = previous?.targets ?? <Duration>{};
    _previous = null;
    _release = null;
    _target = null;
    _held = null;
  }

  void begin(int generation, int now, Duration position, Duration target, void Function()? release) {
    final current = active(generation, now);
    _previous = current && _oldTargets.isNotEmpty ? (until: _until, targets: _oldTargets) : null;
    _oldTargets = current ? {..._oldTargets, _target ?? position} : <Duration>{};
    if (release != null) _oldTargets.add(position);
    while (_oldTargets.length > 32) {
      _oldTargets.remove(_oldTargets.first);
    }
    _oldTargets.remove(target);
    _generation = generation;
    _until = now + _windowMs;
    _target = target;
    _release = release;
    _held = null;
    _succeeded = false;
  }

  Duration? succeed() {
    _succeeded = true;
    final held = _held;
    _held = null;
    if (held != null) _target = null;
    if (_target == null) _release?.call();
    return held;
  }

  PlaybackState filter(PlaybackState state, PlaybackState playback, int now) {
    if (state.status == PlaybackStatus.error || state.status == PlaybackStatus.completed) {
      clear();
      return state;
    }
    final buffering = state.status == PlaybackStatus.buffering;
    if (!state.isPlaying && state.status != PlaybackStatus.paused && !buffering) return state;
    final target = _target;
    bool near(Duration p) => (state.position - p).abs().inMilliseconds <= 500;
    final head = _release != null && target == Duration.zero && state.position <= const Duration(seconds: 3);
    final elapsedMs = _windowMs + now - _until;
    final advanced = (state.position - playback.position).inMilliseconds;
    final jumped = advanced < 0 || advanced > elapsedMs * playback.rate + 500;
    if (target != null && (near(target) || head) && (_release == null || !_oldTargets.contains(state.position))) {
      final previous = _previous;
      // A first seek can publish a discontinuity before the backend
      // rejects it, even without a prior target or a protected bookmark.
      final overlaps = previous != null && now < previous.until && previous.targets.any(near);
      if ((!_succeeded && jumped) || ((!_succeeded || buffering) && overlaps)) {
        if (!buffering) _held = state.position;
        return state.copyWith(position: playback.position);
      }
      if (!buffering) {
        _target = null;
        if (_succeeded) _release?.call();
      }
    } else if (((target != null && _held == null) || jumped) && _oldTargets.any(near)) {
      return state.copyWith(position: playback.position);
    }
    if (state.position != playback.position) _held = null;
    return state;
  }
}
