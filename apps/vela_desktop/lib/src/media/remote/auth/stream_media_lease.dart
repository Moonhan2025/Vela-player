import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stream_transport.dart';

/// Restricted fetch callback shape that mirrors [StreamTransport.get].
/// Callers may wrap it for tests or policy; it never receives local request data.
typedef StreamLeaseResourceFetcher =
    Future<StreamFetchResult> Function(
      Uri uri, {
      Map<String, String>? headers,
      int? maxBytes,
      StreamRequestCancellation? cancellation,
    });

enum StreamMediaLeaseError {
  cancelled('媒体会话已取消'),
  sourceRejected('播放源不符合限域要求'),
  unsupportedEncryption('不支持加密的流媒体引用'),
  unsupportedReference('流媒体包含不受支持的引用'),
  crossOriginReference('流媒体引用超出同源范围'),
  tooManyResources('流媒体资源数量超过限制'),
  manifestTooLarge('流媒体清单超过大小限制'),
  closed('媒体会话已关闭'),
  invalidArgument('媒体会话参数不合法'),
  upstreamFailed('上游资源获取失败'),
  upstreamTimeout('上游资源获取超时'),
  upstreamContentType('上游资源类型不受支持'),
  upstreamTooLarge('上游资源超过大小限制'),
  rangeNotSatisfiable('请求字节范围无效'),
  requestRejected('本地请求被拒绝');

  const StreamMediaLeaseError(this.safeMessage);
  final String safeMessage;
}

final class StreamMediaLeaseException implements Exception {
  const StreamMediaLeaseException(this.error, {this.detailCode});

  final StreamMediaLeaseError error;
  final String? detailCode;
  String get safeMessage => error.safeMessage;

  @override
  String toString() => 'StreamMediaLeaseException(${error.name}): $safeMessage';
}

enum _ResourceKind { masterPlaylist, mediaPlaylist, remoteBytes }

final class _LeaseResource {
  _LeaseResource.manifest(this.kind, this.manifestBytes)
    : upstream = null,
      pinned = false,
      contentType = _hlsContentType;

  _LeaseResource.bytes(this.upstream, {this.pinned = false})
    : kind = _ResourceKind.remoteBytes,
      manifestBytes = null,
      contentType = null;

  final _ResourceKind kind;
  final Uint8List? manifestBytes;
  final Uri? upstream;
  final bool pinned;
  String? contentType;
}

final class _FetchedResource {
  const _FetchedResource(this.bytes, this.contentType);
  final Uint8List bytes;
  final String contentType;
}

const int _defaultMediaCacheBytes = 24 * 1024 * 1024;

final class _CachedLeaseBytes {
  const _CachedLeaseBytes(this.bytes, {required this.pinned});
  final Uint8List bytes;
  final bool pinned;
}

final class _LeaseByteLruCache {
  _LeaseByteLruCache(this.maxBytes);

  final int maxBytes;
  final LinkedHashMap<String, _CachedLeaseBytes> _entries =
      LinkedHashMap<String, _CachedLeaseBytes>();
  int _totalBytes = 0;

  int get totalBytes => _totalBytes;

  Uint8List? get(String key) {
    final entry = _entries.remove(key);
    if (entry == null) return null;
    _entries[key] = entry;
    return entry.bytes;
  }

  void put(String key, Uint8List bytes, {required bool pinned}) {
    final existing = _entries.remove(key);
    if (existing != null) _totalBytes -= existing.bytes.length;
    if (bytes.length > maxBytes) return;
    _entries[key] = _CachedLeaseBytes(bytes, pinned: pinned);
    _totalBytes += bytes.length;
    _trim();
  }

  void _trim() {
    while (_totalBytes > maxBytes && _entries.isNotEmpty) {
      String? victim;
      for (final entry in _entries.entries) {
        if (!entry.value.pinned) {
          victim = entry.key;
          break;
        }
      }
      victim ??= _entries.keys.first;
      final removed = _entries.remove(victim);
      if (removed != null) _totalBytes -= removed.bytes.length;
    }
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
  }
}

final class _LeaseHttpFailure implements Exception {
  const _LeaseHttpFailure(this.statusCode);
  final int statusCode;
}

final class _RangeSlice {
  const _RangeSlice.ok(this.start, this.end) : invalid = false;
  const _RangeSlice.invalid() : start = 0, end = -1, invalid = true;

  final int start;
  final int end;
  final bool invalid;
}

const _hlsContentType = 'application/vnd.apple.mpegurl';

final class _ConcurrencyGate {
  _ConcurrencyGate(this.maxActive);

  final int maxActive;
  int _active = 0;
  bool _closed = false;
  final List<Completer<bool>> _waiters = <Completer<bool>>[];

  Future<bool> acquire(Duration timeout) async {
    if (_closed) return false;
    if (_active < maxActive) {
      _active++;
      return true;
    }
    final waiter = Completer<bool>();
    _waiters.add(waiter);
    final granted = await waiter.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(waiter);
        return false;
      },
    );
    if (!granted || _closed) {
      if (granted) release();
      return false;
    }
    return true;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) waiter.complete(true);
      return;
    }
    if (_active > 0) _active--;
  }

  void close() {
    _closed = true;
    final pending = _waiters.toList();
    _waiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) waiter.complete(false);
    }
  }
}

/// One-session loopback HLS mapping backed by an already validated VOD resource
/// table. It is not a general proxy: only exact opaque session paths are served.
final class StreamMediaLease {
  StreamMediaLease._(
    this._server,
    this._port,
    this._manifestUri,
    this._resources,
    this._headers,
    this._mediaOrigin,
    this._timeout,
    this._maxResourceBytes,
    this._cache,
    this._gate,
    this._resourceFetcher,
    this._transport,
  );

