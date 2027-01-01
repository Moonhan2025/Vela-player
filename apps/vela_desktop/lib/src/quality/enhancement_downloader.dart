import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'download_cancel_token.dart';
import 'download_routes.dart';
import 'windows_proxy_resolver.dart';
import 'vela_http_client_factory.dart';

export 'download_cancel_token.dart';

export 'package:vela_core/vela_core.dart' show DownloadHitSource;

/// Progress callback emitted by [EnhancementDownloader].
typedef ComponentDownloadProgressCallback = void Function({
  required int receivedBytes,
  required int totalBytes,
  required int speedBytesPerSec,
  required bool resumed,
});

/// Resumable HTTP downloader for official AnimeJaNai components.
///
/// Features:
/// - Cache files `<componentId>-<sha8>.7z.part` / `.7z` + `.meta.json`
/// - Manual redirect following (`followRedirects = false`, up to 8 hops) that
///   re-attaches `Range: bytes=<offset>-` and strips cross-host auth headers
/// - `Range` resume with `ETag` / `Content-Range` consistency checks and clean
///   fallback to offset 0 on `200`, `416`, or `ETag` mismatch
/// - 15s connect timeout, 30s read-idle timeout, up to 3 exponential-backoff
///   retries on transient network/5xx errors (one retry per mirror)
/// - Streaming SHA-256 verification via `package:crypto`
class EnhancementDownloader {
  EnhancementDownloader({
    required this._cacheDir,
    this._httpClientFactory,
    this.mirrorTimeout = const Duration(seconds: 15),
    this.connectTimeout = const Duration(seconds: 15),
    this.readIdleTimeout = const Duration(seconds: 30),
    this.maxRedirects = 8,
    this.maxRetries = 3,
    this.retryBaseDelay = const Duration(milliseconds: 500),
    this.progressInterval = const Duration(milliseconds: 100),
    this.progressMinBytes = 256 * 1024,
    this.rateWindowMs = 2000,
  });

  String _cacheDir;
  String get cacheDir => _cacheDir;

  /// Updates the cache directory when the managed runtime root moves.
  void updateCacheDir(String nextCacheDir) {
    final trimmed = nextCacheDir.trim();
    if (trimmed.isNotEmpty) {
      _cacheDir = trimmed;
    }
  }

  final HttpClient Function()? _httpClientFactory;

  /// Per mirror connection and response header budget, independent of body idle.
  final Duration mirrorTimeout;
  final Duration connectTimeout;
  final Duration readIdleTimeout;
  final int maxRedirects;
  final int maxRetries;
  final Duration retryBaseDelay;
  final Duration progressInterval;
  final int progressMinBytes;
  final int rateWindowMs;

  static const Set<int> _redirectCodes = <int>{301, 302, 303, 307, 308};

  String archiveFileName(EnhancementComponent component) {
    final sha = (component.sha256 ?? '').trim().toLowerCase();
    final sha8 = sha.length >= 8 ? sha.substring(0, 8) : 'nosha256';
    return '${component.id}-$sha8.7z';
  }

  String finalArchivePath(EnhancementComponent component) =>
      p.join(cacheDir, archiveFileName(component));

  String partArchivePath(EnhancementComponent component) =>
      p.join(cacheDir, '${archiveFileName(component)}.part');

  String metaPath(EnhancementComponent component) =>
      p.join(cacheDir, '${archiveFileName(component)}.meta.json');

  /// Returns the cached intact `.part` byte length (for disk space pre-flight).
  Future<int> existingCachedBytes(EnhancementComponent component) async {
    final expectedSize = component.sizeBytes;
    if (expectedSize == null || expectedSize <= 0) {
      return 0;
    }
    final finalFile = File(finalArchivePath(component));
    try {
      if (await finalFile.exists()) {
        final len = await finalFile.length();
        if (len == expectedSize) {
          return len;
        }
      }
    } catch (_) {}

    final partFile = File(partArchivePath(component));
    try {
      if (await partFile.exists()) {
        final len = await partFile.length();
        if (len > 0 && len <= expectedSize) {
          return len;
        }
      }
    } catch (_) {}
    return 0;
  }

