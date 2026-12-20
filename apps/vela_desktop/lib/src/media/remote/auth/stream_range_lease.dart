import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stream_transport.dart';
part 'stream_transport/range_protocol.dart';

const int _probeLength = 16;
const int _maxRequestHeaderBytes = 16 * 1024;

const Set<String> _allowedClientHeaders = <String>{
  'host',
  'range',
  'user-agent',
  'accept',
  'accept-encoding',
  'accept-language',
  'connection',
  'content-length',
  'icy-metadata',
  'cache-control',
  'pragma',
  'keep-alive',
};

const Set<String> _allowedUpstreamHeaders = <String>{
  'user-agent',
  'accept',
  'accept-language',
  'referer',
  'origin',
  'authorization',
  'cookie',
};

const Set<String> _forbiddenClientHeaders = <String>{
  'origin',
  'referer',
  'cookie',
  'authorization',
  'proxy-authorization',
  'proxy-connection',
  'sec-fetch-site',
  'sec-fetch-mode',
  'sec-fetch-dest',
  'sec-fetch-user',
  'sec-ch-ua',
  'sec-ch-ua-mobile',
  'sec-ch-ua-platform',
  'access-control-request-method',
  'access-control-request-headers',
  'upgrade-insecure-requests',
  'if-range',
  'if-none-match',
  'if-modified-since',
  'x-forwarded-for',
  'forwarded',
};

enum StreamRangeLeaseError {
  closed('范围租约管理器已关闭'),
  released('范围租约已释放'),
  invalidSource('媒体地址不合法'),
  blockedAddress('目标地址属于受限网络'),
  blockedHeader('请求头不合法'),
  invalidRequest('请求格式无效'),
  unsupportedMedia('仅支持固定的 MP4 媒体'),
  upstreamRejected('上游返回 HTTP 403'),
  httpError('上游返回错误状态'),
  redirectRejected('重定向不安全或超限'),
  tlsError('安全连接失败'),
  unreachable('无法连接上游'),
  protocolError('上游范围响应不符合协议'),
  entityChanged('固定媒体内容已发生变化'),
  shortRead('上游响应提前结束'),
  timeout('上游请求超时'),
  cancelled('范围请求已取消'),
  forbiddenRequest('请求来源或主机不受允许'),
  methodNotAllowed('请求方法不受支持'),
  notFound('范围租约地址不存在'),
  invalidRange('字节范围请求不合法'),
  rangeNotSatisfiable('字节范围超出媒体长度');

  const StreamRangeLeaseError(this.safeMessage);

  final String safeMessage;
}

final class StreamRangeLeaseException implements Exception {
  const StreamRangeLeaseException(this.reason);

  final StreamRangeLeaseError reason;

  String get safeMessage => reason.safeMessage;

  @override
  String toString() => 'StreamRangeLeaseException(${reason.name})';
}

/// Loopback-only byte-range lease for one fixed MP4. It relays upstream access
/// through the restricted [StreamTransport.getRange] API and never forwards
/// caller-supplied headers or arbitrary URLs.
final class StreamRangeLeaseManager {
  StreamRangeLeaseManager({
    required this.transport,
    this.addressPolicy = const StreamAddressPolicy.desktop(),
    this.maxChunkBytes = 64 * 1024,
    this.maxFetchBytes = 2 * 1024 * 1024,
  }) {
    if (maxChunkBytes <= 0 || maxChunkBytes > 1024 * 1024) {
      throw ArgumentError.value(maxChunkBytes, 'maxChunkBytes');
    }
    if (maxFetchBytes < _probeLength || maxFetchBytes > 2 * 1024 * 1024) {
      throw ArgumentError.value(maxFetchBytes, 'maxFetchBytes');
    }
  }

  final StreamTransport transport;
  final StreamAddressPolicy addressPolicy;
  final int maxChunkBytes;
  final int maxFetchBytes;
  final Set<StreamRangeLease> _leases = <StreamRangeLease>{};
  bool _closed = false;
  Future<void>? _closeFuture;

