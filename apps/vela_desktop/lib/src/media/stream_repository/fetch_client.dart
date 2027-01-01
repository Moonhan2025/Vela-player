import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../quality/network_acceleration_policy.dart';
import '../../quality/network_settings.dart';
import '../remote/auth/stream_transport.dart';
import 'location.dart';
import 'payload_classifier.dart';

final class StreamRepositoryLimits {
  StreamRepositoryLimits({
    this.maxIndexBytes = 512 * 1024,
    this.maxRuleBytes = 256 * 1024,
    this.maxBatchBytes = 1024 * 1024,
    this.maxEntries = 200,
    this.concurrency = 2,
    this.timeout = const Duration(seconds: 8),
  }) {
    if (maxIndexBytes <= 0) {
      throw ArgumentError.value(maxIndexBytes, 'maxIndexBytes');
    }
    if (maxRuleBytes <= 0) {
      throw ArgumentError.value(maxRuleBytes, 'maxRuleBytes');
    }
    if (maxBatchBytes <= 0) {
      throw ArgumentError.value(maxBatchBytes, 'maxBatchBytes');
    }
    if (maxEntries <= 0) {
      throw ArgumentError.value(maxEntries, 'maxEntries');
    }
    if (concurrency <= 0 || concurrency > 2) {
      throw ArgumentError.value(concurrency, 'concurrency');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout');
    }
  }

  final int maxIndexBytes;
  final int maxRuleBytes;
  final int maxBatchBytes;
  final int maxEntries;
  final int concurrency;
  final Duration timeout;
}

final class StreamRepositoryFetchResponse {
  StreamRepositoryFetchResponse._({
    required this.ok,
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.uri,
    required this.failureCode,
    required this.failureMessage,
  });

  factory StreamRepositoryFetchResponse.success({
    required int statusCode,
    required Map<String, String> headers,
    required List<int> bodyBytes,
    required Uri uri,
  }) =>
      StreamRepositoryFetchResponse._(
        ok: true,
        statusCode: statusCode,
        headers: Map<String, String>.unmodifiable(headers),
        bodyBytes: Uint8List.fromList(bodyBytes),
        uri: uri,
        failureCode: null,
        failureMessage: null,
      );

  factory StreamRepositoryFetchResponse.failure(
    String code,
    String message, {
    int? statusCode,
  }) =>
      StreamRepositoryFetchResponse._(
        ok: false,
        statusCode: statusCode ?? 0,
        headers: const <String, String>{},
        bodyBytes: Uint8List(0),
        uri: null,
        failureCode: code,
        failureMessage: message,
      );

  final bool ok;
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final Uri? uri;
  final String? failureCode;
  final String? failureMessage;

  @override
  String toString() =>
      'StreamRepositoryFetchResponse(ok=$ok, statusCode=$statusCode, bytes=${bodyBytes.length})';
}

abstract interface class StreamRepositoryFetcher {
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  });
}

final class StreamTransportRepositoryFetcher implements StreamRepositoryFetcher {
  StreamTransportRepositoryFetcher(this.transport);

  final StreamTransport transport;

  @override
  Future<StreamRepositoryFetchResponse> fetch(
    Uri uri, {
    required int maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    final result = await transport.getNoRedirect(
      uri,
      maxBytes: maxBytes,
      cancellation: cancellation,
    );
    if (result.proxyUnavailable) {
      return StreamRepositoryFetchResponse.failure('proxyUnavailable', result.safeMessage);
    }
    final response = result.response;
    if (!result.ok || response == null || result.redirects != 0) {
      final status = result.ok
          ? StreamFetchStatus.blockedRedirect
          : result.status;
      return StreamRepositoryFetchResponse.failure(
        status.name,
        status.safeMessage,
        statusCode: result.statusCode,
      );
    }
    return StreamRepositoryFetchResponse.success(
      statusCode: response.statusCode,
      headers: response.headers,
      bodyBytes: response.bodyBytes,
      uri: response.uri,
    );
  }
}

final class RepositoryFetchClient {
  const RepositoryFetchClient(this.fetcher, this.limits);

  final StreamRepositoryFetcher fetcher;
  final StreamRepositoryLimits limits;

  Future<StreamRepositoryFetchResponse> fetchChecked(
    Uri expectedUri, {
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
  }) async {
    final watch = Stopwatch()..start();
    final accelerated = NetworkAccelerationPolicy(
      VelaNetworkSettingsStore.instance.value,
    ).repository(expectedUri);
    if (accelerated != expectedUri) {
      try {
        final response = await _checkedAttempt(
          accelerated, maxBytes, cancellation, budget: limits.timeout ~/ 2, viaPrefix: true,
        );
        // Some accelerators return an HTML error page with HTTP 200.
        if (response.bodyBytes.isNotEmpty &&
            StreamRepositoryPayloadClassifier.classifyBytes(
              Uint8List.sublistView(response.bodyBytes, 0, response.bodyBytes.length.clamp(0, 512)),
              contentType: repositoryHeader(response.headers, 'content-type'),
            ) != StreamRepositoryPayloadKind.webPage) {
          return response;
        }
      } on StreamRepositoryException {
        if (cancellation?.isCancelled ?? false) rethrow;
      }
    }
    return _checkedAttempt(expectedUri, maxBytes, cancellation, budget: limits.timeout - watch.elapsed);
  }

