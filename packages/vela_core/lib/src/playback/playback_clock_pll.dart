import 'dart:math' as math;

/// Monotonic phase-locked playback clock for high-refresh (120Hz+) danmaku
/// interpolation.
///
/// Smoothly absorbs small backend position jitter (`|drift| < hardSyncThreshold`)
/// via bounded exponential offset decay so [positionAt] never jumps backward
/// during steady forward playback (`isPlaying && rate > 0`), while immediately
/// hard-syncing on seeks, play/pause flips, rate changes, and large drifts.
class PlaybackClockPll {
  PlaybackClockPll({
    this.hardSyncThreshold = const Duration(milliseconds: 120),
    this.convergenceTimeConstant = const Duration(milliseconds: 220),
  });

  final Duration hardSyncThreshold;
  final Duration convergenceTimeConstant;

  static const double _maxSkewFraction = 0.5;
  static const double _rateEpsilon = 1e-6;

  bool _initialized = false;
  int _anchorPositionUs = 0;
  int _anchorElapsedUs = 0;
  double _initialErrorUs = 0.0;
  double _effectiveTauUs = 1.0;
  int _lastSamplePositionUs = 0;
  int _lastOutputUs = 0;
  double _rate = 1.0;
  bool _isPlaying = false;
  int _durationUs = 0;

  /// Immediately snaps the clock to [position] at [monotonicElapsedUs].
  void hardSync({
    required Duration position,
    required int monotonicElapsedUs,
    required double rate,
    required bool isPlaying,
    Duration duration = Duration.zero,
  }) {
    _durationUs = _normalizeDurationUs(duration);
    final clampedPosUs = _clampPositionUs(position.inMicroseconds);
    _initialized = true;
    _anchorPositionUs = clampedPosUs;
    _anchorElapsedUs = monotonicElapsedUs;
    _initialErrorUs = 0.0;
    _effectiveTauUs = _resolveBaseTauUs();
    _lastSamplePositionUs = clampedPosUs;
    _lastOutputUs = clampedPosUs;
    _rate = rate;
    _isPlaying = isPlaying;
  }

  /// Incorporates a backend position sample at [monotonicElapsedUs].
  void updateSample({
    required Duration samplePosition,
    required int monotonicElapsedUs,
    required double rate,
    required bool isPlaying,
    Duration duration = Duration.zero,
  }) {
    if (!_initialized) {
      hardSync(
        position: samplePosition,
        monotonicElapsedUs: monotonicElapsedUs,
        rate: rate,
        isPlaying: isPlaying,
        duration: duration,
      );
      return;
    }

    final nextDurationUs = _normalizeDurationUs(duration);
    final clampedSampleUs = _clampPositionUsWithDuration(
      samplePosition.inMicroseconds,
      nextDurationUs,
    );
    final thresholdUs = hardSyncThreshold.inMicroseconds;

    final stateChanged = isPlaying != _isPlaying ||
        (rate - _rate).abs() > _rateEpsilon ||
        !isPlaying ||
        rate <= 0.0;
    final backwardSampleJump = _lastSamplePositionUs - clampedSampleUs;
    final currentDisplayUs = positionAt(monotonicElapsedUs).inMicroseconds;
    final driftUs = clampedSampleUs - currentDisplayUs;

    if (stateChanged ||
        thresholdUs <= 0 ||
        driftUs.abs() >= thresholdUs ||
        backwardSampleJump >= thresholdUs) {
      hardSync(
        position: Duration(microseconds: clampedSampleUs),
        monotonicElapsedUs: monotonicElapsedUs,
        rate: rate,
        isPlaying: isPlaying,
        duration: duration,
      );
      return;
    }

    _durationUs = nextDurationUs;
    final clampedCurrentDisplayUs = _clampPositionUs(currentDisplayUs);
    final errorUs = (clampedCurrentDisplayUs - clampedSampleUs).toDouble();

    _anchorPositionUs = clampedSampleUs;
    _anchorElapsedUs = monotonicElapsedUs;
    _initialErrorUs = errorUs;
    _effectiveTauUs = _resolveEffectiveTauUs(errorUs.abs(), rate);
    _lastSamplePositionUs = clampedSampleUs;
    _lastOutputUs = clampedCurrentDisplayUs;
  }

  /// Evaluates the phase-locked playback position at [monotonicElapsedUs].
  Duration positionAt(int monotonicElapsedUs) {
    if (!_initialized) return Duration.zero;
    if (!_isPlaying || _rate <= 0.0) {
      return Duration(microseconds: _clampPositionUs(_anchorPositionUs));
    }

    final dtUs = math.max(0, monotonicElapsedUs - _anchorElapsedUs);
    final targetUs = _anchorPositionUs + dtUs * _rate;
    final decayedErrorUs = _initialErrorUs == 0.0
        ? 0.0
        : _initialErrorUs * math.exp(-dtUs / _effectiveTauUs);
    var outUs = (targetUs + decayedErrorUs).round();
    if (outUs < _lastOutputUs) {
      outUs = _lastOutputUs;
    }
    outUs = _clampPositionUs(outUs);
    if (outUs > _lastOutputUs) {
      _lastOutputUs = outUs;
    }
    return Duration(microseconds: outUs);
  }

  double _resolveBaseTauUs() {
    final raw = convergenceTimeConstant.inMicroseconds.toDouble();
    return raw > 1.0 ? raw : 1.0;
  }

  double _resolveEffectiveTauUs(double absErrorUs, double rate) {
    final baseTau = _resolveBaseTauUs();
    if (absErrorUs <= 0.0 || rate <= 0.0) return baseTau;
    final minTauForNonReversal = absErrorUs / (_maxSkewFraction * rate);
    return math.max(baseTau, minTauForNonReversal);
  }

  static int _normalizeDurationUs(Duration duration) =>
      duration > Duration.zero ? duration.inMicroseconds : 0;

  int _clampPositionUs(int positionUs) =>
      _clampPositionUsWithDuration(positionUs, _durationUs);

  static int _clampPositionUsWithDuration(int positionUs, int durationUs) {
    if (positionUs < 0) return 0;
    if (durationUs > 0 && positionUs > durationUs) return durationUs;
    return positionUs;
  }
}