  Future<StreamRangeLease> open({
    required Uri sourceUri,
    Map<String, String> headers = const <String, String>{},
    StreamRequestCancellation? cancellation,
  }) async {
    if (_closed) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.closed);
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
    }
    final fixedHeaders = _prepareFixedHeaders(sourceUri, headers);
    final probe = await _probe(
      sourceUri,
      fixedHeaders,
      cancellation: cancellation,
    );
    final metadata = probe.metadata;
    if (_closed) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.closed);
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
    }
    final token = _generateStrongToken();
    final path = '/$token/video.mp4';
    ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    } catch (_) {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.protocolError,
      );
    }
    if (_closed) {
      try {
        await server.close();
      } catch (_) {
        // Closing an unused server is best effort.
      }
      throw const StreamRangeLeaseException(StreamRangeLeaseError.closed);
    }
    if (cancellation?.isCancelled ?? false) {
      try {
        await server.close();
      } catch (_) {
        // Closing an unused server is best effort.
      }
      throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
    }
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: path,
    );
    final lease = StreamRangeLease._(
      transport,
      sourceUri,
      Map<String, String>.from(probe.headers),
      metadata,
      maxChunkBytes,
      maxFetchBytes,
      path,
      uri,
      server,
      (StreamRangeLease released) {
        _leases.remove(released);
      },
    );
    _leases.add(lease);
    lease._start();
    return lease;
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    final leases = _leases.toList(growable: false);
    _leases.clear();
    await Future.wait(leases.map((lease) => lease.release()));
  }

  Map<String, String> _prepareFixedHeaders(
    Uri sourceUri,
    Map<String, String> headers,
  ) {
    _validateSourceUri(sourceUri);
    final sanitized = <String, String>{};
    for (final entry in headers.entries) {
      if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(entry.value)) {
        throw const StreamRangeLeaseException(
          StreamRangeLeaseError.blockedHeader,
        );
      }
      final name = entry.key.trim().toLowerCase();
      if (!_allowedUpstreamHeaders.contains(name)) continue;
      final value = entry.value.trim();
      final maxLen = name == 'cookie' ? 4096 : 1024;
      if (value.isEmpty || value.length > maxLen) continue;
      sanitized[name] = value;
    }
    if (!sanitized.containsKey('user-agent')) {
      sanitized['user-agent'] = kDefaultMediaUserAgent;
    }
    return sanitized;
  }

  void _validateSourceUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.invalidSource,
      );
    }
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasFragment) {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.invalidSource,
      );
    }
    final text = uri.toString();
    if (text.length > 4096 || RegExp(r'[\x00-\x20\x7f\\]').hasMatch(text)) {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.invalidSource,
      );
    }
    final query = uri.query;
    if (query.isNotEmpty) {
      var decoded = query;
      for (var depth = 0; depth < 8; depth++) {
        if (RegExp(r'[\x00-\x20\x7f\\]').hasMatch(decoded)) {
          throw const StreamRangeLeaseException(
            StreamRangeLeaseError.invalidSource,
          );
        }
        if (!decoded.contains('%')) break;
        try {
          decoded = Uri.decodeComponent(decoded);
        } catch (_) {
          throw const StreamRangeLeaseException(
            StreamRangeLeaseError.invalidSource,
          );
        }
      }
      if (RegExp(r'[\x00-\x20\x7f\\]').hasMatch(decoded)) {
        throw const StreamRangeLeaseException(
          StreamRangeLeaseError.invalidSource,
        );
      }
    }
    final host = uri.host.toLowerCase();
    if (host.contains('%') ||
        host.contains(':') ||
        host.contains('/') ||
        host.contains('@')) {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.invalidSource,
      );
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (!addressPolicy.isLoopbackTest ||
          literal.type != InternetAddressType.IPv4 ||
          !StreamAddressPolicy.isLoopbackAddress(literal)) {
        throw const StreamRangeLeaseException(
          StreamRangeLeaseError.blockedAddress,
        );
      }
    } else {
      if (host.length > 253) {
        throw const StreamRangeLeaseException(
          StreamRangeLeaseError.invalidSource,
        );
      }
      final labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
      if (host.split('.').any((label) => !labelPattern.hasMatch(label))) {
        throw const StreamRangeLeaseException(
          StreamRangeLeaseError.invalidSource,
        );
      }
    }
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.invalidSource,
      );
    }
  }

  Future<({_EntityMetadata metadata, Map<String, String> headers})> _probe(
    Uri sourceUri,
    Map<String, String> fixedHeaders, {
    StreamRequestCancellation? cancellation,
  }) async {
    final headers = Map<String, String>.of(fixedHeaders);
    try {
      final metadata = await _probeOnce(
        sourceUri,
        headers,
        cancellation: cancellation,
      );
      return (metadata: metadata, headers: headers);
    } on StreamRangeLeaseException catch (error) {
      if (error.reason != StreamRangeLeaseError.upstreamRejected) rethrow;
      var currentHeaders = headers;
      if (currentHeaders.containsKey('origin')) {
        if (cancellation?.isCancelled ?? false) {
          throw const StreamRangeLeaseException(
            StreamRangeLeaseError.cancelled,
          );
        }
        final withoutOrigin = Map<String, String>.of(currentHeaders)
          ..remove('origin');
        try {
          final metadata = await _probeOnce(
            sourceUri,
            withoutOrigin,
            cancellation: cancellation,
          );
          return (metadata: metadata, headers: withoutOrigin);
        } on StreamRangeLeaseException catch (retryError) {
          if (retryError.reason != StreamRangeLeaseError.upstreamRejected) {
            rethrow;
          }
          currentHeaders = withoutOrigin;
        }
      }
      final stripped = Map<String, String>.of(currentHeaders)
        ..removeWhere((name, _) => name == 'referer' || name == 'origin');
      if (stripped.length == currentHeaders.length) rethrow;
      if (cancellation?.isCancelled ?? false) {
        throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
      }
      final metadata = await _probeOnce(
        sourceUri,
        stripped,
        cancellation: cancellation,
      );
      return (metadata: metadata, headers: stripped);
    }
  }

  Future<_EntityMetadata> _probeOnce(
    Uri sourceUri,
    Map<String, String> headers, {
    StreamRequestCancellation? cancellation,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
    }
    StreamRangeOpenResult result;
    try {
      result = await transport.openRange(
        sourceUri,
        allowSequential: true,
        start: 0,
        end: _probeLength - 1,
        headers: headers,
        maxBytes: _probeLength,
        cancellation: cancellation,
        allowSensitiveQuery: true,
      );
    } catch (_) {
      if (cancellation?.isCancelled ?? false) {
        throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
      }
      throw const StreamRangeLeaseException(
        StreamRangeLeaseError.protocolError,
      );
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.cancelled);
    }
    if (!result.ok || result.response == null) {
      throw StreamRangeLeaseException(
        _mapFetchStatus(result.status, result.statusCode),
      );
    }
    try {
      final response = result.response!;
      final prefix = BytesBuilder();
      await for (final bytes in response.body) {
        prefix.add(bytes.take(_probeLength - prefix.length).toList());
        if (response.statusCode == 200 && prefix.length == _probeLength) break;
      }
      return _validateProbeResponse(
        StreamFetchResponse(
          statusCode: response.statusCode,
          uri: sourceUri,
          headers: response.headers,
          bodyBytes: prefix.takeBytes(),
          rangeStart: response.rangeStart,
          rangeEnd: response.rangeEnd,
          totalBytes: response.totalBytes,
        ),
      );
    } on TimeoutException {
      throw const StreamRangeLeaseException(StreamRangeLeaseError.timeout);
    } on _LeaseFailure catch (failure) {
      throw StreamRangeLeaseException(failure.reason);
    } catch (_) {
      throw StreamRangeLeaseException(
        cancellation?.isCancelled == true
            ? StreamRangeLeaseError.cancelled
            : StreamRangeLeaseError.protocolError,
      );
    }
  }
}

