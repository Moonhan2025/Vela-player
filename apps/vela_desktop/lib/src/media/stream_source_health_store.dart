import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../config/index.dart';
import '../quality/vela_http_client_factory.dart';

enum StreamSourceFailure { catalogMiss, network, rule, playback, proxyUnavailable }

/// Memory-only by default. Desktop playback loads its checkpoint on demand.
final class StreamSourceHealthStore {
  StreamSourceHealthStore({DateTime Function()? clock, this._storage}) : _clock = clock ?? DateTime.now;

  static final shared = StreamSourceHealthStore();
  static final desktop = StreamSourceHealthStore(
    storage: VersionedFileStore(fileName: 'stream_source_health.json', schemaVersion: 1),
  );
  final DateTime Function() _clock;
  final VersionedFileStore? _storage;
  final _history = <String, _History>{};
  final _labels = <String, String>{};
  static final _sha256Hex = RegExp(r'^[a-f0-9]{64}$');
  Future<void>? _loading;
  bool _loaded = false;
  bool _dirty = false;

  static String sanitizeLabel(String raw, {String? fallback}) {
    final cleaned = StartupDiagnosticsSummary.redact(
      raw.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' '),
    ).trim();
    if (cleaned.isNotEmpty) {
      return cleaned.length > 64 ? cleaned.substring(0, 64) : cleaned;
    }
    final fb = fallback == null
        ? ''
        : StartupDiagnosticsSummary.redact(
            fallback.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' '),
          ).trim();
    if (fb.isEmpty) return 'unknown';
    return fb.length > 64 ? fb.substring(0, 64) : fb;
  }

  /// Registers an in-memory display label for diagnostics without persisting
  /// imported rule IDs or names to disk.
  void registerRuleName(String ruleId, String name) {
    final trimmedId = ruleId.trim();
    final trimmedName = name.trim();
    if (trimmedId.isEmpty || trimmedName.isEmpty) return;
    final key = _key(trimmedId);
    _labels.remove(key);
    if (_labels.length >= 2048) _labels.remove(_labels.keys.first);
    _labels[key] = sanitizeLabel(trimmedName, fallback: trimmedId);
  }

  /// Maps a raw rule ID, persisted SHA-256 key, or `rule_<24hex>` timing key
  /// back to a redacted human-readable source name when available.
  String resolveSourceLabel(
    String keyOrRuleId, {
    Map<String, String> ruleNames = const <String, String>{},
  }) {
    final raw = keyOrRuleId.trim();
    if (raw.isEmpty) return 'unknown';
    final direct = ruleNames[raw];
    if (direct != null && direct.trim().isNotEmpty) {
      return sanitizeLabel(direct, fallback: raw);
    }
    for (final entry in ruleNames.entries) {
      final name = entry.value.trim();
      if (name.isEmpty) continue;
      final digest = sha256.convert(utf8.encode(entry.key)).toString();
      if (raw == digest || raw == 'rule_${digest.substring(0, 24)}') {
        return sanitizeLabel(name, fallback: entry.key);
      }
    }
    final registered = _labels[raw] ?? _labels[_key(raw)];
    if (registered != null && registered.isNotEmpty) return registered;
    if (_sha256Hex.hasMatch(raw)) return 'source:${raw.substring(0, 8)}';
    return sanitizeLabel(raw);
  }

  /// Formats persisted or in-memory health entries with redacted source names.
  List<String> formatDiagnostics({
    Map<String, String> ruleNames = const <String, String>{},
  }) {
    final now = _clock();
    final lines = <String>[];
    for (final entry in _history.entries) {
      final h = entry.value;
      final times = h.samples.map((s) => s.ms).toList()..sort();
      final n = times.length;
      final median = n == 0 ? 0 : (times[(n - 1) ~/ 2] + times[n ~/ 2]) ~/ 2;
      final ok = h.samples.where((s) => s.ok).length;
      final until = h.until;
      final cooldown = until != null && now.isBefore(until) ? 'active' : 'none';
      final label = resolveSourceLabel(entry.key, ruleNames: ruleNames);
      lines.add(
        '$label: attempts=$n ok=$ok median=${median}ms fails=${h.failures} cooldown=$cooldown',
      );
    }
    lines.sort();
    return lines;
  }

  // Imported rules may supply their own ids. Never write these in clear.
  String _key(String id) => _storage == null ? id : sha256.convert(utf8.encode(id)).toString();

  bool get needsLoad => _storage != null && !_loaded;

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      restore(await _storage?.read());
    } catch (_) {
      // A broken optional cache cannot prevent streaming.
    } finally {
      _loaded = true;
    }
  }

  /// Coalesce the probes of one race. VersionedFileStore serializes writes.
  Future<void> flush() async {
    final storage = _storage;
    if (storage == null || !_dirty) return;
    if (needsLoad) await load();
    if (!_dirty) return;
    _dirty = false;
    try {
      await storage.write(checkpoint());
    } catch (_) {
      _dirty = true;
    }
  }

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
    final digest = RegExp(r'^[a-f0-9]{64}$');
    for (final id in data.keys.take(2048)) {
      if (id is! String || id.isEmpty || id.length > 256 || _history.containsKey(id)) continue;
      if (_storage != null && !digest.hasMatch(id)) continue;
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
    final key = _key(ruleId);
    final h = _history.remove(key) ?? _History();
    if (_history.length >= 2048) _history.remove(_history.keys.first);
    _history[key] = h;
    _dirty = true;
    h.samples.add((ok: succeeded, ms: elapsedMs < 0 ? 0 : elapsedMs));
    if (h.samples.length > 10) h.samples.removeAt(0);
    h.failures = succeeded ? 0 : h.failures + 1;
    h.until = h.failures >= 3 ? _clock().add(const Duration(minutes: 2)) : null;
  }

  StreamSourceHealth read(String ruleId) => _snapshot(ruleId, _clock());

  StreamSourceHealth _snapshot(String id, DateTime now) {
    final h = _history[_key(id)] ?? _History();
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

  // Even 7/10 at 8s with two recent misses beats an untried rule. The
  // third consecutive failure activates cooldown, never a hard exclusion.
  double get score {
    if (attempts == 0) return 0.65;
    final evidence = successRate >= 0.7 ? 0.25 : -0.1;
    return successRate +
        evidence -
        medianMs.clamp(0, 10000) / 50000 -
        consecutiveFailures.clamp(0, 10) * 0.04 -
        (cooldownUntil == null ? 0 : 3);
  }
}
