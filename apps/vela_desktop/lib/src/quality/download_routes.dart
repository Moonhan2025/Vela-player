import 'dart:async';
import 'dart:io';

import 'package:vela_core/vela_core.dart';

import 'download_cancel_token.dart';

/// A per-file schedule. The downloader alone owns the writer, proxy and hashes.
/// Never derive a connection address from a notification or saved metadata.
final class DownloadRoutes {
  DownloadRoutes(this.choices, this.size, this.token, this.open, this.identity)
    : remaining = choices.toList();

  final List<Uri> choices;
  final int size;
  final DownloadCancelToken token;
  final HttpClient Function() open;
  final String identity;
  final List<Uri> remaining;
  final _clock = Stopwatch()..start();
  final _window = Stopwatch();
  int _start = 0, _low = 0, _rounds = 0, _next = 0, _generation = 0;
  int _previousRate = 0;
  Uri? _requested;
  bool _manual = false;
  _Sampling? _sampling;
  DownloadRouteReason reason = DownloadRouteReason.initial;
  late Uri active;

  bool get switching => _requested != null;
  bool get _adaptive =>
      choices.length >= 3 &&
      size >= 4 * 1024 * 1024 &&
      token.routePreferences != null &&
      token.routePreferences!.customMirrorPrefix == null;

  Future<void> start({required bool cold, required int saved}) async {
    if (saved >= 0) {
      reason = DownloadRouteReason.resume;
      remaining.insert(0, remaining.removeAt(saved));
    } else if (cold && _adaptive) {
      final sample = _Sampling(open);
      token.addListener(sample.cancel);
      try {
        token.onRoute?.call(
          DownloadRouteNotice(
            index: -1,
            count: choices.length,
            offset: 0,
            reason: DownloadRouteReason.sampling,
          ),
        );
        if (!token.isInterrupted && await sample.preferSecond(choices, size)) {
          remaining.insert(0, remaining.removeAt(1));
        }
      } finally {
        token.removeListener(sample.cancel);
        sample.cancel();
      }
    }
  }

  Uri take() {
    if (_requested != null) {
      active = _requested!;
      _requested = null;
      remaining.remove(active);
    } else {
      active = remaining.removeAt(0);
    }
    return active;
  }

  bool get canFallback => !_manual && remaining.isNotEmpty;

  void retire() {
    _generation++;
    _sampling?.cancel();
    _window.stop();
  }

  void connecting(int offset) {
    retire();
    if (token.isInterrupted) return;
    token.onRoute?.call(
      DownloadRouteNotice(
        index: choices.indexOf(_requested ?? active),
        count: choices.length,
        offset: offset,
        reason: DownloadRouteReason.connecting,
      ),
    );
  }

  void begin(int offset, void Function() abort) {
    _start = offset;
    _low = 0;
    _window
      ..reset()
      ..start();
    _notify(offset, reason, abort);
  }

  void _notify(int offset, DownloadRouteReason kind, void Function() abort) {
    final generation = ++_generation;
    bool choose(int index) {
      if (generation != _generation ||
          token.isInterrupted ||
          switching ||
          index < 0 ||
          index >= choices.length ||
          choices[index] == active) {
        return false;
      }
      _manual = true;
      _requested = choices[index];
      reason = DownloadRouteReason.manual;
      retire();
      abort();
      return true;
    }

    token.onRoute?.call(
      DownloadRouteNotice(
        index: choices.indexOf(active),
        count: choices.length,
        offset: offset,
        reason: kind,
        select: choices.length > 1 ? choose : null,
      ),
    );
  }

  /// Called only after a completed write. Exclude probe time from both rates.
  bool get observing =>
      _adaptive &&
      !_manual &&
      _rounds < 2 &&
      !switching &&
      _window.elapsedMilliseconds >= 4000;

  Future<void> observe(int position, void Function() abort) async {
    final elapsed = _window.elapsedMilliseconds;
    final current = ((position - _start) * 1000) ~/ elapsed;
    _start = position;
    _window.reset();
    final tail = size - position;
    if (current >= 128 * 1024) {
      _low = 0;
      return;
    }
    final conservative = _previousRate > current ? _previousRate : current;
    _previousRate = current;
    final now = _clock.elapsedMilliseconds;
    if (++_low < 2 ||
        now < _next ||
        now > 58000 ||
        tail <= 1024 * 1024 ||
        token.isInterrupted) {
      return;
    }
    _rounds++;
    _low = 0;
    _window.stop();
    final sample = _sampling = _Sampling(open);
    token.addListener(sample.cancel);
    try {
      _notify(position, DownloadRouteReason.sampling, abort);
      if (token.isInterrupted || switching) return;
      final peers = choices.where((u) => u != active).take(2).toList();
      final winner = await sample.better(peers, size, tail, conservative);
      if (token.isInterrupted || switching) return;
      if (winner != null && _clock.elapsedMilliseconds <= 60000) {
        _requested = winner;
        reason = DownloadRouteReason.slow;
        retire();
      } else {
        _notify(position, reason, abort);
      }
    } finally {
      _next = _clock.elapsedMilliseconds + 15000;
      token.removeListener(sample.cancel);
      sample.cancel();
      _sampling = null;
      if (!switching && !token.isInterrupted) _window.start();
    }
  }
}