final class StreamRangeLease {
  StreamRangeLease._(
    this._transport,
    this._sourceUri,
    this._fixedHeaders,
    this._metadata,
    this._maxChunkBytes,
    this._maxFetchBytes,
    this._path,
    this._uri,
    this._server,
    this._onReleased,
  );

  final StreamTransport _transport;
  Uri? _sourceUri;
  Map<String, String> _fixedHeaders;
  final _EntityMetadata _metadata;
  final int _maxChunkBytes;
  final int _maxFetchBytes;
  String? _path;
  Uri? _uri;
  ServerSocket? _server;
  final void Function(StreamRangeLease) _onReleased;
  final Set<StreamRequestCancellation> _activeCancellations =
      <StreamRequestCancellation>{};
  final Set<Socket> _clientSockets = <Socket>{};
  bool _released = false;
  Future<void>? _releaseFuture;

  bool get isReleased => _released;

  bool get seekable => _metadata.seekable;
  int get totalBytes => _metadata.totalBytes;

  String? get validatedStrongEtag => _released ? null : _metadata.etag;

  Uri get uri {
    final value = _uri;
    if (value == null || _released) {
      throw StateError('范围租约已释放');
    }
    return value;
  }

  void _start() {
    final server = _server;
    if (server == null) return;
    server.listen(
      (Socket socket) {
        unawaited(_handleConnection(socket));
      },
      onError: (Object error) {
        // Server-level errors are never logged because they may carry URLs.
      },
    );
  }

