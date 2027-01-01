import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'sidecar_process_lifecycle.dart';

/// Preserve Retry-After without exposing the raw header in logs or UI.
final class DanmuRateLimitException extends DanmuDirectUrlRejectedException {
  DanmuRateLimitException(this._retryAfter, {String? directCode})
      : super(
          statusCode: 429,
          errorCode: directCode ?? 'http_429',
          endpointLabel: directCode == null ? 'danmaku_api' : 'direct_url',
        );

  final String? _retryAfter;

  DateTime? retryAt(DateTime now) {
    final value = _retryAfter?.trim() ?? '';
    if (value.isEmpty) return null;
    if (RegExp(r'^\d+$').hasMatch(value)) {
      final seconds = int.tryParse(value);
      if (seconds == null || seconds > (8640000000000000 - now.millisecondsSinceEpoch) ~/ 1000) return null;
      return now.add(Duration(seconds: seconds));
    }
    try {
      return HttpDate.parse(value);
    } on HttpException {
      return null;
    }
  }
}

final class DanmuTlsException extends http.ClientException {
  DanmuTlsException() : super('TLS handshake failed');
}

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
  Object? sidecarSessionId;
  void Function()? onBindingReady;
  final _cancel = Completer<void>();
  Future<void> get cancelled => _cancel.future;
  bool get active => !_cancel.isCompleted && (_isCurrent?.call() ?? true);

  void cancel() {
    if (!_cancel.isCompleted) _cancel.complete();
  }

  bool rateLimited = false;
  bool incompleteSearch = false;
  String? failureCode;
  DateTime? retryAt;

  void noteQuota(DateTime until, {required bool cached}) {
    rateLimited = true;
    failureCode = cached ? 'quota_cooldown' : 'http_429';
    retryAt = until;
  }

  void acceptPrimary() {
    rateLimited = false;
    failureCode = null;
    retryAt = null;
  }
}

/// One manual lookup owns its deadline and feedback, never the shared pool.
final class DanmuManualQuery extends DanmuMatchRun {

  SidecarFailureKind? startupFailure;
  bool preparing = true;
  Duration _limit = const Duration(seconds: 15);
  final _elapsed = Stopwatch();
  void start(Duration budget) {
    _limit = budget;
    _elapsed.start();
  }

  // Let the request policy classify the timeout before the outer guard fires.
  Duration cap(Duration timeout) {
    final left = _limit - _elapsed.elapsed - const Duration(milliseconds: 100);
    return left < timeout ? left : timeout;
  }

  /// Service-wide health at readback, not a list of hits for this keyword.
  List<DanmakuSourceStatusSnapshot> sourceHealth = const [];
  List<String> missingCapabilities = const [];
  List<String> aliases = const [];
  bool unprotected = false;
  bool unknownProtection = false;
  bool timedOut = false;
  bool failed = false;
  bool partialCooldown = false;
  bool allSourcesInCooldown = false;
  bool hasHealthyEndpoint = false;
  int cooldownMs = 0;

  void observe(DanmuServerOutcome<Object?> outcome, DanmuEndpointBreakerSnapshot snapshot) {
    if (outcome.value != null) {
      hasHealthyEndpoint = true;
      return;
    }
    if (snapshot.isOpen) recordCooldown(snapshot.cooldownRemainingMs);
    if (outcome.errorCode == 'timeout') {
      timedOut = true;
    } else if (outcome.errorCode == 'http_429') {
      rateLimited = true;
    } else {
      failed = true;
    }
  }

