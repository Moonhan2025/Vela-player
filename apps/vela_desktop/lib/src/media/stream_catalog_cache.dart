import 'dart:async';
import 'dart:convert';

import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';
import 'stream_rule_resolution.dart';

/// Directory responses only. The normal rule adapter still validates the
/// final authority and re-runs work, season and episode matching on every hit.
final class StreamCatalogCache {
  StreamCatalogCache({this.capacity = 96, DateTime Function()? clock})
    : assert(capacity > 0),
      _now = clock ?? DateTime.now;

  static final shared = StreamCatalogCache();
  static const ttl = Duration(minutes: 15);
  final int capacity;
  final DateTime Function() _now;
  final _entries = <String, ({DateTime expires, StreamRuleHttpResult value})>{};
  final _pending = <(String, Object?), _Flight>{};
  final _winners = <String, StreamCatalogWinner>{};
  String? _revision;

  void syncRules(String revision) {
    if (_revision != null && _revision != revision) invalidate();
    _revision = revision;
  }

  void invalidate() {
    _entries.clear();
    _winners.clear();
    for (final flight in _pending.values.toList()) {
      flight.cancel.cancel();
    }
    _pending.clear();
  }

  StreamCatalogWinner? winner(String work) => _winners[work];

  void remember(String work, StreamCatalogWinner source) {
    _winners.remove(work);
    if (_winners.length >= capacity) _winners.remove(_winners.keys.first);
    _winners[work] = source;
  }

  void evict(Iterable<String> keys) {
    for (final key in keys) {
      _entries.remove(key);
    }
  }

  StreamRuleHttpResult? read(String key) {
    final entry = _entries.remove(key);
    if (entry == null || !_now().isBefore(entry.expires)) return null;
    _entries[key] = entry;
    return entry.value;
  }

  Future<StreamRuleHttpResult> load(
    String key,
    StreamRequestCancellation cancellation,
    Future<StreamRuleHttpResult> Function(StreamRequestCancellation) fetch, {
    Object? generation,
    void Function()? onMiss,
  }) async {
    const cancelled = StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    if (cancellation.isCancelled) return cancelled;
    final hit = read(key);
    if (hit != null) return hit;
    onMiss?.call();
    // A play request may adopt a warm flight, never a superseded playback
    // generation still draining its cancellation callbacks.
    final pendingKey = _pending.containsKey((key, null))
        ? (key, null)
        : (key, generation);
    final flight = _pending.putIfAbsent(pendingKey, () {
      final task = _Flight();
      task.result = Future.sync(() => fetch(task.cancel))
          .then((result) {
            final response = result.response;
            if (!task.cancel.isCancelled &&
                result.ok &&
                response != null &&
                response.statusCode >= 200 &&
                response.statusCode < 300 &&
                response.bodyText.isNotEmpty &&
                response.bodyText.length <= 512 * 1024 &&
                !streamRuleLooksLikeChallenge(
                  response.headers,
                  response.bodyText,
                )) {
              if (_entries.length >= capacity) {
                _entries.remove(_entries.keys.first);
              }
              _entries[key] = (
                expires: _now().add(ttl),
                value: StreamRuleHttpResult.success(
                  StreamRuleTransportResponse(
                    statusCode: response.statusCode,
                    bodyText: response.bodyText,
                    finalUri: response.finalUri,
                  ),
                ),
              );
            }
            return task.cancel.isCancelled ? cancelled : result;
          })
          .whenComplete(() {
            if (identical(_pending[pendingKey], task)) {
              _pending.remove(pendingKey);
            }
          });
      return task;
    });
    flight.readers++;
    try {
      return await Future.any([
        flight.result,
        cancellation.whenCancelled.then((_) => cancelled),
        flight.cancel.whenCancelled.then((_) => cancelled),
      ]);
    } finally {
      if (--flight.readers == 0 && identical(_pending[pendingKey], flight)) {
        _pending.remove(pendingKey);
        flight.cancel.cancel();
      }
    }
  }
}

typedef StreamCatalogWinner = ({
  String ruleId,
  String revision,
  Uri? workUrl,
  int roadIndex,
});

final class _Flight {
  final cancel = StreamRequestCancellation();
  late final Future<StreamRuleHttpResult> result;
  int readers = 0;
}

/// Never coalesce play pages or grants. A flight owns its own network
/// lifetime, so leaving the detail page cannot abort a foreground reader.
final class StreamCatalogClient implements StreamRuleHttpClient {
  StreamCatalogClient(
    this.cache,
    this.scope,
    this.digest,
    this.fetch, {
    this.generation,
  });
  final Object? generation;
  final StreamCatalogCache cache;
  final String scope;
  final String Function(String) digest;
  final Future<StreamRuleHttpResult> Function(
    StreamRuleTransportRequest,
    StreamRequestCancellation,
  )
  fetch;
  bool hit = true;
  final reused = <String>{};

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) {
    if (request.stage != StreamRuleStageKind.search &&
        request.stage != StreamRuleStageKind.chapter) {
      return Future.value(
        const StreamRuleHttpResult.failure(StreamFetchStatus.invalidRequest),
      );
    }
    final key = digest(
      jsonEncode([
        scope,
        request.stage.name,
        request.method,
        request.uri.toString(),
        request.bodyText,
        request.headers,
      ]),
    );
    reused.add(key);
    return cache.load(
      key,
      cancellation,
      (token) {
        reused.remove(key);
        return fetch(request, token);
      },
      generation: generation,
      onMiss: () => hit = false,
    );
  }
}
