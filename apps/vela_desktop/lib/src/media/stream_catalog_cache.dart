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
  int _epoch = 0;

  void syncRules(String revision) {
    if (_revision != null && _revision != revision) invalidate();
    _revision = revision;
  }

  void invalidate() {
    _epoch++;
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

  // Fetching a 2xx page is insufficient. Only a completed directory match
  // may promote its exact search and chapter responses.
  void _promote(String key, StreamRuleTransportResponse response) {
    if (StreamTransportRuleHttpClient.sessionResponses[response] == true ||
        response.statusCode < 200 || response.statusCode >= 300 ||
        response.bodyText.trim().isEmpty || response.bodyText.length > 512 * 1024 ||
        streamRuleBlockCode(response.headers, response.bodyText, statusCode: response.statusCode) != null) {
      return;
    }
    _entries.remove(key);
    if (_entries.length >= capacity) _entries.remove(_entries.keys.first);
    _entries[key] = (
      expires: _now().add(ttl),
      value: StreamRuleHttpResult.success(StreamRuleTransportResponse(
        statusCode: response.statusCode, bodyText: response.bodyText, finalUri: response.finalUri,
      )),
    );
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
          .then((result) => task.cancel.isCancelled ? cancelled : result)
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
    this.onWait,
  }) : _epoch = cache._epoch;
  final int _epoch;
  final void Function(StreamRuleStageKind)? onWait;
  final _staged = <StreamRuleStageKind, (String, StreamRuleTransportResponse)>{};

  void confirm(CompiledStreamRule rule, StreamRuleSearchItem selected, StreamRuleChapterSelection selection,
      StreamRuleChapter chapter) {
    if (_epoch != cache._epoch || StreamRuleRoute(rule).verified) return;
    const adapter = StreamRuleAdapter();
    for (final entry in _staged.entries) {
      final (key, response) = entry.value;
      try {
        // WebView recovery can match a rendered page after the original
        // HTTP shell failed. Never promote that shell or an earlier alias.
        if (entry.key == StreamRuleStageKind.search) {
          final items = adapter.parseSearchResponse(rule, response);
          if (!items.any((i) => i.name == selected.name && i.url == selected.url &&
              i.id == selected.id && i.source == selected.source)) {
            continue;
          }
        } else {
          final roads = adapter.parseChapterRoadsResponse(rule, response);
          final item = roads[selection.roadIndex].episodes[selection.episodeIndex];
          if (item.name != chapter.name || item.url != chapter.url || item.rawUrl != chapter.rawUrl) continue;
        }
        cache._promote(key, response);
      } catch (_) {
        // A cache optimization cannot change the probe outcome.
      }
    }
  }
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
    _staged.remove(request.stage);
    var missed = false;
    return cache.load(
      key,
      cancellation,
      (token) {
        reused.remove(key);
        return fetch(request, token);
      },
      generation: generation,
      onMiss: () {
        missed = true;
        hit = false;
        onWait?.call(request.stage);
      },
    ).then((result) {
      if (missed && result.ok && result.response != null && !cancellation.isCancelled) {
        _staged[request.stage] = (key, result.response!);
      }
      return result;
    });
  }
}
