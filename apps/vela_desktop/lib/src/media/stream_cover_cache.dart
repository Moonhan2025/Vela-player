import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../quality/network_acceleration_policy.dart';
import '../app/stream_play/index.dart' show HttpHopClient, RequestContext, RequestPolicy, StreamAddressPolicy, StreamTransportHostPolicy, StreamRequestCancellation, Cancelled, TransportFailure, redirectStatuses;
import 'bangumi/proxy_transport.dart' show BangumiBudget;
import 'bangumi_search_client.dart';

final class _CoverJob {
  final cancellation = StreamRequestCancellation();
  late final Future<File?> result;
  var readers = 0;
  bool rateLimited = false;
}

/// Discovery and detail pages share the original cover URL and disk cache key.
String streamDiscoveryCoverUrl(String? raw) {
  return raw?.trim() ?? '';
}

/// Lightweight URL-hashed disk + memory cache for remote cover artwork.
/// Concurrent requests for the same URL share one download; only a bounded
/// number of distinct downloads run at once and every failure is fail-open.
final class StreamCoverCache {
  StreamCoverCache({
    this.dataDir,
    this.urlRewriter = _rewriteCover,
    this.clientFactory,
    @visibleForTesting this.cooldownClock = DateTime.now,
    @visibleForTesting this.resolveHostForTesting,
    @visibleForTesting this.addressPolicy = const StreamAddressPolicy.artwork(),
    ProxyAwareHttpClientProvider? proxyProvider,
    this.maxConcurrentDownloads = 6,
    this.maxDiskBytes = 200 * 1024 * 1024,
    this.timeout = const Duration(seconds: 8),
  }) : _proxyProvider = clientFactory == null ? proxyProvider : null;

  static Uri normalizeEpisodeStillUri(Uri uri) {
    if (uri.scheme != 'https' || uri.host != 'image.tmdb.org' ||
        uri.userInfo.isNotEmpty || uri.port != 443 ||
        !RegExp(r'^/t/p/original/[A-Za-z0-9_-]+[.](?:jpe?g|png|webp)$',
            caseSensitive: true).hasMatch(uri.path)) { return uri; }
    return uri.replace(path: uri.path.replaceFirst('/original/', '/w500/'));
  }

  static Uri? _rewriteCover(Uri original) {
    final rewritten = NetworkAccelerationPolicy(
      VelaNetworkSettingsStore.instance.value,
    ).cover(original.toString());
    return rewritten == null ? null : Uri.tryParse(rewritten);
  }

  static String? _lastCoverDiagnostic;
  static String get coverDiagnostics => _lastCoverDiagnostic ?? 'idle';
  static bool _isImageContentType(String? value) =>
      value != null && value.trim().toLowerCase().startsWith('image/');
  static void _recordFailure(Uri? uri, int status, String reason) {
    final host = (uri?.host ?? '').isEmpty ? 'unknown' : uri!.host;
    _lastCoverDiagnostic = '$host status=$status reason=$reason';
  }

  static StreamCoverCache instance = StreamCoverCache();
  static const maxConcurrentStills = 4;

  final VelaDataDir? dataDir;
  final Uri? Function(Uri)? urlRewriter;
  final Future<http.Client> Function()? clientFactory;
  final DateTime Function() cooldownClock;
  final ProxyAwareHttpClientProvider? _proxyProvider;
  final int maxConcurrentDownloads;
  final int maxDiskBytes;
  final Duration timeout;

  late final Directory _directory = Directory(
    (dataDir ?? VelaDataDir.current()).child('stream_covers'),
  );
  final _memory = <String, ({File file, FileStat stat, int revision})>{};
  final Map<String, _CoverJob> _inFlight = {};
  final Map<String, DateTime> _failedUntil = <String, DateTime>{};
  final _throttledUntil = <String, DateTime>{};
  final List<Completer<void>> _waiters = <Completer<void>>[];
  final StreamAddressPolicy addressPolicy;
  final Future<List<InternetAddress>> Function(String)? resolveHostForTesting;
  late final _policy = RequestPolicy(
    const {},
    addressPolicy,
    StreamTransportHostPolicy.publicHttpsMediaOnly,
  );
  late final _hops = HttpHopClient(addressPolicy, resolveHostForTesting, null);
  static const _maxBytes = 8 * 1024 * 1024;
  http.Client? _client;
  Future<http.Client>? _clientFuture;
  int _activeDownloads = 0;
  int _activeStills = 0;
  final _stillWaiters = <Completer<void>>[];
  int _tempSequence = 0;
  DateTime? _nextPrune;
  bool _pruneScheduled = false;