  /// Evaluates per-source health readback without emitting a global lockout
  /// when at least one enabled source remains healthy.
  void observeManagedSources(List<DanmuManagedSourceStatus> sources) {
    final enabled = sources.where((s) => s.enabled).toList();
    if (enabled.isEmpty) return;
    var cooling = 0;
    var healthy = 0;
    var maxCooldown = 0;
    for (final source in enabled) {
      if (source.state == DanmakuSourceHealthState.timeout) timedOut = true;
      if (source.state == DanmakuSourceHealthState.unavailable) failed = true;
      final isCooling = source.state == DanmakuSourceHealthState.cooldown ||
          source.cooldownRemainingMs > 0;
      if (isCooling) {
        cooling++;
        if (source.cooldownRemainingMs > maxCooldown) {
          maxCooldown = source.cooldownRemainingMs;
        }
      } else {
        healthy++;
      }
    }
    if (cooling > 0) {
      if (healthy == 0) {
        allSourcesInCooldown = true;
        recordCooldown(maxCooldown);
      } else {
        partialCooldown = true;
      }
    }
  }

  void recordCooldown(int ms) {
    if (ms > cooldownMs) cooldownMs = ms;
  }

  String? notice({required bool hasResults}) {
    final messages = <String>[];
    if (unprotected) {
      messages.add(missingCapabilities.isEmpty
          ? '当前弹幕服务版本较旧，请更新内置服务'
          : '当前弹幕服务缺少${missingCapabilities.join("、")}，请更新内置服务');
    } else if (unknownProtection) {
      messages.add('无法确认外部弹幕服务是否支持来源超时保护，请检查服务版本');
    }
    if (!unprotected && !unknownProtection && sourceHealth.isNotEmpty &&
        !sourceHealth.any((row) => row.providerManaged)) {
      messages.add('当前仅显示服务状态，无法查看各来源状态');
    }
    final globalCooldown = !hasResults &&
        (allSourcesInCooldown ||
            (cooldownMs > 0 && !partialCooldown && !hasHealthyEndpoint));
    final showPartialCooldown =
        (partialCooldown || (cooldownMs > 0 && !globalCooldown)) && !timedOut;
    if (startupFailure != null) {
      messages.add(switch (startupFailure!) {
        SidecarFailureKind.rateLimited => '弹幕服务请求过于频繁，请稍后重试',
        SidecarFailureKind.timeout => '弹幕服务未能响应，请稍后重试',
        SidecarFailureKind.portConflict => '弹幕服务端口被占用，请关闭冲突的服务后重试',
        _ => '弹幕服务启动失败，请检查服务文件',
      });
    } else if (rateLimited) {
      messages.add('弹幕服务请求过于频繁，请稍后重试');
    } else if (timedOut) {
      messages.add(hasResults ? '部分弹幕来源超时，已显示可用结果' : '弹幕来源请求超时，请检查弹幕代理或稍后重试');
    } else if (failed && !globalCooldown) {
      messages.add(hasResults ? '部分弹幕来源暂不可用，已显示可用结果' : '弹幕服务暂不可用：请稍后重试');
    }
    if (globalCooldown && cooldownMs > 0) {
      messages.add('弹幕来源暂不可用，请在 ${(cooldownMs / 1000).ceil()} 秒后重试');
    } else if (showPartialCooldown && !failed) {
      messages.add(hasResults ? '部分弹幕来源冷却中，已显示可用结果' : '部分弹幕来源冷却中，其余来源暂未找到结果');
    }
    return messages.isEmpty ? null : messages.join('。');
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
  // A speculative lookup can have only milliseconds left. Its timeout must
  // not consume a user's search attempts (or vice versa). Quota stays shared.
  final _manualBreakers = <String, _ServerBreaker>{};
  // Quota is shared across discovery, bound reads and automatic comments.
  // Neither a successful sibling request nor a health probe restores quota.
  final _limitedUntil = <String, ({DateTime until, bool serverDirected})>{};
  final _supplementUntil = <String, DateTime>{};

  bool supplementLimited(DanmuServer server) =>
      _supplementUntil[_breakerKey(server.url)]?.isAfter(clock()) ?? false;

  bool rateLimited(DanmuServer server) =>
      _limitedUntil[_breakerKey(server.url)]?.until.isAfter(clock()) ?? false;

  void noteExhausted(DanmuMatchRun run, List<DanmuServer> servers) {
    final deadlines = servers.map((s) => _limitedUntil[_breakerKey(s.url)]?.until).nonNulls;
    if (deadlines.isNotEmpty) {
      run.noteQuota(deadlines.reduce((a, b) => a.isBefore(b) ? a : b), cached: true);
    }
  }

  /// A saved numeric handle is meaningful only at its issuing endpoint.
  static DanmuServer? resolve(List<DanmuServer> servers, String? url) {
    final normalized = normalizeUrl(url ?? '');
    if (normalized.isEmpty) return servers.firstOrNull;
    return servers.where((s) => s.url == normalized).firstOrNull;
  }

  void retainServers(List<DanmuServer> servers) {
    final allowed = servers.map((server) => _breakerKey(server.url)).toSet();
    for (final breaker in [..._breakers.values, ..._manualBreakers.values]) {
      breaker.releaseProbe();
    }
    _limitedUntil.removeWhere((key, _) => !allowed.contains(key));
    _supplementUntil.removeWhere((key, _) => !allowed.contains(key));
    _breakers.removeWhere((key, _) => !allowed.contains(key));
    _manualBreakers.removeWhere((key, _) => !allowed.contains(key));
    advanceGeneration();
  }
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

  static const Duration externalSearchRequestTimeout = Duration(seconds: 20);
  static const Duration externalSearchDeadline = Duration(seconds: 25);

  static String normalizeUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  static bool isLoopbackUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.host.isEmpty) return false;
    final host = uri.host.toLowerCase();
    return host == 'localhost' || host == '127.0.0.1' || host == '::1' || host == '[::1]';
  }

  /// True for non-loopback external endpoints (excludes RFC 6761 test suffixes).
  static bool isExternalEndpointUrl(String rawUrl) {
    final normalized = normalizeUrl(rawUrl);
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty || isLoopbackUrl(normalized)) return false;
    final host = uri.host.toLowerCase();
    return !host.endsWith('.invalid') && !host.endsWith('.test');
  }

  Duration searchRequestTimeoutFor(String serverUrl) {
    if (searchRequestTimeout >= externalSearchRequestTimeout) return searchRequestTimeout;
    if (isExternalEndpointUrl(serverUrl) && searchRequestTimeout >= const Duration(seconds: 15)) {
      return externalSearchRequestTimeout;
    }
    return searchRequestTimeout;
  }

  Duration searchDeadlineFor(Iterable<DanmuServer> targets) {
    if (searchDeadline >= externalSearchDeadline) return searchDeadline;
    if (searchDeadline >= const Duration(seconds: 15) &&
        targets.any((t) => isExternalEndpointUrl(t.url))) {
      return externalSearchDeadline;
    }
    return searchDeadline;
  }

  String _breakerKey(String url) =>
      _lifecycle.endpointFor(normalizeUrl(url)).toLowerCase();

  _ServerBreaker _breakerFor(Map<String, _ServerBreaker> pool, String key) => pool.putIfAbsent(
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
  void resetBreaker(String url) {
    final key = _breakerKey(url);
    _breakers.remove(key);
    _manualBreakers.remove(key);
  }

  void clearBreakers() {
    _breakers.clear();
    _manualBreakers.clear();
    // A child restart cannot grant fresh quota on an external service.
    _limitedUntil.removeWhere((_, entry) => !entry.serverDirected || !entry.until.isAfter(clock()));
    _supplementUntil.clear();
  }

  /// Whether [serverUrl] is currently circuit-open and therefore skipped.
  bool isServerCircuitOpen(String serverUrl) =>
      _breakers[_breakerKey(serverUrl)]?.isOpen ?? false;

  /// Read-only snapshot of [server]'s client-side endpoint breaker state.
  DanmuEndpointBreakerSnapshot endpointBreakerSnapshot(DanmuServer server, {bool manual = false}) {
    final normalized = _lifecycle.endpointFor(normalizeUrl(server.url));
    final breaker = (manual ? _manualBreakers : _breakers)[normalized.toLowerCase()];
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
    Iterable<DanmuServer> servers, {
    bool manual = false,
  }) {
    final seen = <String>{};
    final out = <DanmuEndpointBreakerSnapshot>[];
    for (final server in servers) {
      final key = _breakerKey(server.url);
      if (key.isEmpty || !seen.add(key)) continue;
      out.add(endpointBreakerSnapshot(server, manual: manual));
    }
    return out;
  }

  static String classifyErrorCode(Object error) {
    if (error is DanmuHttpStatusException) return error.errorCode;
    if (error is DanmuTlsException || error is TlsException) return 'tls_failed';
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
    bool Function()? incomplete,
    Set<String>? timedOutEndpoints,
    bool explicitRetry = false,
    bool supplement = false,
    DanmuMatchRun? run,
  }) async {
    if (budget <= Duration.zero && run is DanmuManualQuery) run.timedOut = true;
    if (run?.active == false || !isCurrent(generation) || budget <= Duration.zero) {
      return DanmuServerOutcome<T>.skipped();
    }
    final key = _breakerKey(server.url);
    final blockedAtStart = _limitedUntil[key];
    if (blockedAtStart != null &&
        (!explicitRetry || blockedAtStart.serverDirected) && blockedAtStart.until.isAfter(clock())) {
      if (!supplement) run?.noteQuota(blockedAtStart.until, cached: true);
      return DanmuServerOutcome<T>.skipped(errorCode: 'http_429');
    }
    if (supplement && supplementLimited(server)) {
      return DanmuServerOutcome<T>.skipped(errorCode: 'http_429');
    }
    final pool = run is DanmuManualQuery ? _manualBreakers : _breakers;
    final breaker = _breakerFor(pool, key);
    if (!breaker.tryAcquire()) {
      if (!supplement && run?.rateLimited != true) run?.failureCode = 'circuit_open';
      return DanmuServerOutcome<T>.skipped(errorCode: breaker.lastErrorCode);
    }
    bool ownsBreaker() => pool[key]?.generation == breaker.generation;

    _lifecycle.beginRequest();
    try {
      final value = await call(budget);
      if (run?.active == false) {
        breaker.releaseProbe();
        return DanmuServerOutcome<T>.skipped();
      }
      if (!isCurrent(generation)) return DanmuServerOutcome<T>.skipped();
      if (ownsBreaker()) {
        if (incomplete?.call() == true) {
          // A usable subset is not evidence that a failed endpoint recovered.
          breaker.releaseProbe();
          return DanmuServerOutcome<T>.success(value);
        }
        breaker.recordSuccess();
        if (explicitRetry && identical(_limitedUntil[key], blockedAtStart)) {
          _limitedUntil.remove(key);
        }
      }
      return DanmuServerOutcome<T>.success(value);
    } catch (error) {
      if (run?.active == false) {
        breaker.releaseProbe();
        return DanmuServerOutcome<T>.skipped();
      }
      if (!isCurrent(generation) || !ownsBreaker()) {
        return DanmuServerOutcome<T>.skipped();
      }
      final code = classifyErrorCode(error);
      if (code == 'http_429' || error is DanmuRateLimitException) {
        final now = clock();
        final directed = error is DanmuRateLimitException ? error.retryAt(now) : null;
        final until = directed ?? now.add(circuitCooldown);
        // Optional probes without a server deadline share only the supplement
        // cooldown. An explicit endpoint deadline applies to every request.
        if (supplement) {
          _supplementUntil.removeWhere((_, t) => !t.isAfter(now));
          if (_supplementUntil[key]?.isAfter(until) != true) _supplementUntil[key] = until;
        }
        if (!supplement || directed != null) {
          _limitedUntil.removeWhere((_, entry) => !entry.until.isAfter(now));
          final prior = _limitedUntil[key];
          _limitedUntil[key] = (
            until: prior != null && prior.until.isAfter(until) ? prior.until : until,
            serverDirected: directed != null || prior?.serverDirected == true,
          );
          if (!supplement) run?.noteQuota(_limitedUntil[key]!.until, cached: false);
        }
      } else if (!supplement && run?.rateLimited != true) {
        run?.failureCode = code;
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
