import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../quality/network_acceleration_policy.dart';
import '../quality/network_settings.dart';
import 'bangumi_search_client.dart';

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
    ProxyAwareHttpClientProvider? proxyProvider,
    this.maxConcurrentDownloads = 6,
    this.maxDiskBytes = 200 * 1024 * 1024,
    this.timeout = const Duration(seconds: 8),
  }) : _proxyProvider = clientFactory == null
           ? (proxyProvider ?? ProxyAwareHttpClientProvider())
           : null;

  static Uri _rewriteCover(Uri original) {
    final policy = NetworkAccelerationPolicy(VelaNetworkSettingsStore.instance.value);
    return Uri.parse(policy.cover(original.toString())!);
  }

  static StreamCoverCache instance = StreamCoverCache();

  final VelaDataDir? dataDir;
  final Uri Function(Uri)? urlRewriter;
  final Future<http.Client> Function()? clientFactory;
  final ProxyAwareHttpClientProvider? _proxyProvider;
  final int maxConcurrentDownloads;
  final int maxDiskBytes;
  final Duration timeout;

  late final Directory _directory = Directory(
    (dataDir ?? VelaDataDir.current()).child('stream_covers'),
  );
  final Map<String, File> _memory = <String, File>{};
  final Map<String, Future<File?>> _inFlight = <String, Future<File?>>{};
  final Map<String, DateTime> _failedUntil = <String, DateTime>{};
  final List<Completer<void>> _waiters = <Completer<void>>[];
  http.Client? _client;
  Future<http.Client>? _clientFuture;
  int _activeDownloads = 0;
  int _tempSequence = 0;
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

  File? _memoryOrDisk(String url) {
    final file = _fileFor(url);
    final memory = _memory[url];
    if (memory != null) {
      if (memory.existsSync()) return memory;
      _memory.remove(url);
    }
    if (file.existsSync()) {
      _memory[url] = file;
      return file;
    }
    return null;
  }

  /// Synchronous hit used to render cached covers without a placeholder frame.
  File? peek(String? rawUrl) {
    final url = _normalize(rawUrl);
    if (url == null) return null;
    return _memoryOrDisk(url);
  }

  Future<void> evict(String? rawUrl, {File? failedFile}) async {
    final url = _normalize(rawUrl);
    if (url == null) return;
    if (failedFile != null && !identical(_memory[url], failedFile)) return;
    _failedUntil.remove(url);
    final file = _memory.remove(url) ?? _fileFor(url);
    try {
      await file.delete();
    } on FileSystemException {
      // Already removed or temporarily locked.
    }
  }

  Future<File?> resolve(String? rawUrl) {
    final url = _normalize(rawUrl);
    if (url == null) return Future<File?>.value();
    final hit = _memoryOrDisk(url);
    if (hit != null) return Future<File?>.value(hit);
    final existing = _inFlight[url];
    if (existing != null) return existing;
    final future = _load(url).whenComplete(() {
      _inFlight.remove(url);
    });
    _inFlight[url] = future;
    return future;
  }

  Future<File?> _load(String url) async {
    final failedUntil = _failedUntil[url];
    if (failedUntil != null && failedUntil.isAfter(DateTime.now())) {
      return null;
    }
    final file = _fileFor(url);
    final result = await _enqueueDownload(url, file);
    if (result == null) {
      _failedUntil[url] = DateTime.now().add(const Duration(seconds: 15));
      return null;
    }
    _failedUntil.remove(url);
    _memory[url] = result;
    _schedulePrune();
    return result;
  }

  void _schedulePrune() {
    if (_pruneScheduled) return;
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
          entries.add((
            file: entity,
            size: stat.size,
            modified: stat.modified,
          ));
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
        _memory.removeWhere((_, file) => file.path == path);
      } catch (_) {}
    }
  }

  @visibleForTesting
  Future<void> pruneDiskNow() => _pruneDisk();

  Future<File?> _enqueueDownload(String url, File file) async {
    if (_activeDownloads >= maxConcurrentDownloads) {
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await waiter.future;
    }
    _activeDownloads++;
    try {
      return await _download(url, file);
    } finally {
      _activeDownloads--;
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete();
      }
    }
  }

  Future<http.Client> _ensureClient() {
    final factory = clientFactory;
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

  Future<http.StreamedResponse> _sendCoverRequest(String url) async {
    final client = await _ensureClient();
    final original = Uri.parse(url);
    final request = http.Request('GET', urlRewriter?.call(original) ?? original)
      ..headers['User-Agent'] = HttpBangumiSearchClient.userAgent
      ..headers['Accept'] =
          'image/avif,image/webp,image/apng,image/*,*/*;q=0.8';
    return client.send(request).timeout(timeout);
  }

  Future<File?> _download(String url, File file) async {
    File? temp;
    try {
      http.StreamedResponse response;
      try {
        response = await _sendCoverRequest(url);
      } on SocketException {
        if (!await _refreshProxyForRetry()) rethrow;
        response = await _sendCoverRequest(url);
      } on http.ClientException {
        if (!await _refreshProxyForRetry()) rethrow;
        response = await _sendCoverRequest(url);
      }
      final status = response.statusCode;
      if (status < 200 || status >= 300) {
        await response.stream.listen(null).cancel();
        return null;
      }
      const maxBytes = 8 * 1024 * 1024;
      if ((response.contentLength ?? 0) > maxBytes) {
        await response.stream.listen(null).cancel();
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(timeout)) {
        if (builder.length + chunk.length > maxBytes) return null;
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) return null;
      await _directory.create(recursive: true);
      temp = File('${file.path}.$pid.${_tempSequence++}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await temp.rename(file.path);
      temp = null;
      return file;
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
    _proxyProvider?.close();
    _client?.close();
    _client = null;
    _clientFuture = null;
  }
}