  String? _normalize(String? rawUrl) {
    final raw = rawUrl?.trim() ?? '';
    if (raw.isEmpty) return null;
    return MediaDisplayInfo.normalizeCoverUrl(raw);
  }

  File _fileFor(String url) {
    final key = deriveThumbnailCacheKey(url);
    return File('${_directory.path}${Platform.pathSeparator}$key.jpg');
  }

  /// Synchronous hit used to render cached covers without a placeholder frame.
  File? peek(String? rawUrl) {
    final url = _normalize(rawUrl);
    if (url == null) return null;
    if (VelaNetworkSettingsStore.instance.allowedCover(url) == null) return null;
    return _memory[url]?.file;
  }

  bool _sameFile(FileStat a, FileStat b) => a.type == b.type && a.size == b.size &&
      a.modified == b.modified && a.changed == b.changed;

  Future<void> evict(String? rawUrl, {
    File? failedFile,
    bool recordDecodeFailureCooldown = false,
  }) async {
    final url = _normalize(rawUrl);
    if (url == null) return;
    final entry = _memory[url];
    final revision = VelaNetworkSettingsStore.instance.revision;
    if (recordDecodeFailureCooldown && (failedFile == null || entry?.revision != revision)) return;
    if (failedFile != null) {
      if (entry == null || !identical(entry.file, failedFile)) return;
      // No await between checking the failed incarnation and deleting it.
      // Another reader must not reopen it or replace it during eviction.
      if (!_sameFile(entry.stat, failedFile.statSync())) {
        _memory.remove(url); // Revalidate the changed path on the next resolve.
        return;
      }
    }
    final file = _memory.remove(url)?.file ?? _fileFor(url);
    _failedUntil.remove(url);
    if (recordDecodeFailureCooldown) _shortCooldown(url);
    try {
      if (failedFile != null) {
        file.deleteSync();
      } else {
        await file.delete();
      }
    } on FileSystemException {
      // Already removed or temporarily locked.
    }
  }

  int _revision = VelaNetworkSettingsStore.instance.revision;

  void syncNetwork() {
    final current = VelaNetworkSettingsStore.instance.revision;
    if (_revision == current) return;
    _revision = current;
    _failedUntil.clear();
    _throttledUntil.clear();
    final obsolete = _inFlight.values.toList();
    _inFlight.clear();
    for (final job in obsolete) {
      job.cancellation.cancel();
    }
  }

  Future<File?> resolve(
    String? rawUrl, {
    StreamRequestCancellation? cancellation,
    bool still = false,
  }) async {
    final url = _normalize(rawUrl);
    if (url == null || (cancellation?.isCancelled ?? false)) return null;
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (network.allowedCover(url) == null) return null;
    syncNetwork();
    final job = _inFlight.putIfAbsent(url, () {
      final task = _CoverJob();
      network.revisionChanges.addListener(syncNetwork);
      task.result = _load(url, task, still: still).whenComplete(() {
        network.revisionChanges.removeListener(syncNetwork);
        if (identical(_inFlight[url], task)) _inFlight.remove(url);
      });
      return task;
    });
    job.readers++;
    final stopped = Completer<File?>();
    final detach = cancellation?.addListener(() => stopped.complete(null));
    try {
      return await Future.any([job.result, stopped.future]);
    } finally {
      detach?.call();
      if (--job.readers == 0 && identical(_inFlight[url], job)) {
        _inFlight.remove(url);
        job.cancellation.cancel();
      }
    }
  }

  void _remember(Map<String, DateTime> table, int cap, String key, DateTime deadline) {
    final now = cooldownClock();
    table.removeWhere((_, until) => !until.isAfter(now));
    if (!deadline.isAfter(now)) return;
    table[key] = deadline;
    if (table.length > cap) table.remove(table.keys.first);
  }

  void _shortCooldown(String url) {
    _remember(_failedUntil, 256, url, cooldownClock().add(const Duration(seconds: 15)));
  }

  bool _coolingDown(String url) => _failedUntil[url]?.isAfter(cooldownClock()) ?? false;

