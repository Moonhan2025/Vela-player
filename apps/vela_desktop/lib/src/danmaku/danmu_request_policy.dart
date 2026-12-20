import 'dart:async';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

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
  int _hitCount = 0;
  DanmakuSourceHealthState _lastOutcome = DanmakuSourceHealthState.unqueried;
  String? _lastErrorCode;

  bool get isOpen => _openedAt != null;
  int get consecutiveFailures => _consecutiveFailures;
  int get hitCount => _hitCount;
  DanmakuSourceHealthState get lastOutcome => _lastOutcome;
  String? get lastErrorCode => _lastErrorCode;

  int cooldownRemainingMs() {
    final openedAt = _openedAt;
    if (openedAt == null) return 0;
    final remaining = cooldown - clock().difference(openedAt);
    return remaining > Duration.zero ? remaining.inMilliseconds : 0;
  }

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
    _lastErrorCode = null;
    _hitCount++;
    _lastOutcome = DanmakuSourceHealthState.hit;
  }

  void recordRejection(String code) {
    _lastErrorCode = code;
    _lastOutcome = DanmakuSourceHealthState.unavailable;
    releaseProbe();
  }

  void releaseProbe() {
    _probeInFlight = false;
  }

  void recordFailure(
    String errorCode, {
    DanmakuSourceHealthState outcome = DanmakuSourceHealthState.unavailable,
  }) {
    _probeInFlight = false;
    _consecutiveFailures++;
    _lastErrorCode = errorCode;
    _lastOutcome = outcome;
    if (_consecutiveFailures >= failureThreshold) {
      _openedAt = clock();
      _lastOutcome = DanmakuSourceHealthState.cooldown;
    }
  }
}

/// One lookup owns this signal, including its parallel endpoint requests.
/// Only server cooldowns and lifecycle generations belong to the policy.
final class DanmuMatchRun {
  DanmuMatchRun({this._isCurrent});
  final bool Function()? _isCurrent;
  bool get active => _isCurrent?.call() ?? true;
  bool rateLimited = false;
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
  // Quota is shared across discovery, bound reads and automatic comments.
  // Neither a successful sibling request nor a health probe restores quota.
  final _limitedUntil = <String, DateTime>{};
  final _supplementUntil = <String, DateTime>{};

  bool supplementLimited(DanmuServer server) =>
      _supplementUntil[_breakerKey(server.url)]?.isAfter(clock()) ?? false;

  bool rateLimited(DanmuServer server) =>
      _limitedUntil[_breakerKey(server.url)]?.isAfter(clock()) ?? false;
  int _nextBreakerGeneration = 0;
  int _policyGeneration = 0;
  int _pauseDepth = 0;

  bool get isAutoDispatchPaused => _pauseDepth > 0;

  void pauseAutoDispatch() {
    _pauseDepth++;
  }

  void resumeAutoDispatch() {
    if (_pauseDepth > 0) _pauseDepth--;
  }

  int get generation => _lifecycle.generation + _policyGeneration;

  int advanceGeneration() {
    _policyGeneration++;
    return generation;
  }

  bool isCurrent(int generation) =>
      !_lifecycle.isDisposed && !isAutoDispatchPaused && generation == this.generation;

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

  String _breakerKey(String url) =>
      _lifecycle.endpointFor(normalizeUrl(url)).toLowerCase();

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

  void clearBreakers() {
    _breakers.clear();
    _limitedUntil.clear();
    _supplementUntil.clear();
  }

  /// Whether [serverUrl] is currently circuit-open and therefore skipped.
  bool isServerCircuitOpen(String serverUrl) =>
      _breakers[_breakerKey(serverUrl)]?.isOpen ?? false;

  /// Read-only snapshot of [server]'s client-side endpoint breaker state.
  DanmuEndpointBreakerSnapshot endpointBreakerSnapshot(DanmuServer server) {
    final normalized = _lifecycle.endpointFor(normalizeUrl(server.url));
    final breaker = _breakers[normalized.toLowerCase()];
    if (breaker == null) {
      return DanmuEndpointBreakerSnapshot(
        serverUrl: normalized,
        serverLabel: server.label,
      );
    }
    return DanmuEndpointBreakerSnapshot(
      serverUrl: normalized,
      serverLabel: server.label,
      consecutiveFailures: breaker.consecutiveFailures,
      cooldownRemainingMs: breaker.cooldownRemainingMs(),
      isOpen: breaker.isOpen,
      hitCount: breaker.hitCount,
      lastOutcome: breaker.lastOutcome,
      lastErrorCode: breaker.lastErrorCode,
    );
  }