  Future<void> release() => _releaseFuture ??= _release();

  Future<void> _release() async {
    _released = true;
    _uri = null;
    _path = null;
    _sourceUri = null;
    _fixedHeaders = <String, String>{};
    final active = _activeCancellations.toList(growable: false);
    _activeCancellations.clear();
    for (final cancellation in active) {
      cancellation.cancel();
    }
    final sockets = _clientSockets.toList(growable: false);
    _clientSockets.clear();
    for (final socket in sockets) {
      socket.destroy();
    }
    final server = _server;
    _server = null;
    _onReleased(this);
    if (server != null) {
      try {
        await server.close();
      } catch (_) {
        // The server may already be closed by a peer failure.
      }
    }
  }

  Future<void> _handleConnection(Socket socket) async {
    final cancellation = StreamRequestCancellation();
    _activeCancellations.add(cancellation);
    _clientSockets.add(socket);
    final headerCompleter = Completer<List<int>>();
    final buffer = <int>[];
    var headerDone = false;
    final subscription = socket.listen(
      (List<int> chunk) {
        if (headerDone) return;
        buffer.addAll(chunk);
        if (buffer.length > _maxRequestHeaderBytes) {
          headerDone = true;
          headerCompleter.completeError(const _BadRequest());
          return;
        }
        final end = _headerEnd(buffer);
        if (end >= 0) {
          headerDone = true;
          headerCompleter.complete(List<int>.from(buffer.sublist(0, end)));
        }
      },
      onDone: () {
        if (!headerCompleter.isCompleted) {
          headerCompleter.completeError(const _ClientClosed());
        }
        cancellation.cancel();
      },
      onError: (Object error) {
        if (!headerCompleter.isCompleted) {
          headerCompleter.completeError(const _ClientClosed());
        }
        cancellation.cancel();
      },
    );
    try {
      final headerBytes = await headerCompleter.future;
      await _processRequest(socket, headerBytes, cancellation);
    } on _LeaseFailure catch (failure) {
      if (failure.reason == StreamRangeLeaseError.entityChanged) {
        // Revoke every reader synchronously, keeping only the error socket
        // alive until the caller has received the safe diagnostic.
        _clientSockets.remove(socket);
        await release();
      }
      await _writeError(socket, HttpStatus.badGateway, failure.reason);
    } on _BadRequest {
      await _writeError(
        socket,
        HttpStatus.badRequest,
        StreamRangeLeaseError.invalidRequest,
      );
    } on _ClientClosed {
      // The client closed before sending complete request headers.
    } catch (_) {
      await _writeError(
        socket,
        HttpStatus.badGateway,
        StreamRangeLeaseError.protocolError,
      );
    } finally {
      try {
        await subscription.cancel();
      } catch (_) {
        // Socket already closed.
      }
      _activeCancellations.remove(cancellation);
      _clientSockets.remove(socket);
      cancellation.cancel();
      try {
        await socket.close();
      } catch (_) {
        socket.destroy();
      }
    }
  }

