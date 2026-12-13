import 'danmu_api_models.dart';
import 'sidecar_process_lifecycle.dart';

/// Per-endpoint circuit breaker for the danmaku HTTP fan-out.
///
/// Transport-level failures (timeouts, refused connections, 5xx) increment a
/// consecutive-failure counter. Once [failureThreshold] is reached the
/// endpoint is skipped for [cooldown]; afterwards exactly one half-open probe
/// is allowed, and a successful probe resets the endpoint. Keeping this per
/// endpoint means one wedged proxy cannot slow down or poison the healthy
/// local sidecar.
class _ServerBreaker {
  _ServerBreaker({
    required this.generation,
    required this.failureThreshold,
    required this.cooldown,
    required this.clock,
  });

  final int generation;
  final int failureThreshold;
  final Duration cooldown;
  final DateTime Function() clock;

  int _consecutiveFailures = 0;
  DateTime? _openedAt;
  bool _probeInFlight = false;

  bool get isOpen => _openedAt != null;

  bool tryAcquire() {
    final openedAt = _openedAt;
    if (openedAt == null) return true;
    if (_probeInFlight) return false;
    if (clock().difference(openedAt) < cooldown) return false;
    _probeInFlight = true;
    return true;
  }

  void recordSuccess() {
    _consecutiveFailures = 0;
    _openedAt = null;
    _probeInFlight = false;
  }

  void recordFailure() {
    _probeInFlight = false;
    _consecutiveFailures++;
    if (_consecutiveFailures >= failureThreshold) {
      _openedAt = clock();
    }
  }
}

class DanmuRequestPolicy {
  DanmuRequestPolicy({
    required this._lifecycle,
    required this.clock,
    required this.searchRequestTimeout,
    required this.searchDeadline,
    required this.matchRequestTimeout,
    required this.matchDeadline,
    required this.episodeRequestTimeout,
    required this.commentRequestTimeout,
    required this.circuitFailureThreshold,
    required this.circuitCooldown,
  });

  final SidecarProcessLifecycle _lifecycle;
  final DateTime Function() clock;
  final Duration searchRequestTimeout;
  final Duration searchDeadline;
  final Duration matchRequestTimeout;
  final Duration matchDeadline;
  final Duration episodeRequestTimeout;
  final Duration commentRequestTimeout;
  final int circuitFailureThreshold;
  final Duration circuitCooldown;

  final Map<String, _ServerBreaker> _breakers = <String, _ServerBreaker>{};
  int _nextBreakerGeneration = 0;

  int get generation => _lifecycle.generation;
  bool isCurrent(int generation) => _lifecycle.isCurrent(generation);

  static Duration discoveryDeadline(Duration deadline) =>
      deadline <= Duration.zero ? Duration.zero : deadline - deadline ~/ 4;

  Duration commentBudget(Duration? timeoutOverride) {
    return (timeoutOverride != null &&
            timeoutOverride > Duration.zero &&
            timeoutOverride < commentRequestTimeout)
        ? timeoutOverride
        : commentRequestTimeout;
  }

  static String normalizeUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  static String _breakerKey(String url) => normalizeUrl(url).toLowerCase();

  _ServerBreaker _breakerFor(String key) => _breakers.putIfAbsent(
        key,
        () => _ServerBreaker(
          generation: ++_nextBreakerGeneration,
          failureThreshold: circuitFailureThreshold,
          cooldown: circuitCooldown,
          clock: clock,
        ),
      );

  // Health checks can reset one endpoint without advancing the lifecycle.
  // Retire its breaker and never reuse a generation, even after a full clear.
  void resetBreaker(String url) => _breakers.remove(_breakerKey(url));

  void clearBreakers() => _breakers.clear();

  /// Whether [serverUrl] is currently circuit-open and therefore skipped.
  bool isServerCircuitOpen(String serverUrl) =>
      _breakers[_breakerKey(serverUrl)]?.isOpen ?? false;

  /// Remaining wall-clock budget, capped by the per-request timeout.
  Duration remainingBudget(
    DateTime startedAt,
    Duration deadline,
    Duration cap,
  ) {
    final remaining = deadline - clock().difference(startedAt);
    if (remaining <= Duration.zero) return Duration.zero;
    return remaining < cap ? remaining : cap;
  }

  /// Runs [call] behind the per-endpoint breaker with a hard [budget].
  ///
  /// Transport errors are contained here so one failed endpoint can never
  /// abort a fan-out that other endpoints may satisfy.
  Future<DanmuServerOutcome<T>> guarded<T>(
    int generation,
    DanmuServer server,
    Duration budget,
    Future<T> Function(Duration budget) call,
  ) async {
    if (!isCurrent(generation) || budget <= Duration.zero) {
      return DanmuServerOutcome<T>.skipped();
    }
    final key = _breakerKey(server.url);
    final breaker = _breakerFor(key);
    if (!breaker.tryAcquire()) return DanmuServerOutcome<T>.skipped();
    bool ownsBreaker() => _breakers[key]?.generation == breaker.generation;

    _lifecycle.beginRequest();
    try {
      final value = await call(budget);
      if (!isCurrent(generation)) return DanmuServerOutcome<T>.skipped();
      if (ownsBreaker()) breaker.recordSuccess();
      return DanmuServerOutcome<T>.success(value);
    } catch (_) {
      if (!isCurrent(generation) || !ownsBreaker()) {
        return DanmuServerOutcome<T>.skipped();
      }
      breaker.recordFailure();
      return DanmuServerOutcome<T>.failure();
    } finally {
      _lifecycle.endRequest();
    }
  }
}