  /// Read-only snapshots for every configured endpoint in order.
  List<DanmuEndpointBreakerSnapshot> allEndpointBreakerSnapshots(
    Iterable<DanmuServer> servers,
  ) {
    final seen = <String>{};
    final out = <DanmuEndpointBreakerSnapshot>[];
    for (final server in servers) {
      final key = _breakerKey(server.url);
      if (key.isEmpty || !seen.add(key)) continue;
      out.add(endpointBreakerSnapshot(server));
    }
    return out;
  }

  static String classifyErrorCode(Object error) {
    if (error is DanmuHttpStatusException) return error.errorCode;
    if (error is TimeoutException) return 'timeout';
    if (error is SocketException) return 'network_error';
    if (error is HttpException) return 'http_error';
    if (error is FormatException) return 'parse_error';
    return 'request_failed';
  }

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
    Future<T> Function(Duration budget) call, {
    bool Function(Object error)? countsAsBreakerFailure,
    Set<String>? timedOutEndpoints,
    bool explicitRetry = false,
    bool supplement = false,
    DanmuMatchRun? run,
  }) async {
    if (run?.active == false || !isCurrent(generation) || budget <= Duration.zero) {
      return DanmuServerOutcome<T>.skipped();
    }
    final key = _breakerKey(server.url);
    if (!explicitRetry && rateLimited(server)) {
      run?.rateLimited = true;
      return DanmuServerOutcome<T>.skipped(errorCode: 'http_429');
    }
    final blockedAtStart = _limitedUntil[key];
    final breaker = _breakerFor(key);
    if (!breaker.tryAcquire()) {
      return DanmuServerOutcome<T>.skipped(errorCode: breaker.lastErrorCode);
    }
    bool ownsBreaker() => _breakers[key]?.generation == breaker.generation;

    _lifecycle.beginRequest();
    try {
      final value = await call(budget);
      if (!isCurrent(generation)) return DanmuServerOutcome<T>.skipped();
      if (ownsBreaker()) {
        breaker.recordSuccess();
        if (explicitRetry && identical(_limitedUntil[key], blockedAtStart)) {
          _limitedUntil.remove(key);
        }
      }
      return DanmuServerOutcome<T>.success(value);
    } catch (error) {
      if (!isCurrent(generation) || !ownsBreaker()) {
        return DanmuServerOutcome<T>.skipped();
      }
      final code = classifyErrorCode(error);
      if (code == 'http_429' && supplement) {
        final now = clock();
        _supplementUntil.removeWhere((_, until) => !until.isAfter(now));
        _supplementUntil[key] = now.add(circuitCooldown);
      }
      if (code == 'http_429' && !supplement) {
        run?.rateLimited = true;
        final now = clock();
        _limitedUntil.removeWhere((_, until) => !until.isAfter(now));
        _limitedUntil[key] = now.add(circuitCooldown);
      }
      final shouldCount = countsAsBreakerFailure?.call(error) ??
          (error is! DanmuHttpStatusException || error.countsAsBreakerFailure);
      // Parallel aliases share one wall-clock deadline. Expiring that one
      // deadline must not consume the endpoint's entire failure threshold.
      final repeatedTimeout = error is TimeoutException &&
          timedOutEndpoints != null && !timedOutEndpoints.add(key);
      if (shouldCount && !repeatedTimeout) {
        final outcome = error is TimeoutException
            ? DanmakuSourceHealthState.timeout
            : DanmakuSourceHealthState.unavailable;
        breaker.recordFailure(code, outcome: outcome);
      } else if (code == 'http_403' || code == 'http_404') {
        breaker.recordRejection(code);
      } else {
        // A rejected request is not a transport failure. A half-open probe
        // still has to release its slot for the next legitimate request.
        breaker.releaseProbe();
      }
      return DanmuServerOutcome<T>.failure(errorCode: code);
    } finally {
      _lifecycle.endRequest();
    }
  }
}
