import '../quality/network_settings.dart';
import '../quality/vela_http_client_factory.dart';

enum StreamSourceFailure {
  catalogMiss,
  network,
  rule,
  playback,
  proxyUnavailable,
}

/// Process-local statistics. No URL, title, header or startup I/O.
final class StreamSourceHealthStore {
  StreamSourceHealthStore({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  static final shared = StreamSourceHealthStore();
  final DateTime Function() _clock;
  final _history = <String, _History>{};

  /// Optional JSON checkpoint. A caller may load it after startup, without
  /// overwriting any rules already sampled during the current process.
  Map<String, Object> checkpoint() => {
    for (final entry in _history.entries)
      entry.key: {
        'samples': [
          for (final s in entry.value.samples) [s.ok, s.ms],
        ],
        'failures': entry.value.failures,
        'until': entry.value.until?.millisecondsSinceEpoch,
      },
  };

  void restore(Object? data) {
    if (data is! Map) return;
    final now = _clock();
    for (final id in data.keys.take(2048)) {
      if (id is! String || id.isEmpty || id.length > 256 || _history.containsKey(id)) continue;
      final row = data[id];
      if (row is! Map) continue;
      final samples = row['samples'];
      if (samples is! List || samples.isEmpty || samples.length > 10) continue;
      final h = _History();
      for (final sample in samples) {
        if (sample case [final bool ok, final int ms] when ms >= 0 && ms <= 86400000) {
          h.samples.add((ok: ok, ms: ms));
        }
      }
      if (h.samples.length != samples.length) continue;
      h.failures = h.samples.reversed.takeWhile((s) => !s.ok).length;
      final failures = row['failures'];
      if (h.failures == 10 && failures is int && failures > 10) h.failures = failures;
      final until = row['until'];
      if (h.failures >= 3 &&
          until is int &&
          until > now.millisecondsSinceEpoch &&
          until <= now.add(const Duration(minutes: 2)).millisecondsSinceEpoch) {
        h.until = DateTime.fromMillisecondsSinceEpoch(until, isUtc: now.isUtc);
      }
      _history[id] = h;
    }
  }

  void record(
    String ruleId, {
    required bool succeeded,
    required int elapsedMs,
    StreamSourceFailure failure = StreamSourceFailure.network,
  }) {
    if (!succeeded &&
        (failure == StreamSourceFailure.catalogMiss ||
            failure == StreamSourceFailure.proxyUnavailable ||
            (failure == StreamSourceFailure.network &&
                VelaNetworkSettingsStore.instance.value.streamRuleRoute != VelaProxyMode.direct &&
                ProxyHealthGuard.currentRouteUnavailable))) {
      return;
    }
    final h = _history.putIfAbsent(ruleId, _History.new);
    h.samples.add((ok: succeeded, ms: elapsedMs < 0 ? 0 : elapsedMs));
    if (h.samples.length > 10) h.samples.removeAt(0);
    h.failures = succeeded ? 0 : h.failures + 1;
    h.until = h.failures >= 3 ? _clock().add(const Duration(minutes: 2)) : null;
  }

  StreamSourceHealth read(String ruleId) => _snapshot(ruleId, _clock());

  StreamSourceHealth _snapshot(String id, DateTime now) {
    final h = _history[id] ?? _History();
    final times = h.samples.map((s) => s.ms).toList()..sort();
    final n = times.length;
    final median = n == 0 ? 0 : (times[(n - 1) ~/ 2] + times[n ~/ 2]) ~/ 2;
    final until = h.until;
    return StreamSourceHealth(
      n,
      h.samples.where((s) => s.ok).length,
      median,
      h.failures,
      until != null && now.isBefore(until) ? until : null,
    );
  }

  /// Use the original preference order for ties. Read the clock only once.
  List<T> rank<T>(Iterable<T> items, String Function(T) ruleId, {String? preferredRuleId}) {
    final now = _clock();
    final entries = [
      for (final (i, item) in items.indexed)
        (index: i, value: item, score: _snapshot(ruleId(item), now).score + (preferredRuleId == ruleId(item) ? 2 : 0)),
    ]..sort((a, b) => a.score == b.score ? a.index.compareTo(b.index) : b.score.compareTo(a.score));
    return [for (final entry in entries) entry.value];
  }
}

final class _History {
  final samples = <({bool ok, int ms})>[];
  int failures = 0;
  DateTime? until;
}

final class StreamSourceHealth {
  const StreamSourceHealth(this.attempts, this.successes, this.medianMs, this.consecutiveFailures, this.cooldownUntil);
  final int attempts, successes, medianMs, consecutiveFailures;
  final DateTime? cooldownUntil;
  double get successRate => attempts == 0 ? 0 : successes / attempts;

  // Unknown sources beat persistently slow or unreliable ones. Cooldown is
  // a penalty only, so a single configured source remains available.
  double get score => attempts == 0
      ? 0.65
      : successRate - medianMs.clamp(0, 10000) / 12000 - consecutiveFailures.clamp(0, 10) * 0.04 - (cooldownUntil == null ? 0 : 3);
}