  /// Downloads and verifies [component], returning the verified `.7z` path.
  Future<String> downloadComponent(
    EnhancementComponent component, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    List<Uri> candidateUris = const [],
    void Function(DownloadHitSource)? onSourceResolved,
    void Function()? onVerifying,
  }) async {
    final uri = Uri.tryParse(component.downloadUrl.trim());
    final expectedSize = component.sizeBytes;
    final expectedSha = component.sha256;
    if (!component.isVerified ||
        !component.hasDownloadUrl ||
        uri == null ||
        expectedSize == null ||
        expectedSha == null) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.manifestIncomplete,
        '组件 ${component.id} 清单信息不完整，无法下载或校验',
      );
    }
    return downloadFile(
      uri: uri,
      fileName: archiveFileName(component),
      sizeBytes: expectedSize,
      sha256Hex: expectedSha,
      proxy: proxy,
      cancelToken: cancelToken,
      onProgress: onProgress,
      candidateUris: candidateUris,
      onSourceResolved: onSourceResolved,
      onVerifying: onVerifying,
    );
  }

  /// Same resumable, verified transfer for a caller-owned cache and file name.
  Future<String> downloadFile({
    required Uri uri,
    required String fileName,
    required int sizeBytes,
    required String sha256Hex,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    List<Uri> candidateUris = const [],
    void Function(DownloadHitSource)? onSourceResolved,
    void Function()? onVerifying,
  }) async {
    _validateProxy(proxy);
    final expectedSize = sizeBytes;
    final expectedSha = sha256Hex.trim().toLowerCase();
    if ((uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        p.basename(fileName) != fileName ||
        fileName == '.' ||
        fileName == '..' ||
        expectedSize <= 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedSha)) {
      throw const EnhancementInstallerException(
        EnhancementDownloadErrorCode.manifestIncomplete,
        '下载清单信息不完整，无法下载或校验',
      );
    }
    _checkCancelled(cancelToken);
    await Directory(cacheDir).create(recursive: true);

    final finalFile = File(p.join(cacheDir, fileName));
    final partFile = File('${finalFile.path}.part');
    final metadataFile = File('${finalFile.path}.meta.json');

    // Fast path: already downloaded and verified in cache.
    if (await finalFile.exists()) {
      final existingLen = await finalFile.length();
      if (existingLen == expectedSize) {
        onVerifying?.call();
        if (await _verifySha256(finalFile, expectedSha, cancelToken)) {
          onProgress(
            receivedBytes: expectedSize,
            totalBytes: expectedSize,
            speedBytesPerSec: 0,
            resumed: true,
          );
          _checkCancelled(cancelToken);
          onSourceResolved?.call(DownloadHitSource.cache);
          return finalFile.path;
        }
      }
      await _deleteIfExists(finalFile);
    }

    // Fast path: a complete `.part` already exists on disk.
    if (await partFile.exists()) {
      final partLen = await partFile.length();
      if (partLen > expectedSize) {
        await _deletePartAndMeta(partFile, metadataFile);
      } else if (partLen == expectedSize) {
        onVerifying?.call();
        if (await _verifySha256(partFile, expectedSha, cancelToken)) {
          await _deleteIfExists(metadataFile);
          await partFile.rename(finalFile.path);
          onProgress(
            receivedBytes: expectedSize,
            totalBytes: expectedSize,
            speedBytesPerSec: 0,
            resumed: true,
          );
          _checkCancelled(cancelToken);
          onSourceResolved?.call(DownloadHitSource.cache);
          return finalFile.path;
        }
        await _deletePartAndMeta(partFile, metadataFile);
      }
    }

    final prefs = cancelToken.routePreferences;
    final candidates = prefs != null
        ? DownloadMirrorRouter.buildCandidateUris(
            uri,
            prefs,
          ).where((u) => u == uri || candidateUris.contains(u)).toList()
        : <Uri>[
            for (final candidate in candidateUris.toSet())
              if (candidate != uri &&
                  candidate.host.isNotEmpty &&
                  candidate.userInfo.isEmpty &&
                  (candidate.scheme == 'https' ||
                      (candidate.scheme == 'http' &&
                          uri.scheme == 'http' &&
                          candidate.origin == uri.origin)))
                candidate,
            uri,
          ];
    final plan = DownloadRoutes(
      candidates,
      expectedSize,
      cancelToken,
      () => _createClient(proxy),
      _sourceId(uri, '$expectedSize:$expectedSha'),
    );
    final present = await partFile.exists();
    final saved = present ? (await _readMeta(metadataFile))?.sourceId : null;
    await plan.start(
      cold: !present,
      saved: candidates.indexWhere((item) => _sourceId(item) == saved),
    );
    while (true) {
      _checkCancelled(cancelToken);
      final candidate = plan.take();
      final mirror = candidate != uri;
      try {
        await _downloadCandidate(
          plan: plan,
          uri: candidate,
          mirror: mirror,
          partFile: partFile,
          metadataFile: metadataFile,
          expectedSize: expectedSize,
          expectedSha: expectedSha,
          proxy: proxy,
          cancelToken: cancelToken,
          onProgress: onProgress,
          onVerifying: onVerifying,
        );
      } on EnhancementInstallerException catch (error) {
        _checkCancelled(cancelToken);
        if (!plan.canFallback ||
            error.isPause ||
            error.errorCode == EnhancementDownloadErrorCode.cancelled ||
            error.errorCode == EnhancementDownloadErrorCode.proxyError) {
          rethrow;
        }
        plan.reason = DownloadRouteReason.fallback;
        continue;
      }
      _checkCancelled(cancelToken);
      if (plan.switching) continue;
      await _deleteIfExists(metadataFile);
      await partFile.rename(finalFile.path);
      _checkCancelled(cancelToken);
      onSourceResolved?.call(
        mirror ? DownloadHitSource.mirror : DownloadHitSource.officialDirect,
      );
      return finalFile.path;
    }
  }

  static String _sourceId(Uri uri, [String suffix = '']) =>
      sha256.convert(utf8.encode('$uri$suffix')).toString();

  Future<void> _downloadCandidate({
    required DownloadRoutes plan,
    required bool mirror,
    required Uri uri,
    required File partFile,
    required File metadataFile,
    required int expectedSize,
    required String expectedSha,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    void Function()? onVerifying,
  }) async {
    var attempt = 0;
    while (true) {
      _checkCancelled(cancelToken);
      try {
        await _transferWithRangeResets(
          plan: plan,
          initialUri: uri,
          mirror: mirror,
          partFile: partFile,
          metadataFile: metadataFile,
          expectedSize: expectedSize,
          proxy: proxy,
          cancelToken: cancelToken,
          onProgress: onProgress,
        );
        if (plan.switching) return;
        break;
      } on _RetryableTransferException catch (transient) {
        _checkCancelled(cancelToken);
        if (plan.switching) return;
        // Reopen the same candidate through the normal source/Range checks.
        // Bound retries so a dead mirror cannot consume the direct retry budget.
        if (attempt >= maxRetries || (mirror && attempt >= 1)) {
          throw EnhancementInstallerException(
            transient.errorCode,
            transient.message,
          );
        }
        final delay = retryBaseDelay * (1 << attempt);
        attempt++;
        await _cancellableDelay(delay, cancelToken);
      }
    }

    _checkCancelled(cancelToken);
    onVerifying?.call();

    final actualSize = await partFile.length();
    if (actualSize != expectedSize) {
      await _deletePartAndMeta(partFile, metadataFile);
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.sizeMismatch,
        '文件大小不匹配：期望 $expectedSize 字节，实际 $actualSize 字节',
      );
    }

    final digestOk = await _verifySha256(partFile, expectedSha, cancelToken);
    if (!digestOk) {
      await _deletePartAndMeta(partFile, metadataFile);
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.digestMismatch,
        'SHA-256 校验失败，已清理损坏的缓存文件',
      );
    }
  }

  Future<void> _transferWithRangeResets({
    required DownloadRoutes plan,
    required Uri initialUri,
    bool mirror = false,
    required File partFile,
    required File metadataFile,
    required int expectedSize,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
  }) async {
    var rangeResetCount = 0;
    while (true) {
      final present = await partFile.exists();
      var offset = present ? await partFile.length() : 0;
      // A failed response may have opened the writer without sending a byte.
      if (present && offset == 0) {
        await _deletePartAndMeta(partFile, metadataFile);
      }
      final meta = offset > 0 ? await _readMeta(metadataFile) : null;
      final sourceId = _sourceId(initialUri);
      // Legacy cache entries are restricted to their original route.
      final crossing = meta?.sourceId == null
          ? mirror
          : meta!.sourceId != sourceId;
      if (offset > 0 &&
          (meta == null ||
              (meta.identity != null && meta.identity != plan.identity) ||
              (crossing && !meta.permits(plan.identity, offset)))) {
        await _deletePartAndMeta(partFile, metadataFile);
        offset = 0;
        plan.reason = DownloadRouteReason.restart;
      }
      _checkCancelled(cancelToken);
      plan.connecting(offset);
      _checkCancelled(cancelToken);
      final outcome = await _executeSingleTransfer(
        sourceId: sourceId,
        initialUri: initialUri,
        mirror: mirror,
        offset: offset,
        plan: plan,
        recorded: offset > 0 ? meta : null,
        partFile: partFile,
        metadataFile: metadataFile,
        expectedSize: expectedSize,
        proxy: proxy,
        cancelToken: cancelToken,
        onProgress: onProgress,
      );
      if (outcome == _TransferOutcome.completed) {
        return;
      }
      plan.reason = DownloadRouteReason.restart;
      rangeResetCount++;
      if (rangeResetCount > 2) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.rangeMismatch,
          '服务器断点续传响应异常，已停止重试',
        );
      }
      await _deletePartAndMeta(partFile, metadataFile);
    }
  }

  /// An untrusted mirror cannot vouch for its own payload. Only metadata
  /// obtained directly from GitHub may pin a digest. Older releases require
  /// confirmation against the official manifest before installation.
  Future<String> readChecksums(
    Uri uri, {
    required DownloadSourcePreferences sources,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required String asset,
    String? manifestDigest,
    String? packageDigest,
  }) async {
    final routes = DownloadMirrorRouter.buildCandidateUris(uri, sources);
    final clock = Stopwatch()..start();
    var needsConfirmation = false;
    for (final (index, route) in routes.indexed) {
      _checkCancelled(cancelToken);
      if (needsConfirmation && route != uri) continue;
      final remaining = connectTimeout - clock.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('Checksums');
      final token = DownloadCancelToken();
      cancelToken.addListener(token.cancel);
      try {
        final text =
            await readSmallText(
              route,
              proxy: proxy,
              cancelToken: token,
            ).timeout(
              remaining ~/ (routes.length - index),
              onTimeout: () {
                token.cancel();
                throw TimeoutException('Checksums');
              },
            );
        final digest = Sha256SumsParser.lookup(
          Sha256SumsParser.parse(text),
          asset,
        );
        if ((manifestDigest != null &&
                sha256.convert(utf8.encode(text)).toString() !=
                    manifestDigest) ||
            (packageDigest != null && digest != packageDigest)) {
          throw const EnhancementInstallerException(
            EnhancementDownloadErrorCode.digestMismatch,
            '校验清单与官方摘要不符',
          );
        }
        if (route == uri ||
            (digest != null &&
                (manifestDigest != null || packageDigest != null))) {
          return text;
        }
        needsConfirmation = digest != null;
      } on ProxyUnavailable {
        rethrow;
      } on Exception {
        _checkCancelled(cancelToken);
        if (route == uri) rethrow;
      } finally {
        cancelToken.removeListener(token.cancel);
      }
    }
    throw const FormatException();
  }

  /// A bounded metadata read shares the download client's proxy and redirects.
  Future<String> readSmallText(
    Uri uri, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    int maxBytes = 256 * 1024,
  }) async {
    _checkCancelled(cancelToken);
    final client = _createClient(proxy);
    void abort() => client.close(force: true);
    cancelToken.addListener(abort);
    try {
      final response = await _sendWithManualRedirects(
        client: client,
        initialUri: uri,
        offset: 0,
        cancelToken: cancelToken,
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(readIdleTimeout)) {
        _checkCancelled(cancelToken);
        if (chunk.length > maxBytes - bytes.length) {
          throw const FormatException('SHA256SUMS.txt 体积超过限制');
        }
        bytes.addAll(chunk);
      }
      return utf8.decode(bytes);
    } finally {
      cancelToken.removeListener(abort);
      abort();
    }
  }

  static void _validateProxy(ResolvedProxy proxy) {
    if (proxy.hasError) {
      throw EnhancementInstallerException(
        EnhancementDownloadErrorCode.proxyError,
        proxy.validationError ?? '代理配置无效',
      );
    }
  }

  HttpClient _createClient(ResolvedProxy proxy) {
    _validateProxy(proxy);
    return VelaHttpClientFactory.open(
      proxy,
      timeout: connectTimeout,
      backend: _httpClientFactory,
    );
  }

  Future<_TransferOutcome> _executeSingleTransfer({
    required String sourceId,
    required Uri initialUri,
    bool mirror = false,
    required int offset,
    required DownloadRoutes plan,
    required _DownloadMeta? recorded,
    required File partFile,
    required File metadataFile,
    required int expectedSize,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
  }) async {
    final client = _createClient(proxy);
    if (mirror) client.connectionTimeout = mirrorTimeout;
    void abortClient() {
      try {
        client.close(force: true);
      } catch (_) {}
    }

    cancelToken.addListener(abortClient);

    try {
      final response = await _sendWithManualRedirects(
        client: client,
        initialUri: initialUri,
        mirror: mirror,
        offset: offset,
        cancelToken: cancelToken,
      );

      final status = response.statusCode;
      // This client is closed in finally. Do not wait for an error body
      // before retrying a transient failure or resetting a stale Range.
      if (status >= 500) {
        throw _RetryableTransferException(
          EnhancementDownloadErrorCode.networkError,
          '服务器错误 (HTTP $status)',
        );
      }
      if (mirror &&
          status != HttpStatus.ok &&
          status != HttpStatus.partialContent &&
          status != HttpStatus.requestedRangeNotSatisfiable) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.networkError,
          'HTTP $status',
        );
      }
      if (status == HttpStatus.requestedRangeNotSatisfiable) {
        if (offset == 0) {
          throw const EnhancementInstallerException(
            EnhancementDownloadErrorCode.rangeMismatch,
            '服务器返回 416 Range Not Satisfiable',
          );
        }
        return _TransferOutcome.restartFromZero;
      }

      if (status >= 400) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.networkError,
          '下载失败 (HTTP $status)',
        );
      }

      final tags = response.headers[HttpHeaders.etagHeader];
      final etag = tags?.length == 1 ? tags!.single.trim() : '';
      final partial = status == HttpStatus.partialContent;
      final start = partial ? offset : 0;
      final length = response.contentLength;
      final cross =
          offset > 0 &&
          recorded?.sourceId != null &&
          recorded?.sourceId != sourceId;
      if ((response.headers[HttpHeaders.contentEncodingHeader]?.join(',') ??
                  'identity') !=
              'identity' ||
          (partial &&
              (response.headers[HttpHeaders.contentRangeHeader]?.join(',') !=
                      'bytes $start-${expectedSize - 1}/$expectedSize' ||
                  (start > 0 &&
                      recorded!.etag.isNotEmpty &&
                      recorded.etag != etag) ||
                  (cross &&
                      (length != expectedSize - start ||
                          !await recorded!.matches(partFile, cancelToken))))) ||
          (length >= 0 && length != expectedSize - start) ||
          (!partial && status != HttpStatus.ok)) {
        return _TransferOutcome.restartFromZero;
      }
      _checkCancelled(cancelToken);
      if (!partial && offset > 0) {
        await _deletePartAndMeta(partFile, metadataFile);
        plan.reason = DownloadRouteReason.restart;
      }
      final meta = _DownloadMeta(
        sourceId: sourceId,
        identity: plan.identity,
        etag: etag,
      );
      await _writeMeta(metadataFile, meta);
      final received = await _streamResponseToPart(
        response: response,
        partFile: partFile,
        writeOffset: start,
        expectedSize: expectedSize,
        plan: plan,
        abort: abortClient,
        meta: meta,
        metadataFile: metadataFile,
        cancelToken: cancelToken,
        onProgress: onProgress,
      );
      if (plan.switching) return _TransferOutcome.completed;
      // A chunked response can end normally with an incomplete payload.
      // Keep that prefix for the same bounded mirror retry as a socket loss.
      if (mirror && received > 0 && received < expectedSize) {
        throw const _RetryableTransferException(
          EnhancementDownloadErrorCode.sizeMismatch,
          '镜像返回的文件不完整',
        );
      }
      return _TransferOutcome.completed;
    } on ProxyUnavailable {
      throw const EnhancementInstallerException(
        EnhancementDownloadErrorCode.proxyError,
        '无法连接代理，请检查网络设置',
      );
    } on TlsException {
      throw const _RetryableTransferException(
        EnhancementDownloadErrorCode.networkError,
        'TLS handshake failed',
      );
    } on FormatException {
      throw const _RetryableTransferException(
        EnhancementDownloadErrorCode.networkError,
        'Invalid HTTP response',
      );
    } on TimeoutException {
      throw const _RetryableTransferException(
        EnhancementDownloadErrorCode.timeout,
        '网络读取超时',
      );
    } on IOException catch (error) {
      if (error is FileSystemException) rethrow;
      _checkCancelled(cancelToken);
      throw const _RetryableTransferException(
        EnhancementDownloadErrorCode.networkError,
        'HTTP 传输异常',
      );
    } finally {
      plan.retire();
      cancelToken.removeListener(abortClient);
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  Future<HttpClientResponse> _sendWithManualRedirects({
    required HttpClient client,
    required Uri initialUri,
    bool mirror = false,
    required int offset,
    required DownloadCancelToken cancelToken,
  }) async {
    final timeout = mirror ? mirrorTimeout : connectTimeout;
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) throw TimeoutException('Headers');
      return left;
    }

    var currentUri = initialUri;
    final visited = <String>{};

    for (var hop = 0; hop <= maxRedirects; hop++) {
      _checkCancelled(cancelToken);
      final canonical = currentUri.toString();
      if (!visited.add(canonical)) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.networkError,
          '检测到 HTTP 重定向循环',
        );
      }

      final request = await client.getUrl(currentUri).timeout(remaining());
      _checkCancelled(cancelToken);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'VelaPlayer/0.9');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (offset > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      }

      final response = await request.close().timeout(
        remaining(),
        onTimeout: () {
          request.abort();
          throw TimeoutException("Headers");
        },
      );
      if (!_redirectCodes.contains(response.statusCode)) {
        return response;
      }

      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.listen(null).cancel();
      if (location == null || location.trim().isEmpty) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.networkError,
          '重定向响应 (${response.statusCode}) 缺少 Location 头',
        );
      }

      final nextUri = currentUri.resolve(location.trim());
      // Metadata stays on its source or GitHub's signed asset CDN. A
      // mirror cannot redirect to a different proxy, a LAN host or credentials.
      final githubCdn =
          DownloadMirrorRouter.isReleaseAsset(nextUri) &&
          nextUri.host != 'github.com' &&
          (mirror || DownloadMirrorRouter.isReleaseAsset(initialUri));
      if ((nextUri.scheme != 'https' && nextUri.scheme != 'http') ||
          nextUri.host.isEmpty ||
          nextUri.userInfo.isNotEmpty ||
          nextUri.hasFragment ||
          (nextUri.origin != initialUri.origin && !githubCdn) ||
          (!mirror &&
              initialUri.host == 'github.com' &&
              !githubCdn &&
              nextUri.path != initialUri.path)) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.networkError,
          '下载重定向不受信任',
        );
      }
      currentUri = nextUri;
    }

    throw EnhancementInstallerException(
      EnhancementDownloadErrorCode.networkError,
      'HTTP 重定向次数超过上限 ($maxRedirects)',
    );
  }

  Future<int> _streamResponseToPart({
    required HttpClientResponse response,
    required File partFile,
    required int writeOffset,
    required int expectedSize,
    required DownloadRoutes plan,
    required void Function() abort,
    required _DownloadMeta meta,
    required File metadataFile,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
  }) async {
    _checkCancelled(cancelToken);
    final resumed = writeOffset > 0;
    final raf = await partFile.open(
      mode: resumed ? FileMode.append : FileMode.write,
    );
    final stopwatch = Stopwatch()..start();
    final rateWindow = TransferRateWindow(windowMs: rateWindowMs);
    rateWindow.record(elapsedMs: 0, cumulativeBytes: 0);
    var received = writeOffset;
    var sessionBytes = 0;
    var bytesSinceEmit = 0;
    var lastEmitElapsedMs = 0;

    final iterator = StreamIterator<List<int>>(
      response.timeout(readIdleTimeout),
    );
    try {
      _checkCancelled(cancelToken);
      if (await raf.length() != writeOffset) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.rangeMismatch,
          '下载缓存已改变',
        );
      }
      plan.begin(writeOffset, abort);
      _checkCancelled(cancelToken);
      if (plan.switching) return received;
      onProgress(
        receivedBytes: received,
        totalBytes: expectedSize,
        speedBytesPerSec: 0,
        resumed: resumed,
      );
      while (!plan.switching) {
        _checkCancelled(cancelToken);
        final hasNext = await iterator.moveNext();
        _checkCancelled(cancelToken);
        if (!hasNext || plan.switching) break;
        final chunk = iterator.current;
        if (chunk.isEmpty) continue;
        if (received + chunk.length > expectedSize) {
          throw const EnhancementInstallerException(
            EnhancementDownloadErrorCode.sizeMismatch,
            'Download exceeds declared size',
          );
        }
        await raf.writeFrom(chunk);
        received += chunk.length;
        sessionBytes += chunk.length;
        bytesSinceEmit += chunk.length;

        _checkCancelled(cancelToken);
        if (plan.switching) break;
        final nowMs = stopwatch.elapsedMilliseconds;
        final speed = rateWindow.record(
          elapsedMs: nowMs,
          cumulativeBytes: sessionBytes,
        );
        final elapsedIntervalMs = nowMs - lastEmitElapsedMs;
        if (elapsedIntervalMs >= progressInterval.inMilliseconds ||
            bytesSinceEmit >= progressMinBytes) {
          onProgress(
            receivedBytes: received,
            totalBytes: expectedSize,
            speedBytesPerSec: speed,
            resumed: resumed,
          );
          bytesSinceEmit = 0;
          lastEmitElapsedMs = nowMs;
        }
        if (plan.observing && !cancelToken.isInterrupted) {
          stopwatch.stop();
          await plan.observe(received, abort);
          stopwatch.start();
        }
      }
      _checkCancelled(cancelToken);
      if (plan.switching) return received;
      plan.retire();
      await raf.flush();
      _checkCancelled(cancelToken);
      final totalMs = stopwatch.elapsedMilliseconds;
      final finalSpeed = rateWindow.record(
        elapsedMs: totalMs,
        cumulativeBytes: sessionBytes,
      );
      onProgress(
        receivedBytes: received,
        totalBytes: expectedSize,
        speedBytesPerSec: finalSpeed,
        resumed: resumed,
      );
      return received;
    } finally {
      plan.retire();
      try {
        await iterator.cancel();
      } finally {
        try {
          await raf.flush();
        } finally {
          await raf.close();
        }
      }
      if (plan.switching) plan.connecting(received);
      if ((plan.switching || cancelToken.isPaused) &&
          !cancelToken.isCancelled &&
          received > 0 &&
          received < expectedSize &&
          meta.strong) {
        if (await partFile.length() != received) {
          throw const FileSystemException('Partial changed before handoff');
        }
        final prefix = await sha256
            .bind(
              partFile.openRead().map((chunk) {
                if (cancelToken.isCancelled) _checkCancelled(cancelToken);
                return chunk;
              }),
            )
            .first;
        await _writeMeta(
          metadataFile,
          meta,
          offset: received,
          prefix: prefix.toString(),
        );
      }
    }
  }

  static Future<bool> _verifySha256(
    File file,
    String expectedLowerHex,
    DownloadCancelToken cancelToken,
  ) async {
    final digest = await sha256
        .bind(
          file.openRead().map((chunk) {
            _checkCancelled(cancelToken);
            return chunk;
          }),
        )
        .first;
    _checkCancelled(cancelToken);
    return digest.toString().toLowerCase() == expectedLowerHex;
  }

  static void _checkCancelled(DownloadCancelToken cancelToken) {
    if (!cancelToken.isInterrupted) return;
    final paused = cancelToken.isPaused && !cancelToken.isCancelled;
    throw EnhancementInstallerException(
      EnhancementDownloadErrorCode.cancelled,
      paused ? '下载已暂停' : '下载已取消',
      isPause: paused,
    );
  }

  Future<void> _cancellableDelay(
    Duration delay,
    DownloadCancelToken cancelToken,
  ) async {
    if (delay <= Duration.zero) return;
    final completer = Completer<void>();
    final timer = Timer(delay, () {
      if (!completer.isCompleted) completer.complete();
    });
    void onStop() {
      if (!completer.isCompleted) completer.complete();
    }

    cancelToken.addListener(onStop);
    try {
      await completer.future;
    } finally {
      timer.cancel();
      cancelToken.removeListener(onStop);
    }
    _checkCancelled(cancelToken);
  }

  static Future<_DownloadMeta?> _readMeta(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final id = decoded['sourceId'];
      final legacy =
          decoded.length == 2 &&
          decoded['etag'] is String &&
          decoded['lastModified'] is String;
      if (!legacy &&
          (id is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(id))) {
        return null;
      }
      return _DownloadMeta(
        sourceId: decoded['sourceId'] as String?,
        etag: '${decoded['etag'] ?? ''}'.trim(),
        identity: decoded['identity'] as String?,
        offset: decoded['offset'] as int?,
        prefix: decoded['prefix'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeMeta(
    File file,
    _DownloadMeta meta, {
    int? offset,
    String? prefix,
  }) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'sourceId': meta.sourceId,
        'etag': meta.etag,
        'identity': meta.identity,
        'offset': ?offset,
        'prefix': ?prefix,
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  static Future<void> _deletePartAndMeta(File partFile, File metaFile) async {
    await _deleteIfExists(partFile);
    await _deleteIfExists(metaFile);
  }

  static Future<void> _deleteIfExists(File file) async {
    if (await file.exists()) await file.delete();
  }
}

enum _TransferOutcome { completed, restartFromZero }

class _DownloadMeta {
  const _DownloadMeta({
    required this.etag,
    required this.sourceId,
    required this.identity,
    this.offset,
    this.prefix,
  });

  final String? sourceId, identity, prefix;
  final int? offset;
  final String etag;

  bool get strong => RegExp(r'^"[!#-~]+"$').hasMatch(etag);
  bool permits(String artifact, int length) =>
      sourceId != null &&
      identity == artifact &&
      strong &&
      offset == length &&
      prefix != null;

  Future<bool> matches(File file, DownloadCancelToken token) async =>
      await file.length() == offset &&
      await EnhancementDownloader._verifySha256(file, prefix!, token);
}

class _RetryableTransferException implements Exception {
  const _RetryableTransferException(this.errorCode, this.message);

  final EnhancementDownloadErrorCode errorCode;
  final String message;
}