  // A viewport revisit must not consume its single attempt during backoff.
  // Origin limits are still enforced at every actual hop after rewriting.
  bool canRetryStill(String url) {
    if (_coolingDown(url)) return false;
    if (_throttledUntil.isEmpty || _memory.containsKey(url)) return true;
    final original = Uri.parse(url);
    final target = urlRewriter == null ? original : urlRewriter!(original);
    return target != null && !(_throttledUntil[target.origin]?.isAfter(cooldownClock()) ?? false);
  }

  Future<File?> _load(String url, _CoverJob job, {required bool still}) async {
    final token = job.cancellation;
    if (_coolingDown(url)) return null;
    _failedUntil.remove(url);
    final cached = _memory[url];
    final file = _fileFor(url);
    final stat = await file.stat();
    if (token.isCancelled) return null;
    if (!identical(cached?.file, _memory[url]?.file)) return _load(url, job, still: still);
    if (stat.type == FileSystemEntityType.file && stat.size > 0 && stat.size <= _maxBytes) {
      if (cached != null && cached.revision == _revision && _sameFile(cached.stat, stat)) {
        return cached.file;
      }
      _memory[url] = (file: file, stat: stat, revision: _revision);
      return file;
    }
    _memory.remove(url);
    final uri = Uri.tryParse(url);
    final result = await _enqueueDownload(url, file, token,
        still: still || uri?.host == 'image.tmdb.org' && uri!.path.startsWith('/t/p/w500/'));
    if (token.isCancelled) return null;
    if (result == null) {
      // Even a zero-length Retry-After takes precedence over ordinary backoff.
      if (!job.rateLimited) _shortCooldown(url);
      return null;
    }
    final saved = await result.stat();
    if (token.isCancelled) return null;
    _memory[url] = (file: result, stat: saved, revision: _revision);
    _schedulePrune();
    return result;
  }

  void _schedulePrune() {
    final now = DateTime.now();
    if (_pruneScheduled || (_nextPrune?.isAfter(now) ?? false)) return;
    _nextPrune = now.add(const Duration(minutes: 2));
    _pruneScheduled = true;
    unawaited(() async {
      try {
        await _pruneDisk();
      } finally {
        _pruneScheduled = false;
      }
    }());
  }