  Future<StreamRepositoryFetchResponse> _checkedAttempt(
    Uri expectedUri,
    int maxBytes,
    StreamRequestCancellation? cancellation, {
    required Duration budget,
    bool viaPrefix = false,
  }) async {
    if (budget <= Duration.zero) {
      throw const StreamRepositoryException('timeout', '请求超时');
    }
    final response = await _fetchWithTimeout(
      expectedUri,
      viaPrefix: viaPrefix,
      budget: budget,
      maxBytes: maxBytes,
      cancellation: cancellation,
    );
    final status = response.statusCode;
    if (!response.ok || status < 200 || status >= 300) {
      final code =
          response.failureCode ?? (response.ok ? 'httpError' : 'fetchFailed');
      final detail = switch (code) {
        'tlsError' => 'TLS 安全连接失败，请检查证书和系统时间。',
        'timeout' => '请求超时，请稍后重试。',
        'httpError' => switch (status) {
          404 => '未找到文件，请核对地址。',
          403 => '服务器拒绝访问，请检查读取权限。',
          >= 500 => '服务器异常，请稍后重试。',
          _ => '服务器未能提供文件。',
        },
        _ => response.failureMessage ?? '仓库请求失败',
      };
      final prefix = status > 0 ? 'HTTP $status · ' : '';
      throw StreamRepositoryException(
        code,
        '请求失败：$prefix$detail',
        status > 0 ? status : null,
      );
    }
    final actual = response.uri;
    if (actual == null || !StreamRepositoryLocation.isSameExactUri(expectedUri, actual)) {
      throw const StreamRepositoryException(
        'unsafeRedirect',
        '响应地址越过同域同目录限制',
      );
    }
    if (response.bodyBytes.length > maxBytes) {
      throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
    }
    return response;
  }

  Future<StreamRepositoryFetchResponse> _fetchWithTimeout(
    Uri uri, {
    required bool viaPrefix,
    required Duration budget,
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      return StreamRepositoryFetchResponse.failure('cancelled', '请求已取消');
    }
    final token = StreamRequestCancellation();
    final detach = cancellation?.addListener(token.cancel);
    StreamTransport? scoped;
    try {
      // Production binds the transport to the original repository host.
      // Keep that allowlist intact and isolate only the configured prefix.
      var target = fetcher;
      if (viaPrefix && target is StreamTransportRepositoryFetcher &&
          !target.transport.allowedHosts.contains(uri.host)) {
        scoped = StreamTransport(
          allowedHosts: {uri.host},
          timeout: limits.timeout,
          maxResponseBytes: maxBytes,
        );
        target = StreamTransportRepositoryFetcher(scoped);
      }
      return await target
          .fetch(uri, maxBytes: maxBytes, cancellation: token)
          .timeout(
            budget,
            onTimeout: () {
              token.cancel();
              return StreamRepositoryFetchResponse.failure('timeout', '请求超时');
            },
          );
    } on TimeoutException {
      return StreamRepositoryFetchResponse.failure('timeout', '请求超时');
    } on TlsException {
      return StreamRepositoryFetchResponse.failure('tlsError', 'TLS 安全连接失败');
    } catch (_) {
      if (cancellation?.isCancelled ?? false) {
        return StreamRepositoryFetchResponse.failure('cancelled', '请求已取消');
      }
      return StreamRepositoryFetchResponse.failure('unreachable', '无法连接仓库');
    } finally {
      detach?.call();
      scoped?.close();
    }
  }

  Uint8List decodeBody(
    Uint8List wire,
    Map<String, String> headers,
    int maxBytes,
  ) {
    final encoding = (repositoryHeader(headers, 'content-encoding') ?? '').trim().toLowerCase();
    if (encoding.isEmpty || encoding == 'identity') {
      if (wire.length > maxBytes) {
        throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
      }
      return wire;
    }
    if (encoding == 'gzip' || encoding == 'x-gzip') {
      if (wire.length >= 2 && wire[0] == 0x1f && wire[1] == 0x8b) {
        return _boundedDecode(wire, maxBytes, gzip.decoder);
      }
      if (wire.length > maxBytes) {
        throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
      }
      return wire;
    }
    if (encoding == 'deflate') {
      if (wire.isNotEmpty && _looksLikeText(wire)) {
        if (wire.length > maxBytes) {
          throw const StreamRepositoryException('responseTooLarge', '响应内容超过大小限制');
        }
        return wire;
      }
      return _boundedDecode(wire, maxBytes, zlib.decoder);
    }
    throw const StreamRepositoryException('unsupportedEncoding', '不支持的响应压缩格式');
  }

  Uint8List _boundedDecode(
    Uint8List compressed,
    int maxBytes,
    Converter<List<int>, List<int>> decoder,
  ) {
    final sink = _BoundedBytesSink(maxBytes);
    try {
      final input = decoder.startChunkedConversion(sink);
      const chunkSize = 8192;
      for (var offset = 0; offset < compressed.length; offset += chunkSize) {
        final end = offset + chunkSize < compressed.length
            ? offset + chunkSize
            : compressed.length;
        input.add(Uint8List.sublistView(compressed, offset, end));
      }
      input.close();
      return sink.takeBytes();
    } on StreamRepositoryException {
      rethrow;
    } catch (_) {
      throw const StreamRepositoryException('invalidEncoding', '响应解压失败');
    }
  }

  bool _looksLikeText(Uint8List bytes) {
    var index = 0;
    while (index < bytes.length &&
        (bytes[index] == 0x20 ||
            bytes[index] == 0x09 ||
            bytes[index] == 0x0a ||
            bytes[index] == 0x0d)) {
      index += 1;
    }
    if (index >= bytes.length) return true;
    final first = bytes[index];
    return first == 0x7b ||
        first == 0x5b ||
        first == 0x3c ||
        first == 0x22;
  }
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _total = 0;

  @override
  void add(List<int> data) {
    _total += data.length;
    if (_total > maxBytes) {
      throw const StreamRepositoryException('responseTooLarge', '响应解压后超过大小限制');
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

String? repositoryHeader(Map<String, String> headers, String name) {
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == name) return entry.value;
  }
  return null;
}