class _Sampling {
  _Sampling(this._open);

  final HttpClient Function() _open;
  final _clients = <HttpClient>{};
  final _stopped = Completer<void>();
  static const _limit = 128 * 1024;
  static const _budget = Duration(seconds: 2);

  void cancel() {
    if (_stopped.isCompleted) return;
    _stopped.complete();
    // force-close can synchronously complete _measure and run its finally.
    final clients = _clients.toList();
    _clients.clear();
    for (final client in clients) {
      try {
        client.close(force: true);
      } on IOException {
        // The socket may already have gone away. Still close the other probe.
        continue;
      }
    }
  }

  Future<Uri?> better(List<Uri> peers, int total, int tail, int rate) async {
    final timer = Timer(_budget, cancel);
    final results = <Uri, _Sample>{};
    Future<void> check(Uri uri) async {
      final value = await _measure(uri, total);
      if (!_stopped.isCompleted &&
          value != null &&
          value.rate >= 128 * 1024 &&
          value.rate > 2 * rate &&
          tail / rate - value.estimate(total) >= 6) {
        results[uri] = value;
      }
    }

    try {
      await Future.any<void>([
        Future.wait(peers.map(check), eagerError: true).then((_) {}),
        _stopped.future,
      ]);
      if (results.isEmpty) return null;
      return results.keys.reduce(
        (a, b) =>
            results[a]!.estimate(total) <= results[b]!.estimate(total) ? a : b,
      );
    } finally {
      timer.cancel();
      cancel();
    }
  }

  Future<bool> preferSecond(List<Uri> routes, int size) async {
    final results = <int, _Sample>{};
    final timer = Timer(_budget, cancel);
    final watch = Stopwatch()..start();
    Timer? early;
    var primaryInconclusive = false;
    Future<void> measure(int i) async {
      final sample = await _measure(routes[i], size);
      if (_stopped.isCompleted) return;
      if (sample == null) return;
      if (sample.rate == 0) {
        // A completed burst can lack enough timing windows for a rate.
        // A response we cannot compare is not evidence of a stall.
        if (i == 0) primaryInconclusive = true;
        return;
      }
      results[i] = sample;
      // A healthy alternative should not wait for a stalled route.
      if (sample.rate >= 512 * 1024) {
        final wait = const Duration(milliseconds: 400) - watch.elapsed;
        early ??= Timer(wait.isNegative ? Duration.zero : wait, cancel);
      }
    }

    try {
      await Future.any<void>([
        Future.wait([measure(0), measure(1)], eagerError: true).then((_) {}),
        _stopped.future,
      ]);
    } finally {
      timer.cancel();
      early?.cancel();
      cancel();
    }
    final first = results[0], second = results[1];
    if (primaryInconclusive) return false;
    if (second == null || second.rate < 128 * 1024) return false;
    if (first != null) {
      final saved = first.estimate(size) - second.estimate(size);
      if (second.rate < 2 * first.rate || saved < 4) return false;
    }
    return true;
  }

  Future<_Sample?> _measure(Uri uri, int size) async {
    if (_stopped.isCompleted) return null;
    final client = _open();
    _clients.add(client);
    final watch = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri);
      if (_stopped.isCompleted) {
        request.abort();
        return null;
      }
      request.followRedirects = false;
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${_limit - 1}');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final res = await request.close();
      if (res.statusCode != HttpStatus.partialContent ||
          res.contentLength != _limit ||
          res.headers[HttpHeaders.contentRangeHeader]?.join(',') !=
              'bytes 0-${_limit - 1}/$size' ||
          (res.headers[HttpHeaders.contentEncodingHeader]?.join(',') ??
                  'identity') !=
              'identity') {
        return null;
      }
      var bytes = 0, first = 0, initial = 0, last = 0, worst = 0, samples = 0;
      await for (final chunk in res) {
        if (_stopped.isCompleted || bytes + chunk.length > _limit) return null;
        if (chunk.isEmpty) continue;
        final now = watch.elapsedMicroseconds;
        if (bytes == 0) {
          first = now;
          initial = chunk.length;
        } else if (now - last > worst) {
          worst = now - last;
        }
        if (now - last >= 1000 || bytes == 0) samples++;
        bytes += chunk.length;
        last = now;
      }
      final span = last - first;
      if (bytes != _limit) return null;
      if (samples < 3 || span < 20000 || worst * 4 > span * 3) {
        return _Sample(first / 1e6, 0);
      }
      return _Sample(first / 1e6, (bytes - initial) * 1e6 / span);
    } on FormatException {
      return null;
    } on SocketException {
      return null;
    } on HttpException {
      return null;
    } on IOException {
      return null;
    } on TimeoutException {
      return null;
    } finally {
      if (_clients.remove(client)) client.close(force: true);
    }
  }
}

class _Sample {
  const _Sample(this.firstByte, this.rate);
  final double firstByte;
  final double rate;
  double estimate(int size) => firstByte + size / rate;
}
