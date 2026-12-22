import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stream_cdn_header_policy_cache.dart';
import 'stream_transport.dart';
part 'stream_transport/lease_server.dart';

/// Restricted fetch callback shape that mirrors [StreamTransport.get].
/// Callers may wrap it for tests or policy; it never receives local request data.
typedef StreamLeaseResourceFetcher = Future<StreamFetchResult> Function(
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
      range = null,
      stripped = false,
      pinned = false,
      contentType = _hlsContentType;

  final StreamByteRange? range;
  final bool stripped;
  _LeaseResource.bytes(this.upstream, {this.range, this.pinned = false, required this.stripped})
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
  _LeaseByteLruCache(this.maxBytes, this.resources);
  final Map<String, _LeaseResource> resources;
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
    // Unwrapped transport streams already carry video/mp2t here.
    final type = resources[key]?.contentType ?? '';
    if (type.startsWith('image/')) return;
    if (type.startsWith('text/') && type != 'text/vtt') return;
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
    this.headerCacheHit,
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

  final bool headerCacheHit;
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
  final StreamCdnTransport? _transport;
  final Set<StreamRequestCancellation> _activeCancels =
      <StreamRequestCancellation>{};
  final Map<String, Future<_FetchedResource>> _inFlight =
      <String, Future<_FetchedResource>>{};
  final StreamRequestCancellation _prefetchCancel = StreamRequestCancellation();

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
    final publicCdn = transport.hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly;
    var effectiveHeaders = _withDefaultMediaHeaders(
      publicCdn ? _safeMediaHeaders(headers) : _sanitizeCookieHeaders(headers),
    );
    HlsVodLoadResult loaded;
    final sessionOrigin = transport.ruleRoute?.rule.baseUri?.origin;
    final restricted = <Uri>{};
    bool crossOrigin(Uri uri) => sessionOrigin != null && uri.origin != sessionOrigin;
    bool strip(Uri uri) => crossOrigin(uri) || restricted.contains(uri);
    var headerCacheHit = StreamCdnHeaderPolicyCache.shared.lookup(sourceUri) != null;
    // Playback accepts two nested masters. Respect stricter caller limits.
    final hlsLoader =
        loader ??
        HlsVodLoader(transport, limits: const HlsPlaylistLimits(maxDepth: 3));
    // Record only edges from a crossed master, including A-B-A redirects.
    // The loader may try a sibling variant after a failed branch.
    void inherit(Uri uri, Uint8List bytes) {
      restricted.add(uri);
      if (!latin1.decode(bytes).contains('#EXT-X-STREAM-INF')) return;
      try {
        final parent = HlsPlaylistParser.parse(utf8.decode(bytes), baseUri: uri,
            allowedHosts: transport.allowedHosts, allowPublicHttps: publicCdn,
            limits: hlsLoader.limits);
        restricted.addAll(parent.variants.map((v) => v.uri));
        restricted.addAll(parent.renditions.map((r) => r.uri).whereType<Uri>());
      } on FormatException {
        // The loader reports invalid manifests.
      }
    }

    Future<HlsVodLoadResult> load(Uri uri, Map<String, String> headers, [int? index]) =>
        StreamTransport.withMediaScope(
          () => hlsLoader.load(uri, headers: headers, variantIndex: index, cancellation: cancellation),
          stripped: strip, onStrippedManifest: inherit,
        );
    try {
      Future<HlsVodLoadResult> loadWith(Map<String, String> loadHeaders) =>
          load(sourceUri, loadHeaders, variantIndex);
      final result = await StreamCdnHeaderPolicyCache.shared.negotiate(
        sourceUri, effectiveHeaders, loadWith,
        (e) {
          headerCacheHit = false;
          return e is HlsFetchException && e.statusCode == 403 && cancellation?.isCancelled != true;
        },
      );
      loaded = result.value;
      effectiveHeaders = result.headers;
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
        throw const StreamMediaLeaseException(StreamMediaLeaseError.cancelled);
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
        throw const StreamMediaLeaseException(StreamMediaLeaseError.cancelled);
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
        final result = await load(
          uri,
          headersForResource(
            effectiveHeaders,
            mediaOrigin: sourceUri.origin,
            resourceUri: uri,
          ),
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
        try {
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
        } on StreamMediaLeaseException catch (error) {
          if (rendition.type != HlsRenditionType.subtitles ||
              error.error == StreamMediaLeaseError.cancelled) {
            rethrow;
          }
        }
      }
    }

    final usedTokens = <String>{};
    final random = Random.secure();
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
      String pathOf(String token) => '/$sessionToken/$token';
      final resources = <String, _LeaseResource>{};
      final tokens = <(Uri, int?, int?, bool), String>{};
      final mediaStripped = strip(loaded.playlistUri);
      String localUrlForUpstream(
        Uri uri, [
        HlsByteRange? range,
        bool pinned = false,
        bool inherited = false,
      ]) {
        final stripped = inherited || crossOrigin(uri);
        final offset = range == null ? null : range.offset ?? 0;
        final key = (uri, offset, range?.length, stripped);
        final existing = tokens[key];
        if (existing != null) return localUrl(existing);
        if (tokens.length >= maxResources) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.tooManyResources,
          );
        }
        if (range != null &&
            (range.length > maxResourceBytes ||
                offset! + range.length <= offset)) {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.sourceRejected,
          );
        }
        final token = _opaqueToken(random, 18, usedTokens);
        tokens[key] = token;
        resources[pathOf(token)] = _LeaseResource.bytes(
          uri,
          pinned: pinned,
          stripped: stripped,
          range: range == null
              ? null
              : StreamByteRange(start: offset!, end: offset + range.length - 1),
        );
        return localUrl(token);
      }

      final mediaBytes = _buildMediaPlaylist(
        playlist,
        (uri, [range, pinned = false]) => localUrlForUpstream(uri, range, pinned, mediaStripped),
        maxPlaylistBytes,
      );
      resources[pathOf(mediaToken)] = _LeaseResource.manifest(
        _ResourceKind.mediaPlaylist,
        mediaBytes,
      );

      for (final entry in renditionPlaylists.entries) {
        final token = Uri.parse(localUrlForUpstream(Uri.parse(entry.key)))
            .pathSegments
            .last;
        final renditionBytes = _buildMediaPlaylist(
          entry.value,
          (uri, [range, pinned = false]) =>
              localUrlForUpstream(uri, range, pinned, strip(entry.value.baseUri)),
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
          renditionPlaylists.keys.toSet(),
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
      void addPrefetchUri(Uri? uri, [HlsByteRange? range]) {
        if (uri == null) return;
        final token =
            tokens[(
              uri,
              range == null ? null : range.offset ?? 0,
              range?.length,
              mediaStripped || crossOrigin(uri),
            )];
        if (token == null) return;
        final path = pathOf(token);
        if (resources.containsKey(path)) initialPrefetchSet.add(path);
      }

      // Queue everything required for segment zero before speculative
      // resources of the next segment. Serving never awaits this worker.
      for (final segment in playlist.segments.take(2)) {
        final key = segment.key;
        if (key != null && key.method == HlsKeyMethod.aes128) {
          addPrefetchUri(key.uri);
        }
        addPrefetchUri(segment.initSection?.uri, segment.initSection?.byteRange);
        addPrefetchUri(segment.uri, segment.byteRange);
      }

      final manifestUri = Uri.parse('http://127.0.0.1:$port${pathOf(masterToken ?? mediaToken)}');
      final lease = StreamMediaLease._(
        server,
        port,
        manifestUri,
        headerCacheHit,
        resources,
        effectiveHeaders,
        sourceUri.origin,
        timeout,
        maxResourceBytes,
        _LeaseByteLruCache(maxCacheBytes, resources),
        _ConcurrencyGate(maxConcurrentRequests),
        resourceFetcher == null
            ? null
            : (uri, {headers, maxBytes, cancellation}) => StreamCdnTransport.fetch(
                uri,
                headers!,
                cancellation!,
                (h) => resourceFetcher(
                  uri,
                  headers: h,
                  maxBytes: maxBytes,
                  cancellation: cancellation,
                ),
              ),
        StreamCdnTransport(transport),
      );
      server.listen((request) {
        unawaited(lease._handle(request));
      }, onError: (_) {});
      if (prefetchInitialSegments && maxConcurrentRequests > 1) {
        // The existing worker starts at most two fetches. Always reserve
        // capacity for local playlist reads and foreground segments.
        final paths = maxConcurrentRequests == 2 ? initialPrefetchSet.take(1) : initialPrefetchSet;
        unawaited(lease._prefetchInitialResources(paths.toList(growable: false)));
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
    return scopedHlsHeaders(headers, mediaOrigin, resourceUri);
  }

  static Map<String, String> _withDefaultMediaHeaders(
    Map<String, String> headers,
  ) {
    final result = Map<String, String>.from(headers);
    bool has(String name) =>
        result.keys.any((key) => key.trim().toLowerCase() == name);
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
        if (_isSafeCookieValue(value)) {
          cleaned['Cookie'] = value;
        }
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

  static String _opaqueToken(Random random, int byteCount, Set<String> used) {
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

  static Uint8List _buildMediaPlaylist(
    HlsPlaylist playlist,
    String Function(Uri uri, [HlsByteRange? range, bool pinned]) localUrl,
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
            '#EXT-X-KEY:METHOD=AES-128,URI="${localUrl(key.uri!, null, true)}"',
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
          buffer.write(
            '#EXT-X-MAP:URI="${localUrl(init.uri, init.byteRange, true)}"',
          );
          buffer.writeln();
          lastInitKey = initKey;
        }
      }
      buffer.write('#EXTINF:${segment.durationSeconds},\n');
      buffer.write('${localUrl(segment.uri, segment.byteRange)}\n');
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

  static String _quotedAttribute(String value) => value.replaceAll('"', "'");

  static Uint8List _buildMasterPlaylist(
    HlsPlaylist master,
    HlsVariant variant,
    Set<String> available,
    String mediaUrl,
    String Function(Uri uri) localUrl,
    int maxPlaylistBytes,
  ) {
    final buffer = StringBuffer('#EXTM3U\n');
    if (master.version != null) {
      buffer.write('#EXT-X-VERSION:${master.version}\n');
    }
    final supported = master.renditions.where(
      (item) => item.uri == null || available.contains(item.uri.toString()),
    );
    for (final rendition in supported) {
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
    if (subtitleGroup != null &&
        subtitleGroup.isNotEmpty &&
        supported.any(
          (item) =>
              item.type == HlsRenditionType.subtitles &&
              item.groupId == subtitleGroup,
        )) {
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