  Future<void> _processRequest(
    Socket socket,
    List<int> headerBytes,
    StreamRequestCancellation cancellation,
  ) async {
    final parsed = _parseRequest(headerBytes);
    final path = _path;
    final port = _server?.port;
    if (_released || path == null || port == null) {
      await _writeError(
        socket,
        HttpStatus.notFound,
        StreamRangeLeaseError.released,
      );
      return;
    }
    final remote = socket.remoteAddress;
    if (remote.type != InternetAddressType.IPv4 ||
        !StreamAddressPolicy.isLoopbackAddress(remote)) {
      await _writeError(
        socket,
        HttpStatus.forbidden,
        StreamRangeLeaseError.forbiddenRequest,
      );
      return;
    }
    if (parsed.method != 'GET' && parsed.method != 'HEAD') {
      await _writeError(
        socket,
        HttpStatus.methodNotAllowed,
        StreamRangeLeaseError.methodNotAllowed,
        allow: 'GET, HEAD',
      );
      return;
    }
    final headOnly = parsed.method == 'HEAD';
    if (parsed.headers['host'] != '127.0.0.1:$port') {
      await _writeError(
        socket,
        HttpStatus.forbidden,
        StreamRangeLeaseError.forbiddenRequest,
      );
      return;
    }
    final target = parsed.target;
    if (target.contains('?') ||
        target.contains('#') ||
        target.startsWith('http://') ||
        target.startsWith('https://')) {
      await _writeError(
        socket,
        HttpStatus.forbidden,
        StreamRangeLeaseError.forbiddenRequest,
      );
      return;
    }
    if (target != path) {
      await _writeError(
        socket,
        HttpStatus.notFound,
        StreamRangeLeaseError.notFound,
      );
      return;
    }
    var forbiddenHeader = false;
    for (final entry in parsed.headers.entries) {
      final name = entry.key;
      if (_forbiddenClientHeaders.contains(name) ||
          !_allowedClientHeaders.contains(name)) {
        forbiddenHeader = true;
        break;
      }
      if (name == 'content-length' && entry.value != '0') {
        forbiddenHeader = true;
        break;
      }
    }
    if (forbiddenHeader) {
      await _writeError(
        socket,
        HttpStatus.forbidden,
        StreamRangeLeaseError.blockedHeader,
      );
      return;
    }
    final rangeHeader = parsed.headers['range'];
    if (!seekable) {
      await _serveSequential(socket, rangeHeader, headOnly, cancellation);
      return;
    }
    if (headOnly && rangeHeader == null) {
      await _writeHead(
        socket,
        contentType: _metadata.contentType,
        contentLength: _metadata.totalBytes,
        contentRange: null,
      );
      return;
    }
    if (rangeHeader == null) {
      await _writeError(
        socket,
        HttpStatus.badRequest,
        StreamRangeLeaseError.invalidRange,
        headOnly: headOnly,
      );
      return;
    }
    _ByteRange range;
    try {
      range = _parseRequestRange(rangeHeader, _metadata.totalBytes);
    } on _LeaseFailure catch (failure) {
      if (failure.reason == StreamRangeLeaseError.rangeNotSatisfiable) {
        await _writeError(
          socket,
          HttpStatus.requestedRangeNotSatisfiable,
          failure.reason,
          contentRange: 'bytes */${_metadata.totalBytes}',
          headOnly: headOnly,
        );
      } else {
        await _writeError(
          socket,
          HttpStatus.badRequest,
          failure.reason,
          headOnly: headOnly,
        );
      }
      return;
    }
    if (headOnly) {
      await _writeHead(
        socket,
        contentType: _metadata.contentType,
        contentLength: range.length,
        contentRange:
            'bytes ${range.start}-${range.end}/${_metadata.totalBytes}',
      );
      return;
    }
    final sourceUri = _sourceUri;
    if (sourceUri == null || _released) {
      await _writeError(
        socket,
        HttpStatus.notFound,
        StreamRangeLeaseError.released,
      );
      return;
    }
    final fixedHeaders = Map<String, String>.unmodifiable(_fixedHeaders);
    var headersWritten = false;
    var cursor = range.start;
    while (cursor <= range.end) {
      if (cancellation.isCancelled || _released) {
        socket.destroy();
        return;
      }
      final chunkEnd = min(cursor + _maxFetchBytes - 1, range.end);
      final expected = chunkEnd - cursor + 1;
      final result = await _transport.openRange(
        sourceUri,
        start: cursor,
        end: chunkEnd,
        headers: fixedHeaders,
        maxBytes: expected,
        cancellation: cancellation,
        allowShorterRange: true,
        allowSensitiveQuery: true,
      );
      final response = result.response;
      if (response == null || cancellation.isCancelled || _released) {
        final reason = _mapFetchStatus(result.status, result.statusCode);
        if (headersWritten || cancellation.isCancelled || _released) {
          socket.destroy();
        } else {
          await _writeError(
            socket,
            reason == StreamRangeLeaseError.timeout
                ? HttpStatus.gatewayTimeout
                : HttpStatus.badGateway,
            reason,
          );
        }
        return;
      }
      Future<void> forward(List<int> data) async {
        if (!headersWritten) {
          socket.add(
            latin1.encode(
              _partialResponseHead(
                contentType: _metadata.contentType,
                contentRange:
                    'bytes ${range.start}-${range.end}/${_metadata.totalBytes}',
                contentLength: range.length,
              ),
            ),
          );
          headersWritten = true;
        }
        await _writeChunk(
          socket,
          data is Uint8List ? data : Uint8List.fromList(data),
          cancellation,
          () => _released,
        );
      }

      try {
        final length = _validateRangeResponse(
          response,
          _metadata,
          sourceUri,
          cursor,
          chunkEnd,
        );
        // Never complete the declared range until upstream EOF confirms its
        // exact length. Keep tiny probes atomic and stream larger reads.
        final tail = BytesBuilder(copy: false);
        var remaining = length;
        await for (final bytes in response.body) {
          remaining -= bytes.length;
          if (remaining < 0) {
            throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
          }
          if (length <= _probeLength) {
            tail.add(bytes);
          } else if (remaining == 0 && bytes.isNotEmpty) {
            if (bytes.length > 1) {
              await forward(bytes.sublist(0, bytes.length - 1));
            }
            tail.addByte(bytes.last);
          } else if (bytes.isNotEmpty) {
            await forward(bytes);
          }
        }
        if (remaining != 0) {
          throw const _LeaseFailure(StreamRangeLeaseError.shortRead);
        }
        await forward(tail.takeBytes());
        cursor += length;
      } catch (error) {
        cancellation.cancel();
        if (!headersWritten) rethrow;
        // A 206 has already started. Truncate it instead of appending a
        // second HTTP response or any bytes from the replacement entity.
        if (error is _LeaseFailure && error.reason == StreamRangeLeaseError.entityChanged) {
          await release();
        } else {
          socket.destroy();
        }
        return;
      }
    }
    if (!headersWritten) {
      await _writeError(
        socket,
        HttpStatus.badGateway,
        StreamRangeLeaseError.protocolError,
      );
      return;
    }
    try {
      await socket.flush();
    } catch (_) {
      cancellation.cancel();
      socket.destroy();
    }
  }