  Future<void> _pruneDisk() async {
    if (!await _directory.exists()) return;
    final entries = <({File file, int size, DateTime modified})>[];
    var total = 0;
    try {
      await for (final entity in _directory.list(followLinks: false)) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.jpg')) {
          continue;
        }
        try {
          final stat = await entity.stat();
          if (stat.type != FileSystemEntityType.file) continue;
          total += stat.size;
          entries.add((file: entity, size: stat.size, modified: stat.modified));
        } catch (_) {}
      }
    } catch (_) {
      return;
    }
    if (total <= maxDiskBytes) return;
    entries.sort((a, b) => a.modified.compareTo(b.modified));
    for (final entry in entries) {
      if (total <= maxDiskBytes) break;
      try {
        await entry.file.delete();
        total -= entry.size;
        final path = entry.file.path;
        _memory.removeWhere((_, entry) => entry.file.path == path);
      } catch (_) {}
    }
  }

  @visibleForTesting
  Future<void> pruneDiskNow() => _pruneDisk();

  Future<File?> _enqueueDownload(
    String url,
    File file,
    StreamRequestCancellation token, {
    required bool still,
  }) async {
    final waiters = still ? _stillWaiters : _waiters;
    while (still ? _activeStills >= maxConcurrentStills : _activeDownloads >= maxConcurrentDownloads) {
      final waiter = Completer<void>();
      waiters.add(waiter);
      final detach = token.addListener(() {
        if (waiters.remove(waiter)) waiter.complete();
      });
      await waiter.future;
      detach();
      if (token.isCancelled) return null;
    }
    if (still) {
      _activeStills++;
    } else {
      _activeDownloads++;
    }
    try {
      if (token.isCancelled) return null;
      final abort = Completer<void>();
      final context = RequestContext(token);
      void stop() {
        if (!abort.isCompleted) abort.complete();
        context.abort();
      }

      final detach = token.addListener(stop);
      final timer = Timer(timeout, stop);
      final cancelDeadline = token.addListener(timer.cancel);
      try {
        return await Future.any([
          _download(url, file, abort, context),
          abort.future.then<File?>((_) => null),
        ]);
      } finally {
        context.dispose();
        cancelDeadline();
        timer.cancel();
        detach();
      }
    } finally {
      if (still) {
        _activeStills--;
      } else {
        _activeDownloads--;
      }
      if (waiters.isNotEmpty) {
        waiters.removeAt(0).complete();
      }
    }
  }

  Future<http.Client> _ensureClient() {
    final factory = clientFactory ?? (_proxyProvider == null ? HttpBangumiSearchClient.createProxiedClient : null);
    if (factory != null) {
      final existing = _client;
      if (existing != null) return Future<http.Client>.value(existing);
      return _clientFuture ??= () async {
        try {
          final client = await factory();
          _client = client;
          return client;
        } catch (_) {
          _clientFuture = null;
          rethrow;
        }
      }();
    }
    return _proxyProvider!.acquire();
  }

  Future<bool> _refreshProxyForRetry() async {
    final provider = _proxyProvider;
    if (provider == null || !provider.usesProxy) return false;
    await provider.refresh();
    return true;
  }

  // Only canonical public image URLs can use a local proxy's hostname
  // routing. Mirrors, redirects and arbitrary URLs retain the IP-pinned path.
  @visibleForTesting
  static bool usesArtworkHostname(Uri uri, String? proxyHost) {
    if (proxyHost == null || !(InternetAddress.tryParse(proxyHost)?.isLoopback ?? false) ||
        uri.scheme != 'https' || uri.port != 443 || uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      return false;
    }
    return switch (uri.host) {
      'lain.bgm.tv' =>
        (!uri.hasQuery || RegExp(r'^r=[0-9]{1,13}$').hasMatch(uri.query)) &&
        RegExp(r'^/(r/[0-9]{1,4}/)?pic/(cover|crt|mono)/[lcmsg]/[a-f0-9]{2}/[a-f0-9]{2}/[a-zA-Z0-9_-]+\.(jpg|png|webp)$')
            .hasMatch(uri.path),
      'image.tmdb.org' => !uri.hasQuery &&
          RegExp(r'^/t/p/(original|w[0-9]+)/[a-zA-Z0-9_-]+\.(jpg|png|webp)$').hasMatch(uri.path),
      _ => false,
    };
  }

  Future<Uint8List> _fetchCover(
    String url,
    Completer<void> abort,
    RequestContext context,
  ) async {
    const headers = {
      'User-Agent': HttpBangumiSearchClient.userAgent,
      'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
    };
    final network = VelaNetworkSettingsStore.instance;
    final revision = network.revision;
    bool current(Uri target) => identical(network, VelaNetworkSettingsStore.instance) &&
        network.revision == revision && network.canRequestBangumi &&
        network.value.allowsBangumiUri(target);
    final original = Uri.parse(url);
    _policy.validateUri(original, headers);
    final rewritten = urlRewriter != null ? urlRewriter!(original) : original;
    if (rewritten == null ||
        !VelaNetworkSettingsStore.instance.value.allowsBangumiUri(rewritten)) {
      _recordFailure(original, 0, 'blocked');
      throw const Cancelled();
    }
    // The effective origin is known only after rewriting and on each redirect.
    // Share cooldown across URLs, never across origins or network revisions.
    bool limited(Uri target, {bool received429 = false, String? retryAfter}) {
      final origin = target.origin;
      var until = _throttledUntil[origin];
      if (received429) {
        final next = BangumiBudget.retryDeadline(retryAfter);
        if (until == null || next.isAfter(until)) until = next;
        _remember(_throttledUntil, 64, origin, until);
      } else if (until == null || !until.isAfter(cooldownClock())) {
        _throttledUntil.remove(origin);
        return false;
      }
      _inFlight[url]?.rateLimited = true;
      _remember(_failedUntil, 256, url, until);
      _recordFailure(target, 429, 'rate-limited');
      return true;
    }

    var uri = rewritten;
    for (var hop = 0; hop <= 2; hop++) {
      final settings = VelaNetworkSettingsStore.instance.value;
      if (!settings.allowsBangumiUri(uri)) {
        _recordFailure(uri, 0, 'blocked');
        throw const Cancelled();
      }
      _policy.validateUri(uri, headers);
      if (abort.isCompleted) throw const Cancelled();
      if (limited(uri)) return Uint8List(0);
      final target = await _hops.resolveHopTarget(uri, context);
      if (abort.isCompleted) throw const Cancelled();
      if (!current(uri)) throw const Cancelled();
      if (limited(uri)) return Uint8List(0);
      String? location;
      final officialImage = hop == 0 && original == uri && !settings.usesCustomBangumiBaseUrl &&
          usesArtworkHostname(uri, target.proxyEndpoint?.host);
      if (!officialImage && clientFactory == null && _proxyProvider == null) {
        // Use the verified IP for both direct sockets and CONNECT. A second
        // DNS lookup by a generic HTTP client would allow rebinding.
        final result = await _hops.sendHop(
          method: 'GET',
          uri: uri,
          headers: headers,
          body: null,
          maxBytes: _maxBytes,
          context: context,
          target: target,
          requestTimeout: timeout,
          range: null,
          allowShorterRange: false,
        );
        if (abort.isCompleted || !current(uri)) throw const Cancelled();
        if (result.statusCode == 429) {
          // A pinned hop can report status alone. Use the standard fallback then.
          limited(uri, received429: true, retryAfter: result.headers?['retry-after']);
          return Uint8List(0);
        }
        if (!result.redirect) {
          final isImage = _isImageContentType(result.headers?['content-type']);
          if (result.statusCode < 200 || result.statusCode >= 300 || !isImage) {
            _recordFailure(
              uri,
              result.statusCode,
              isImage ? 'http-${result.statusCode}' : 'non-image',
            );
            return Uint8List(0);
          }
          return result.bodyBytes ?? Uint8List(0);
        }
        location = result.location;
      } else {
        // Local proxies may choose the wrong TLS origin on CONNECT to an IP.
        // Reuse the Bangumi client with normal TLS verification and manual redirects.
        final client = await _ensureClient();
        if (!current(uri)) throw const Cancelled();
        if (abort.isCompleted) throw const Cancelled();
        if (limited(uri)) return Uint8List(0);
        final request =
            http.AbortableRequest('GET', uri, abortTrigger: abort.future)
              ..followRedirects = false
              ..headers.addAll(headers);
        final response = await client.send(request);
        if (abort.isCompleted || !current(uri)) {
          await response.stream.listen(null).cancel();
          throw const Cancelled();
        }
        if (response.statusCode == 429) {
          limited(uri, received429: true, retryAfter: response.headers['retry-after']);
          await response.stream.listen(null).cancel();
          return Uint8List(0);
        }
        if (!redirectStatuses.contains(response.statusCode)) {
          return _readCover(response, uri);
        }
        await response.stream.listen(null).cancel();
        location = response.headers['location'];
      }
      if (!current(uri) || settings.usesCustomBangumiBaseUrl || location == null) break;
      uri = _policy.resolveRedirect(uri, location);
    }
    throw const FormatException();
  }

  Future<Uint8List> _readCover(http.StreamedResponse response, Uri uri) async {
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        (response.contentLength ?? 0) > _maxBytes) {
      await response.stream.listen(null).cancel();
      _recordFailure(uri, response.statusCode, 'http-${response.statusCode}');
      return Uint8List(0);
    }
    if (!_isImageContentType(response.headers['content-type'])) {
      await response.stream.listen(null).cancel();
      _recordFailure(uri, response.statusCode, 'non-image');
      return Uint8List(0);
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (builder.length + chunk.length > _maxBytes) return Uint8List(0);
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<File?> _download(
    String url,
    File file,
    Completer<void> abort,
    RequestContext context,
  ) async {
    File? temp;
    try {
      Uint8List bytes;
      try {
        bytes = await _fetchCover(url, abort, context);
      } on IOException {
        if (abort.isCompleted || !await _refreshProxyForRetry()) rethrow;
        bytes = await _fetchCover(url, abort, context);
      } on http.ClientException {
        if (abort.isCompleted || !await _refreshProxyForRetry()) rethrow;
        bytes = await _fetchCover(url, abort, context);
      }
      if (abort.isCompleted || bytes.isEmpty) return null;
      await _directory.create(recursive: true);
      temp = File('${file.path}.$pid.${_tempSequence++}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      if (abort.isCompleted) return null;
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
      temp = null;
      return file;
    } on TransportFailure catch (error) {
      _recordFailure(Uri.tryParse(url), 0, error.status.name);
      return null;
    } on TimeoutException {
      _recordFailure(Uri.tryParse(url), 0, 'timeout');
      return null;
    } catch (_) {
      return null;
    } finally {
      if (temp != null) {
        try {
          await temp.delete();
        } catch (_) {}
      }
    }
  }

  @visibleForTesting
  void close() {
    for (final job in _inFlight.values) {
      job.cancellation.cancel();
    }
    _inFlight.clear();
    _throttledUntil.clear();
    _failedUntil.clear();
    _hops.close();
    _proxyProvider?.close();
    _client?.close();
    _client = null;
    _clientFuture = null;
  }
}