  final HttpServer _server;
  final int _port;
  final Uri _manifestUri;
  final Map<String, _LeaseResource> _resources;
  final Map<String, String> _headers;
  final String _mediaOrigin;
  final Duration _timeout;
  final int _maxResourceBytes;
  final _LeaseByteLruCache _cache;
  final _ConcurrencyGate _gate;
  final StreamLeaseResourceFetcher? _resourceFetcher;
  final StreamTransport? _transport;
  final Set<StreamRequestCancellation> _activeCancels =
      <StreamRequestCancellation>{};
  final Map<String, Future<_FetchedResource>> _inFlight =
      <String, Future<_FetchedResource>>{};
  final StreamRequestCancellation _prefetchCancel =
      StreamRequestCancellation();

  bool _released = false;

  int get port => _port;
  Uri get manifestUri => _manifestUri;
  bool get isReleased => _released;
  int get cachedResourceBytes => _cache.totalBytes;

  String get _expectedHost => '127.0.0.1:$_port';
  String get _expectedOrigin => 'http://$_expectedHost';

  static Future<StreamMediaLease> start({
    required StreamTransport transport,
    required Uri sourceUri,
    Map<String, String> headers = const <String, String>{},
    HlsVodLoader? loader,
    int? variantIndex,
    StreamLeaseResourceFetcher? resourceFetcher,
    Duration timeout = const Duration(seconds: 15),
    int maxPlaylistBytes = 1024 * 1024,
    int maxResourceBytes = 8 * 1024 * 1024,
    int maxCacheBytes = _defaultMediaCacheBytes,
    int maxConcurrentRequests = 4,
    int maxResources = 2048,
    StreamRequestCancellation? cancellation,
    bool prefetchInitialSegments = true,
  }) async {
    if (timeout <= Duration.zero ||
        maxPlaylistBytes <= 0 ||
        maxResourceBytes <= 0 ||
        maxCacheBytes <= 0 ||
        maxConcurrentRequests <= 0 ||
        maxConcurrentRequests > 64 ||
        maxResources <= 0 ||
        maxResources > 8192) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.invalidArgument,
      );
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamMediaLeaseException(StreamMediaLeaseError.cancelled);
    }
    final publicCdn =
        transport.hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly;
    var effectiveHeaders = _withDefaultMediaHeaders(
      publicCdn ? _safeMediaHeaders(headers) : _sanitizeCookieHeaders(headers),
    );
    HlsVodLoadResult loaded;
    final hlsLoader = loader ?? HlsVodLoader(transport);
    try {
      Future<HlsVodLoadResult> loadWith(Map<String, String> loadHeaders) =>
          hlsLoader.load(
            sourceUri,
            headers: loadHeaders,
            variantIndex: variantIndex,
            cancellation: cancellation,
          );
      HlsVodLoadResult? attempt;
      var attemptHeaders = effectiveHeaders;
      try {
        attempt = await loadWith(attemptHeaders);
      } on HlsFetchException catch (error) {
        if (error.statusCode != 403) rethrow;
        HlsFetchException lastError = error;
        if (_hasHeader(attemptHeaders, 'origin')) {
          attemptHeaders = _withDefaultMediaHeaders(
            _stripHeader(attemptHeaders, 'origin'),
          );
          try {
            attempt = await loadWith(attemptHeaders);
            effectiveHeaders = attemptHeaders;
          } on HlsFetchException catch (second) {
            if (second.statusCode != 403) rethrow;
            lastError = second;
          }
        }
        if (attempt == null && _hasRefererOrOrigin(attemptHeaders)) {
          final stripped = _withDefaultMediaHeaders(
            _stripRefererAndOrigin(attemptHeaders),
          );
          try {
            attempt = await loadWith(stripped);
            effectiveHeaders = stripped;
          } on HlsFetchException catch (third) {
            if (third.statusCode != 403) rethrow;
            lastError = third;
          }
        }
        if (attempt == null) throw lastError;
      }
      loaded = attempt;
    } on HlsFetchException catch (error) {
      final detailCode = 'http:${error.statusCode ?? error.status.name}';
      if (error.status == StreamFetchStatus.cancelled ||
          (cancellation?.isCancelled ?? false)) {
        throw StreamMediaLeaseException(
          StreamMediaLeaseError.cancelled,
          detailCode: detailCode,
        );
      }
      if (error.status == StreamFetchStatus.timeout) {
        throw StreamMediaLeaseException(
          StreamMediaLeaseError.upstreamTimeout,
          detailCode: detailCode,
        );
      }
      throw StreamMediaLeaseException(
        StreamMediaLeaseError.upstreamFailed,
        detailCode: detailCode,
      );
    } on HlsPlaylistException catch (error) {
      if (cancellation?.isCancelled ?? false) {
        throw const StreamMediaLeaseException(
          StreamMediaLeaseError.cancelled,
        );
      }
      final detail = error.detail;
      final detailCode = detail == null || detail.isEmpty
          ? 'playlist:${error.reason.name}'
          : 'playlist:${error.reason.name}:$detail';
      throw StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
        detailCode: detailCode,
      );
    } catch (_) {
      if (cancellation?.isCancelled ?? false) {
        throw const StreamMediaLeaseException(
          StreamMediaLeaseError.cancelled,
        );
      }
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
      );
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamMediaLeaseException(StreamMediaLeaseError.cancelled);
    }

    final playlist = loaded.playlist;
    if (playlist.kind != HlsPlaylistKind.media ||
        !playlist.isVod ||
        !playlist.endList ||
        playlist.targetDuration == null ||
        playlist.segments.isEmpty) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
      );
    }
    final mediaOrigin = loaded.playlistUri.origin;
    final rootOrigin = loaded.master?.baseUri.origin ?? mediaOrigin;
    if (!publicCdn && mediaOrigin != rootOrigin) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.crossOriginReference,
      );
    }
    final master = loaded.master;
    final variant = loaded.variant;
    if (master != null && variant == null) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
      );
    }
    if (master != null &&
        master.renditions.any(
          (rendition) =>
              rendition.uri != null &&
              rendition.type != HlsRenditionType.audio &&
              rendition.type != HlsRenditionType.subtitles,
        )) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.unsupportedReference,
      );
    }
    if (variant != null &&
        (publicCdn
            ? !_isPublicHttpsMediaUri(variant.uri)
            : _isCrossOrigin(variant.uri, rootOrigin))) {
      throw StreamMediaLeaseException(
        publicCdn
            ? StreamMediaLeaseError.sourceRejected
            : StreamMediaLeaseError.crossOriginReference,
      );
    }
    bool isSupportedKey(HlsKey? key) {
      if (key == null) return true;
      if (key.method == HlsKeyMethod.none) return key.uri == null;
      return key.method == HlsKeyMethod.aes128 && key.uri != null;
    }

    if (playlist.keys.any((key) => !isSupportedKey(key))) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.unsupportedEncryption,
      );
    }
    void validateReference(Uri uri) {
      if (publicCdn) {
        if (!_isPublicHttpsMediaUri(uri)) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.sourceRejected,
          );
        }
      } else {
        _requireSameOrigin(uri, mediaOrigin);
      }
    }

    for (final key in playlist.keys) {
      final uri = key.uri;
      if (key.method == HlsKeyMethod.aes128 && uri != null) {
        validateReference(uri);
      }
    }
    for (final segment in playlist.segments) {
      final key = segment.key;
      if (!isSupportedKey(key)) {
        throw const StreamMediaLeaseException(
          StreamMediaLeaseError.unsupportedEncryption,
        );
      }
      if (key != null && key.uri != null) validateReference(key.uri!);
      validateReference(segment.uri);
      final init = segment.initSection;
      if (init != null) validateReference(init.uri);
    }
    for (final init in playlist.initSections) {
      validateReference(init.uri);
    }

    Future<HlsPlaylist> loadRenditionPlaylist(Uri uri) async {
      try {
        final result = await hlsLoader.load(
          uri,
          headers: effectiveHeaders,
          cancellation: cancellation,
        );
        final renditionPlaylist = result.playlist;
        if (renditionPlaylist.kind != HlsPlaylistKind.media ||
            !renditionPlaylist.endList ||
            renditionPlaylist.targetDuration == null ||
            renditionPlaylist.segments.isEmpty) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.sourceRejected,
          );
        }
        return renditionPlaylist;
      } on StreamMediaLeaseException {
        rethrow;
      } on HlsFetchException catch (error) {
        final detailCode = 'http:${error.statusCode ?? error.status.name}';
        if (error.status == StreamFetchStatus.cancelled ||
            (cancellation?.isCancelled ?? false)) {
          throw StreamMediaLeaseException(
            StreamMediaLeaseError.cancelled,
            detailCode: detailCode,
          );
        }
        if (error.status == StreamFetchStatus.timeout) {
          throw StreamMediaLeaseException(
            StreamMediaLeaseError.upstreamTimeout,
            detailCode: detailCode,
          );
        }
        throw StreamMediaLeaseException(
          StreamMediaLeaseError.upstreamFailed,
          detailCode: detailCode,
        );
      } on HlsPlaylistException catch (error) {
        if (cancellation?.isCancelled ?? false) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.cancelled,
          );
        }
        final detail = error.detail;
        final detailCode = detail == null || detail.isEmpty
            ? 'playlist:${error.reason.name}'
            : 'playlist:${error.reason.name}:$detail';
        throw StreamMediaLeaseException(
          StreamMediaLeaseError.sourceRejected,
          detailCode: detailCode,
        );
      } catch (_) {
        if (cancellation?.isCancelled ?? false) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.cancelled,
          );
        }
        throw const StreamMediaLeaseException(
          StreamMediaLeaseError.sourceRejected,
        );
      }
    }

    final renditionPlaylists = <String, HlsPlaylist>{};
    if (master != null) {
      for (final rendition in master.renditions) {
        final uri = rendition.uri;
        if (uri == null) continue;
        if (rendition.type != HlsRenditionType.audio &&
            rendition.type != HlsRenditionType.subtitles) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.unsupportedReference,
          );
        }
        validateReference(uri);
        final key = uri.toString();
        if (renditionPlaylists.containsKey(key)) continue;
        final renditionPlaylist = await loadRenditionPlaylist(uri);
        if (renditionPlaylist.keys.any((key) => !isSupportedKey(key))) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.unsupportedEncryption,
          );
        }
        for (final key in renditionPlaylist.keys) {
          final keyUri = key.uri;
          if (key.method == HlsKeyMethod.aes128 && keyUri != null) {
            validateReference(keyUri);
          }
        }
        for (final segment in renditionPlaylist.segments) {
          final key = segment.key;
          if (!isSupportedKey(key)) {
            throw const StreamMediaLeaseException(
              StreamMediaLeaseError.unsupportedEncryption,
            );
          }
          if (key != null && key.uri != null) validateReference(key.uri!);
          validateReference(segment.uri);
          final init = segment.initSection;
          if (init != null) validateReference(init.uri);
        }
        for (final init in renditionPlaylist.initSections) {
          validateReference(init.uri);
        }
        renditionPlaylists[key] = renditionPlaylist;
      }
    }

    final upstreamTokenByUri = <String, String>{};
    final usedTokens = <String>{};
    final random = Random.secure();

    String tokenForUri(Uri uri) {
      final key = uri.toString();
      final existing = upstreamTokenByUri[key];
      if (existing != null) return existing;
      if (upstreamTokenByUri.length >= maxResources) {
        throw const StreamMediaLeaseException(
          StreamMediaLeaseError.tooManyResources,
        );
      }
      final token = _opaqueToken(random, 18, usedTokens);
      upstreamTokenByUri[key] = token;
      return token;
    }

    for (final key in playlist.keys) {
      final uri = key.uri;
      if (key.method == HlsKeyMethod.aes128 && uri != null) {
        tokenForUri(uri);
      }
    }
    for (final segment in playlist.segments) {
      final key = segment.key;
      if (key != null && key.uri != null) tokenForUri(key.uri!);
      tokenForUri(segment.uri);
      final init = segment.initSection;
      if (init != null) tokenForUri(init.uri);
    }
    for (final init in playlist.initSections) {
      tokenForUri(init.uri);
    }
    for (final entry in renditionPlaylists.entries) {
      tokenForUri(Uri.parse(entry.key));
      final renditionPlaylist = entry.value;
      for (final key in renditionPlaylist.keys) {
        final keyUri = key.uri;
        if (key.method == HlsKeyMethod.aes128 && keyUri != null) {
          tokenForUri(keyUri);
        }
      }
      for (final segment in renditionPlaylist.segments) {
        final key = segment.key;
        if (key != null && key.uri != null) tokenForUri(key.uri!);
        tokenForUri(segment.uri);
        final init = segment.initSection;
        if (init != null) tokenForUri(init.uri);
      }
      for (final init in renditionPlaylist.initSections) {
        tokenForUri(init.uri);
      }
    }

    final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } catch (_) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
      );
    }
    try {
      final port = server.port;
      final sessionToken = _opaqueToken(random, 32, usedTokens);
      final mediaToken = _opaqueToken(random, 18, usedTokens);
      final masterToken = master == null
          ? null
          : _opaqueToken(random, 18, usedTokens);

      String localUrl(String token) =>
          'http://127.0.0.1:$port/$sessionToken/$token';
      final resourceKeyForUri = <String, String>{
        for (final entry in upstreamTokenByUri.entries)
          entry.key: entry.value,
      };

      String localUrlForUpstream(Uri uri) {
        final token = resourceKeyForUri[uri.toString()];
        if (token == null) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.unsupportedReference,
          );
        }
        return localUrl(token);
      }

      final resources = <String, _LeaseResource>{};
      final pinnedUris = <String>{
        for (final key in playlist.keys)
          if (key.method == HlsKeyMethod.aes128 && key.uri != null)
            key.uri!.toString(),
        for (final segment in playlist.segments) ...[
          if (segment.key?.uri != null) segment.key!.uri!.toString(),
          if (segment.initSection != null)
            segment.initSection!.uri.toString(),
        ],
        for (final init in playlist.initSections) init.uri.toString(),
        for (final renditionPlaylist in renditionPlaylists.values) ...[
          for (final key in renditionPlaylist.keys)
            if (key.method == HlsKeyMethod.aes128 && key.uri != null)
              key.uri!.toString(),
          for (final segment in renditionPlaylist.segments) ...[
            if (segment.key?.uri != null) segment.key!.uri!.toString(),
            if (segment.initSection != null)
              segment.initSection!.uri.toString(),
          ],
          for (final init in renditionPlaylist.initSections)
            init.uri.toString(),
        ],
      };
      String pathOf(String token) => '/$sessionToken/$token';

      final renditionUris = renditionPlaylists.keys.toSet();
      for (final entry in upstreamTokenByUri.entries) {
        if (renditionUris.contains(entry.key)) continue;
        resources[pathOf(entry.value)] = _LeaseResource.bytes(
          Uri.parse(entry.key),
          pinned: pinnedUris.contains(entry.key),
        );
      }

      final mediaBytes = _buildMediaPlaylist(
        playlist,
        localUrlForUpstream,
        maxPlaylistBytes,
      );
      resources[pathOf(mediaToken)] = _LeaseResource.manifest(
        _ResourceKind.mediaPlaylist,
        mediaBytes,
      );

      for (final entry in renditionPlaylists.entries) {
        final token = upstreamTokenByUri[entry.key]!;
        final renditionBytes = _buildMediaPlaylist(
          entry.value,
          localUrlForUpstream,
          maxPlaylistBytes,
        );
        resources[pathOf(token)] = _LeaseResource.manifest(
          _ResourceKind.mediaPlaylist,
          renditionBytes,
        );
      }

      if (master != null && masterToken != null) {
        final masterBytes = _buildMasterPlaylist(
          master,
          variant!,
          localUrl(mediaToken),
          localUrlForUpstream,
          maxPlaylistBytes,
        );
        resources[pathOf(masterToken)] = _LeaseResource.manifest(
          _ResourceKind.masterPlaylist,
          masterBytes,
        );
      }

      final initialPrefetchSet = <String>{};
      void addPrefetchUri(Uri? uri) {
        if (uri == null) return;
        final token = upstreamTokenByUri[uri.toString()];
        if (token == null) return;
        final path = pathOf(token);
        if (resources.containsKey(path)) initialPrefetchSet.add(path);
      }

      final initialSegments = playlist.segments.take(2).toList(growable: false);
      for (final segment in initialSegments) {
        final key = segment.key;
        if (key != null && key.method == HlsKeyMethod.aes128) {
          addPrefetchUri(key.uri);
        }
      }
      for (final segment in initialSegments) {
        addPrefetchUri(segment.initSection?.uri);
      }
      for (final segment in initialSegments) {
        addPrefetchUri(segment.uri);
      }
      final initialPrefetchPaths = List<String>.unmodifiable(initialPrefetchSet);

      final entryPath = pathOf(masterToken ?? mediaToken);
      final manifestUri = Uri.parse(
        'http://127.0.0.1:$port$entryPath',
      );
      final lease = StreamMediaLease._(
        server,
        port,
        manifestUri,
        Map<String, _LeaseResource>.of(resources),
        effectiveHeaders,
        mediaOrigin,
        timeout,
        maxResourceBytes,
        _LeaseByteLruCache(maxCacheBytes),
        _ConcurrencyGate(maxConcurrentRequests),
        resourceFetcher,
        transport,
      );
      server.listen(
        (request) {
          unawaited(lease._handle(request));
        },
        onError: (_) {},
      );
      if (prefetchInitialSegments && initialPrefetchPaths.isNotEmpty) {
        unawaited(lease._prefetchInitialResources(initialPrefetchPaths));
      }
      return lease;
    } catch (error) {
      await server.close(force: true);
      if (error is StreamMediaLeaseException) rethrow;
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.sourceRejected,
      );
    }
  }

  static Map<String, String> headersForResource(
    Map<String, String> headers, {
    required String mediaOrigin,
    required Uri resourceUri,
  }) {
    if (headers.isEmpty || resourceUri.origin == mediaOrigin) return headers;
    final scoped = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.trim().toLowerCase();
      if (lower == 'referer' || lower == 'cookie') continue;
      scoped[entry.key] = entry.value;
    }
    return Map<String, String>.unmodifiable(scoped);
  }

  static bool _hasHeader(Map<String, String> headers, String name) =>
      headers.keys.any((key) => key.trim().toLowerCase() == name);

  static bool _hasRefererOrOrigin(Map<String, String> headers) =>
      _hasHeader(headers, 'referer') || _hasHeader(headers, 'origin');

  static Map<String, String> _stripHeader(
    Map<String, String> headers,
    String name,
  ) {
    final stripped = <String, String>{};
    for (final entry in headers.entries) {
      if (entry.key.trim().toLowerCase() == name) continue;
      stripped[entry.key] = entry.value;
    }
    return Map<String, String>.unmodifiable(stripped);
  }

  static Map<String, String> _stripRefererAndOrigin(
    Map<String, String> headers,
  ) {
    final stripped = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.trim().toLowerCase();
      if (lower == 'referer' || lower == 'origin') continue;
      stripped[entry.key] = entry.value;
    }
    return Map<String, String>.unmodifiable(stripped);
  }

  static Map<String, String> _withDefaultMediaHeaders(
    Map<String, String> headers,
  ) {
    final result = Map<String, String>.from(headers);
    bool has(String name) => result.keys.any(
      (key) => key.trim().toLowerCase() == name,
    );
    if (!has('user-agent')) {
      result['User-Agent'] = kDefaultMediaUserAgent;
    }
    if (!has('accept')) {
      result['Accept'] = '*/*';
    }
    if (!has('accept-language')) {
      result['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8';
    }
    return Map<String, String>.unmodifiable(result);
  }

  static bool _isSafeCookieValue(String value) =>
      value.isNotEmpty &&
      value.length <= 4096 &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

  static Map<String, String> _sanitizeCookieHeaders(
    Map<String, String> headers,
  ) {
    final cleaned = <String, String>{};
    for (final entry in headers.entries) {
      if (entry.key.trim().toLowerCase() == 'cookie') {
        final value = entry.value.trim();
        if (_isSafeCookieValue(value)) {cleaned['Cookie'] = value;}
        continue;
      }
      cleaned[entry.key] = entry.value;
    }
    return cleaned;
  }

  static Map<String, String> _safeMediaHeaders(Map<String, String> headers) {
    final safe = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.trim().toLowerCase();
      if (lower == 'referer' ||
          lower == 'user-agent' ||
          lower == 'origin' ||
          lower == 'accept' ||
          lower == 'accept-language') {
        safe[entry.key] = entry.value;
      } else if (lower == 'cookie') {
        final value = entry.value.trim();
        if (_isSafeCookieValue(value)) {
          safe['Cookie'] = value;
        }
      }
    }
    return safe;
  }

  static void _requireSameOrigin(Uri uri, String origin) {
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.unsupportedReference,
      );
    }
    if (uri.origin != origin) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.crossOriginReference,
      );
    }
  }

  static bool _isCrossOrigin(Uri uri, String origin) {
    final scheme = uri.scheme.toLowerCase();
    return (scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.origin != origin;
  }

  static bool _isPublicHttpsMediaUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        (uri.hasPort && (uri.port <= 0 || uri.port > 65535))) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' || host.endsWith('.localhost')) return false;
    final literal = InternetAddress.tryParse(host);
    if (literal != null && !StreamAddressPolicy.isPublicAddress(literal)) {
      return false;
    }
    return true;
  }

  static String _opaqueToken(
    Random random,
    int byteCount,
    Set<String> used,
  ) {
    while (true) {
      final bytes = List<int>.generate(
        byteCount,
        (_) => random.nextInt(256),
        growable: false,
      );
      final token = base64Url.encode(bytes).replaceAll('=', '');
      if (used.add(token)) return token;
    }
  }

  static String _byteRangeAttribute(HlsByteRange range) {
    final offset = range.offset;
    return offset == null ? '${range.length}' : '${range.length}@$offset';
  }

  static Uint8List _buildMediaPlaylist(
    HlsPlaylist playlist,
    String Function(Uri uri) localUrl,
    int maxPlaylistBytes,
  ) {
    final buffer = StringBuffer('#EXTM3U\n');
    if (playlist.version != null) {
      buffer.write('#EXT-X-VERSION:${playlist.version}\n');
    }
    buffer.write('#EXT-X-TARGETDURATION:${playlist.targetDuration}\n');
    if (playlist.mediaSequence > 0) {
      buffer.write('#EXT-X-MEDIA-SEQUENCE:${playlist.mediaSequence}\n');
    }
    buffer.write('#EXT-X-PLAYLIST-TYPE:VOD\n');
    String? lastInitKey;
    String? lastKeyTag;
    for (final segment in playlist.segments) {
      if (segment.discontinuity) buffer.write('#EXT-X-DISCONTINUITY\n');
      final key = segment.key;
      if (key == null || key.method == HlsKeyMethod.none) {
        if (lastKeyTag != null) {
          buffer.write('#EXT-X-KEY:METHOD=NONE\n');
          lastKeyTag = null;
        }
      } else if (key.method == HlsKeyMethod.aes128 && key.uri != null) {
        final keyTag = '${key.uri}|${key.iv ?? ''}';
        if (keyTag != lastKeyTag) {
          buffer.write(
            '#EXT-X-KEY:METHOD=AES-128,URI="${localUrl(key.uri!)}"',
          );
          if (key.iv != null) buffer.write(',IV=0x${key.iv}');
          buffer.write('\n');
          lastKeyTag = keyTag;
        }
      }
      final init = segment.initSection;
      if (init != null) {
        final initKey =
            '${init.uri}|${init.byteRange?.length}|${init.byteRange?.offset}';
        if (initKey != lastInitKey) {
          buffer.write('#EXT-X-MAP:URI="${localUrl(init.uri)}"');
          if (init.byteRange != null) {
            buffer.write(
              ',BYTERANGE="${_byteRangeAttribute(init.byteRange!)}"',
            );
          }
          buffer.write('\n');
          lastInitKey = initKey;
        }
      }
      final range = segment.byteRange;
      if (range != null) {
        buffer.write('#EXT-X-BYTERANGE:${_byteRangeAttribute(range)}\n');
      }
      buffer.write('#EXTINF:${segment.durationSeconds},\n');
      buffer.write('${localUrl(segment.uri)}\n');
    }
    buffer.write('#EXT-X-ENDLIST\n');
    final bytes = Uint8List.fromList(utf8.encode(buffer.toString()));
    if (bytes.length > maxPlaylistBytes) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.manifestTooLarge,
      );
    }
    return bytes;
  }

  static String _quotedAttribute(String value) =>
      value.replaceAll('"', "'");

  static Uint8List _buildMasterPlaylist(
    HlsPlaylist master,
    HlsVariant variant,
    String mediaUrl,
    String Function(Uri uri) localUrl,
    int maxPlaylistBytes,
  ) {
    final buffer = StringBuffer('#EXTM3U\n');
    if (master.version != null) {
      buffer.write('#EXT-X-VERSION:${master.version}\n');
    }
    for (final rendition in master.renditions) {
      final type = switch (rendition.type) {
        HlsRenditionType.audio => 'AUDIO',
        HlsRenditionType.video => 'VIDEO',
        HlsRenditionType.subtitles => 'SUBTITLES',
        HlsRenditionType.closedCaptions => 'CLOSED-CAPTIONS',
      };
      buffer.write(
        '#EXT-X-MEDIA:TYPE=$type,'
        'GROUP-ID="${_quotedAttribute(rendition.groupId)}",'
        'NAME="${_quotedAttribute(rendition.name)}"',
      );
      final language = rendition.language;
      if (language != null && language.isNotEmpty) {
        buffer.write(',LANGUAGE="${_quotedAttribute(language)}"');
      }
      buffer.write(',DEFAULT=${rendition.isDefault ? 'YES' : 'NO'}');
      buffer.write(',AUTOSELECT=${rendition.autoselect ? 'YES' : 'NO'}');
      if (rendition.forced) buffer.write(',FORCED=YES');
      final uri = rendition.uri;
      if (uri != null) {
        buffer.write(',URI="${localUrl(uri)}"');
      }
      buffer.write('\n');
    }
    buffer.write('#EXT-X-STREAM-INF:BANDWIDTH=${variant.bandwidth}');
    final audioGroup = variant.audioGroup;
    if (audioGroup != null && audioGroup.isNotEmpty) {
      buffer.write(',AUDIO="${_quotedAttribute(audioGroup)}"');
    }
    final subtitleGroup = variant.subtitleGroup;
    if (subtitleGroup != null && subtitleGroup.isNotEmpty) {
      buffer.write(',SUBTITLES="${_quotedAttribute(subtitleGroup)}"');
    }
    buffer.write('\n$mediaUrl\n');
    final bytes = Uint8List.fromList(utf8.encode(buffer.toString()));
    if (bytes.length > maxPlaylistBytes) {
      throw const StreamMediaLeaseException(
        StreamMediaLeaseError.manifestTooLarge,
      );
    }
    return bytes;
  }

  Future<void> _handle(HttpRequest request) async {
    final token = StreamRequestCancellation();
    _activeCancels.add(token);
    var gateHeld = false;
    bool responseStarted = false;
    try {
      if (_released) {
        throw const _LeaseHttpFailure(503);
      }
      final method = request.method.toUpperCase();
      final host = request.headers.value(HttpHeaders.hostHeader);
      final origin = request.headers.value('origin');
      if (host != _expectedHost ||
          (origin != null && origin != _expectedOrigin)) {
        throw const _LeaseHttpFailure(403);
      }
      if (method != 'GET' && method != 'HEAD') {
        await _sendError(request, 405, allow: 'GET, HEAD');
        responseStarted = true;
        return;
      }
      if (request.uri.hasQuery ||
          request.uri.hasFragment ||
          request.uri.userInfo.isNotEmpty ||
          request.uri.pathSegments.length != 2 ||
          request.uri.pathSegments.any(
            (segment) => segment.isEmpty || segment == '.' || segment == '..',
          ) ||
          request.uri.path.contains('%') ||
          request.uri.path.contains('\\')) {
        throw const _LeaseHttpFailure(400);
      }
      final resource = _resources[request.uri.path];
      if (resource == null) {
        throw const _LeaseHttpFailure(404);
      }
      final acquired = await _gate.acquire(_timeout);
      if (acquired) gateHeld = true;
      if (!acquired || _released || token.isCancelled) {
        throw _LeaseHttpFailure(_released ? 503 : 504);
      }
      unawaited(
        request.response.done.then<void>(
          (_) {},
          onError: (Object _) => token.cancel(),
        ),
      );

      final _FetchedResource payload;
      if (resource.manifestBytes != null) {
        payload = _FetchedResource(
          resource.manifestBytes!,
          resource.contentType ?? _hlsContentType,
        );
      } else {
        payload = await _fetchResource(resource, request.uri.path, token);
      }
      if (_released || token.isCancelled) {
        throw const _LeaseHttpFailure(503);
      }
      final length = payload.bytes.length;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final slice = _resolveRange(rangeHeader, length);
      if (slice.invalid) {
        request.response.statusCode = 416;
        request.response.headers.set('accept-ranges', 'bytes');
        request.response.headers.set('content-range', 'bytes */$length');
        request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        request.response.headers.contentLength = 0;
        await request.response.close();
        responseStarted = true;
        return;
      }
      final hasRange = rangeHeader != null && rangeHeader.trim().isNotEmpty;
      final start = slice.start;
      final end = slice.end;
      final body = (length == 0 || end < start)
          ? Uint8List(0)
          : Uint8List.sublistView(payload.bytes, start, end + 1);
      responseStarted = true;
      request.response.statusCode = hasRange ? 206 : 200;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        payload.contentType,
      );
      request.response.headers.set('accept-ranges', 'bytes');
      request.response.headers.set('x-content-type-options', 'nosniff');
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      request.response.headers.contentLength = body.length;
      if (hasRange) {
        request.response.headers.set(
          'content-range',
          'bytes $start-$end/$length',
        );
      }
      if (method != 'HEAD' && body.isNotEmpty) {
        request.response.add(body);
      }
      await request.response.close();
    } on _LeaseHttpFailure catch (failure) {
      if (!responseStarted) {
        await _sendError(request, failure.statusCode);
      }
    } catch (_) {
      if (!responseStarted) {
        await _sendError(request, 502);
      }
    } finally {
      if (gateHeld) _gate.release();
      _activeCancels.remove(token);
    }
  }

  Future<void> _prefetchInitialResources(List<String> paths) async {
    if (_released || _prefetchCancel.isCancelled || paths.isEmpty) return;
    var nextIndex = 0;
    final workerCount = min(2, paths.length);
    Future<void> worker() async {
      while (!_released && !_prefetchCancel.isCancelled) {
        if (nextIndex >= paths.length) return;
        final path = paths[nextIndex++];
        final resource = _resources[path];
        if (resource == null || resource.manifestBytes != null) continue;
        if (_cache.get(path) != null) continue;
        var gateHeld = false;
        try {
          final acquired = await _gate.acquire(_timeout);
          if (acquired) gateHeld = true;
          if (!acquired || _released || _prefetchCancel.isCancelled) return;
          await _fetchResource(resource, path, _prefetchCancel);
        } catch (_) {
          // Silent fail-open: never surface unhandled errors from prefetch.
        } finally {
          if (gateHeld) _gate.release();
        }
      }
    }

    try {
      await Future.wait<void>(
        List<Future<void>>.generate(workerCount, (_) => worker()),
      );
    } catch (_) {}
  }

  Future<_FetchedResource> _awaitInFlight(
    Future<_FetchedResource> inFlight,
    StreamRequestCancellation token,
  ) {
    if (_released || token.isCancelled) {
      return Future<_FetchedResource>.error(const _LeaseHttpFailure(503));
    }
    final completer = Completer<_FetchedResource>();
    final timer = Timer(_timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(const _LeaseHttpFailure(504));
      }
    });
    unawaited(
      token.whenCancelled.then((_) {
        if (!completer.isCompleted) {
          timer.cancel();
          completer.completeError(const _LeaseHttpFailure(503));
        }
      }),
    );
    inFlight.then(
      (value) {
        if (!completer.isCompleted) {
          timer.cancel();
          if (_released || token.isCancelled) {
            completer.completeError(const _LeaseHttpFailure(503));
          } else {
            completer.complete(value);
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          timer.cancel();
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }

  Future<_FetchedResource> _fetchResource(
    _LeaseResource resource,
    String cacheKey,
    StreamRequestCancellation token,
  ) {
    final cached = _cache.get(cacheKey);
    if (cached != null) {
      return Future<_FetchedResource>.value(
        _FetchedResource(
          cached,
          resource.contentType ?? 'application/octet-stream',
        ),
      );
    }
    final existing = _inFlight[cacheKey];
    if (existing != null) {
      return _awaitInFlight(existing, token);
    }
    final upstream = resource.upstream;
    if (upstream == null) {
      return Future<_FetchedResource>.error(const _LeaseHttpFailure(502));
    }
    final sharedToken = StreamRequestCancellation();
    _activeCancels.add(sharedToken);
    late final Future<_FetchedResource> future;
    future = _fetchResourceUpstream(
      resource,
      cacheKey,
      upstream,
      sharedToken,
    ).whenComplete(() {
      if (identical(_inFlight[cacheKey], future)) {
        _inFlight.remove(cacheKey);
      }
      _activeCancels.remove(sharedToken);
    });
    _inFlight[cacheKey] = future;
    unawaited(future.then<void>((_) {}, onError: (Object _) {}));
    return _awaitInFlight(future, token);
  }

  Future<_FetchedResource> _fetchResourceUpstream(
    _LeaseResource resource,
    String cacheKey,
    Uri upstream,
    StreamRequestCancellation sharedToken,
  ) async {
    StreamFetchResult result;
    try {
      final resourceHeaders = headersForResource(
        _headers,
        mediaOrigin: _mediaOrigin,
        resourceUri: upstream,
      );
      final resultFuture = _resourceFetcher != null
          ? _resourceFetcher(
              upstream,
              headers: resourceHeaders,
              maxBytes: _maxResourceBytes,
              cancellation: sharedToken,
            )
          : _transport!.get(
              upstream,
              headers: resourceHeaders,
              maxBytes: _maxResourceBytes,
              cancellation: sharedToken,
            );
      result = await resultFuture.timeout(
        _timeout,
        onTimeout: () {
          sharedToken.cancel();
          return const StreamFetchResult.failure(StreamFetchStatus.timeout);
        },
      );
    } catch (_) {
      if (_released || sharedToken.isCancelled) {
        throw const _LeaseHttpFailure(503);
      }
      throw const _LeaseHttpFailure(502);
    }
    if (_released || sharedToken.isCancelled) {
      throw const _LeaseHttpFailure(503);
    }
    if (!result.ok || result.response == null) {
      switch (result.status) {
        case StreamFetchStatus.timeout:
          throw const _LeaseHttpFailure(504);
        case StreamFetchStatus.cancelled:
        case StreamFetchStatus.closed:
          throw const _LeaseHttpFailure(503);
        case StreamFetchStatus.responseTooLarge:
          throw const _LeaseHttpFailure(502);
        default:
          throw const _LeaseHttpFailure(502);
      }
    }
    final response = result.response!;
    if (response.bodyBytes.length > _maxResourceBytes) {
      throw const _LeaseHttpFailure(502);
    }
    var bytes = response.bodyBytes;
    var contentType = _sanitizeResourceContentType(
      response.headers['content-type'],
    );
    if (contentType == null) {
      throw const _LeaseHttpFailure(502);
    }
    if (contentType.startsWith('image/')) {
      final unwrapped = _unwrapTransportStream(bytes);
      if (unwrapped != null) {
        bytes = unwrapped;
        contentType = 'video/mp2t';
      }
    }
    resource.contentType = contentType;
    _cache.put(cacheKey, bytes, pinned: resource.pinned);
    return _FetchedResource(bytes, contentType);
  }

  static Uint8List? _unwrapTransportStream(Uint8List bytes) {
    if (bytes.length <= 376) return null;
    final limit = min(4096, bytes.length - 376);
    for (var offset = 1; offset < limit; offset++) {
      if (bytes[offset] == 0x47 &&
          bytes[offset + 188] == 0x47 &&
          bytes[offset + 376] == 0x47) {
        return Uint8List.sublistView(bytes, offset);
      }
    }
    return null;
  }

  static String? _sanitizeResourceContentType(String? raw) {
    if (raw == null) return 'application/octet-stream';
    final value = raw.split(';').first.trim().toLowerCase();
    if (value.isEmpty) return 'application/octet-stream';
    if (value == 'text/html' || value == 'application/xhtml+xml') {
      return null;
    }
    return value;
  }

  static _RangeSlice _resolveRange(String? header, int length) {
    if (header == null || header.trim().isEmpty) {
      return _RangeSlice.ok(0, length - 1);
    }
    final match = RegExp(
      r'^bytes=(\d*)-(\d*)$',
    ).firstMatch(header.trim());
    if (match == null || length <= 0) return const _RangeSlice.invalid();
    final startRaw = match.group(1)!;
    final endRaw = match.group(2)!;
    if (startRaw.isEmpty && endRaw.isEmpty) {
      return const _RangeSlice.invalid();
    }
    if (startRaw.isEmpty) {
      final suffix = int.tryParse(endRaw);
      if (suffix == null || suffix <= 0) {
        return const _RangeSlice.invalid();
      }
      final start = suffix >= length ? 0 : length - suffix;
      return _RangeSlice.ok(start, length - 1);
    }
    final start = int.tryParse(startRaw);
    if (start == null || start < 0 || start >= length) {
      return const _RangeSlice.invalid();
    }
    if (endRaw.isEmpty) return _RangeSlice.ok(start, length - 1);
    final requestedEnd = int.tryParse(endRaw);
    if (requestedEnd == null || requestedEnd < start) {
      return const _RangeSlice.invalid();
    }
    final end = requestedEnd >= length ? length - 1 : requestedEnd;
    return _RangeSlice.ok(start, end);
  }

  Future<void> _sendError(
    HttpRequest request,
    int statusCode, {
    String? allow,
  }) async {
    try {
      final body = utf8.encode(statusCode == 405 ? 'Method Not Allowed' : '');
      request.response.statusCode = statusCode;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'text/plain; charset=utf-8',
      );
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (allow != null) request.response.headers.set('allow', allow);
      request.response.headers.contentLength = body.length;
      if (request.method.toUpperCase() != 'HEAD' && body.isNotEmpty) {
        request.response.add(body);
      }
      await request.response.close();
    } catch (_) {}
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    _prefetchCancel.cancel();
    final pending = _activeCancels.toList();
    _activeCancels.clear();
    for (final cancellation in pending) {
      cancellation.cancel();
    }
    _inFlight.clear();
    _gate.close();
    _cache.clear();
    try {
      await _server.close(force: true);
    } catch (_) {}
    _resources.clear();
  }
}
