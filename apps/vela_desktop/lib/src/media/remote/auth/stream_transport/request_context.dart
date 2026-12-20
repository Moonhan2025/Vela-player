import 'dart:async';
import 'dart:io';

final class StreamRequestCancellation {
  final Completer<void> _cancelled = Completer<void>();
  final Set<void Function()> _listeners = <void Function()>{};

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void Function() _addListener(void Function() listener) {
    if (_cancelled.isCompleted) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

final class RequestContext {
  RequestContext(this.token) {
    if (token?.isCancelled ?? false) {
      _aborted.complete();
    } else {
      _removeListener = token?._addListener(abort);
    }
  }

  final StreamRequestCancellation? token;
  final Completer<void> _aborted = Completer<void>();
  void Function()? _removeListener;
  HttpClient? _client;
  final List<void Function()> _cleanups = <void Function()>[];

  bool get cancelled => token?.isCancelled ?? false;
  bool get aborted => _aborted.isCompleted;
  Future<void> get whenAborted => _aborted.future;

  void addCleanup(void Function() cleanup) {
    if (aborted) {
      cleanup();
      return;
    }
    _cleanups.add(cleanup);
  }

  void attach(HttpClient client) {
    if (aborted) {
      client.close(force: true);
      return;
    }
    _client = client;
  }

  void detach(HttpClient client) {
    if (identical(_client, client)) _client = null;
  }

  void _runCleanups() {
    if (_cleanups.isEmpty) return;
    final cleanups = _cleanups.toList();
    _cleanups.clear();
    for (final cleanup in cleanups) {
      try {
        cleanup();
      } catch (_) {
        // Best-effort resource cleanup.
      }
    }
  }

  void abort() {
    if (!_aborted.isCompleted) _aborted.complete();
    _runCleanups();
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  void dispose() {
    final remove = _removeListener;
    _removeListener = null;
    remove?.call();
    _runCleanups();
    final client = _client;
    _client = null;
    client?.close(force: true);
  }
}

final class RequestRateLimiter {
  RequestRateLimiter(this.maxConcurrent, this.minimumInterval);

  final int maxConcurrent;
  final Duration minimumInterval;
  int _active = 0;
  DateTime _nextStart = DateTime.fromMillisecondsSinceEpoch(0);
  final List<Completer<void>> _waiters = <Completer<void>>[];
  bool _closed = false;

  void close() {
    _closed = true;
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<bool> acquire(RequestContext context) async {
    while (true) {
      if (_closed || context.aborted || context.cancelled) return false;
      if (_active < maxConcurrent) {
        final now = DateTime.now();
        if (!now.isBefore(_nextStart)) {
          _active++;
          if (minimumInterval > Duration.zero) {
            _nextStart = now.add(minimumInterval);
          }
          return true;
        }
        final wait = _nextStart.difference(now);
        if (!await _waitDelay(wait, context)) return false;
        continue;
      }
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await _waitFuture(waiter.future, context);
      _waiters.remove(waiter);
      if (_closed || context.aborted || context.cancelled) return false;
    }
  }

  void release() {
    if (_active > 0) _active--;
    if (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<bool> _waitDelay(Duration delay, RequestContext context) async {
    if (delay <= Duration.zero) return true;
    final timer = Completer<void>();
    final handle = Timer(delay, () {
      if (!timer.isCompleted) timer.complete();
    });
    final result = await Future.any<bool>([
      timer.future.then((_) => true),
      context.whenAborted.then((_) => false),
    ]);
    handle.cancel();
    return result;
  }

  Future<bool> _waitFuture(Future<void> future, RequestContext context) {
    return Future.any<bool>([
      future.then((_) => true),
      context.whenAborted.then((_) => false),
    ]);
  }
}