  Future<void> _serveSequential(
    Socket socket,
    String? range,
    bool headOnly,
    StreamRequestCancellation cancellation,
  ) async {
    if (range != null && range.trim() != 'bytes=0-') {
      await _writeError(
        socket,
        416,
        StreamRangeLeaseError.rangeNotSatisfiable,
        contentRange: 'bytes */$totalBytes',
        headOnly: headOnly,
      );
      return;
    }
    Future<void> head() => _writeHead(
      socket,
      contentType: _metadata.contentType,
      contentLength: totalBytes,
      contentRange: null,
      seekable: false,
    );
    if (headOnly) return head();
    final source = _sourceUri!;
    final response = (await _transport.openRange(
      source,
      start: 0,
      end: _probeLength - 1,
      headers: _fixedHeaders,
      allowSequential: true,
      allowSensitiveQuery: true,
      cancellation: cancellation,
    )).response;
    if (response == null || response.statusCode != HttpStatus.ok) {
      throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
    }
    final headers = _normalizeHeaders(response.headers);
    _validateContentLength(headers['content-length'], response.totalBytes);
    _validateEntity(_metadata, source, headers, response.totalBytes);
    var sent = false;
    final prefix = BytesBuilder();
    try {
      await for (final chunk in response.body) {
        if (!sent) {
          prefix.add(chunk);
          if (prefix.length < _probeLength) continue;
          final first = prefix.takeBytes();
          if (_detectContainerContentType(first, totalBytes: totalBytes) ==
              null) {
            throw const _LeaseFailure(StreamRangeLeaseError.unsupportedMedia);
          }
          await head();
          sent = true;
          await _writeChunk(socket, first, cancellation, () => _released);
        } else {
          await _writeChunk(
            socket,
            Uint8List.fromList(chunk),
            cancellation,
            () => _released,
          );
        }
      }
    } catch (_) {
      if (!sent) rethrow;
      socket.destroy();
    }
  }

  Future<void> _writeChunk(
    Socket socket,
    Uint8List bytes,
    StreamRequestCancellation cancellation,
    bool Function() isReleased,
  ) async {
    var offset = 0;
    while (offset < bytes.length) {
      if (cancellation.isCancelled || isReleased()) {
        throw const _LeaseCancelled();
      }
      final end = min(offset + _maxChunkBytes, bytes.length);
      socket.add(Uint8List.sublistView(bytes, offset, end));
      await socket.flush();
      offset = end;
    }
  }
}
