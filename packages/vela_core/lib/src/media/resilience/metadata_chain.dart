import 'dart:async';

import 'package:meta/meta.dart';

enum MetadataSourceTier {
  localCache,
  bangumiPrimary,
  bangumiNext,
  bangumiDataOffline,
  secondaryMetadata,
  streamSourceFallback,
}

enum MetadataFailure {
  dns,
  tls,
  timeout,
  disconnected,
  http,
  invalid,
  miss,
  cancelled,
}

@immutable
final class MetadataPatch {
  const MetadataPatch(this.key, this.title, {this.cover, this.synopsis});
  final String key, title;
  final String? cover, synopsis;

  MetadataPatch fill(MetadataPatch? previous) {
    if (previous != null && key != previous.key) {
      throw ArgumentError('Wrong key');
    }
    return MetadataPatch(
      key,
      title,
      cover: cover ?? previous?.cover,
      synopsis: synopsis ?? previous?.synopsis,
    );
  }
}

typedef MetadataRead = Future<MetadataPatch?> Function(
  String key,
  Future<void> abort,
);
typedef Alarm = void Function() Function(Duration limit, void Function() fire);
typedef Attempt = ({MetadataSourceTier tier, MetadataFailure? failure});

@immutable
final class MetadataResult {
  MetadataResult(this.patch, List<Attempt> attempts)
    : attempts = List.unmodifiable(attempts);
  final MetadataPatch? patch;
  final List<Attempt> attempts;
  MetadataSourceTier? get source =>
      patch == null ? null : attempts.lastOrNull?.tier;
}

void Function() _schedule(Duration d, void Function() fire) =>
    Timer(d, fire).cancel;

bool _remote(MetadataSourceTier tier) => switch (tier) {
  MetadataSourceTier.bangumiPrimary ||
  MetadataSourceTier.bangumiNext ||
  MetadataSourceTier.secondaryMetadata => true,
  _ => false,
};

/// One instance per policy/session. Adapters map expected transport errors to
/// MetadataFailure and close their transport on abort. Programming errors escape.
final class MetadataChain {
  MetadataChain(
    Map<MetadataSourceTier, MetadataRead> readers, {
    this._budget = const Duration(seconds: 2),
    this._alarm = _schedule,
  }) : _readers = Map.unmodifiable(readers);
  final Map<MetadataSourceTier, MetadataRead> _readers;
  final Duration _budget;
  final Alarm _alarm;
  int _generation = 0;
  final _running =
      <String, ({Completer<void> cancel, Future<MetadataResult> result})>{};

  Future<MetadataResult> lookup(String key, {bool offline = false}) =>
      _read(key, offline: offline, refresh: false, cancel: Completer<void>());

  /// Recovery skips cache hits. A single in-flight result owns the write.
  Future<MetadataResult> refresh(
    String key,
    void Function(MetadataPatch) publish,
  ) {
    final existing = _running[key];
    if (existing != null) return existing.result;
    final generation = _generation;
    final token = Completer<void>();
    // A reader may synchronously request this key again or lose connectivity.
    final result = Completer<MetadataResult>();
    _running[key] = (cancel: token, result: result.future);
    result.complete(
      _read(key, offline: false, refresh: true, cancel: token)
          .then((r) {
            if (generation == _generation && r.patch != null) publish(r.patch!);
            return r;
          })
          .whenComplete(() {
            if (generation == _generation) _running.remove(key);
          }),
    );
    return result.future;
  }

  void disconnect() {
    _generation++;
    for (final job in _running.values) {
      job.cancel.complete();
    }
    _running.clear();
  }

  Future<MetadataResult> _read(
    String key, {
    required bool offline,
    required bool refresh,
    required Completer<void> cancel,
  }) async {
    final attempts = <Attempt>[];
    for (final tier in MetadataSourceTier.values) {
      final read = _readers[tier];
      if (read == null ||
          (offline && _remote(tier)) ||
          (refresh && !_remote(tier))) {
        continue;
      }
      if (cancel.isCompleted) break;
      final abort = Completer<void>();
      final gate = Completer<MetadataPatch?>();
      void stop(MetadataFailure reason) {
        if (!gate.isCompleted) {
          abort.complete();
          gate.completeError(reason);
        }
      }

      final clear = _alarm(_budget, () => stop(MetadataFailure.timeout));
      cancel.future.then((_) => stop(MetadataFailure.cancelled));
      try {
        Future.sync(() => read(key, abort.future)).then(
          (value) {
            if (!gate.isCompleted) gate.complete(value);
          },
          onError: (Object e, StackTrace st) {
            if (!gate.isCompleted) gate.completeError(e, st);
          },
        );
        final patch = await gate.future;
        if (cancel.isCompleted) throw MetadataFailure.cancelled;
        if (patch == null) throw MetadataFailure.miss;
        if (patch.key != key || patch.title.trim().isEmpty) {
          throw MetadataFailure.invalid;
        }
        attempts.add((tier: tier, failure: null));
        return MetadataResult(patch, attempts);
      } on MetadataFailure catch (reason) {
        attempts.add((tier: tier, failure: reason));
      } finally {
        clear();
      }
    }
    return MetadataResult(null, attempts);
  }
}
