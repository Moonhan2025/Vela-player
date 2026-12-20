import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'stream_transport.dart';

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
  upstreamRejected('上游服务拒绝了固定媒体的范围请求'),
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
    if (text.length > 4096 ||
        RegExp(r'[\x00-\x20\x7f\\]').hasMatch(text)) {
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
    StreamFetchResult result;
    try {
      result = await transport.getRange(
        sourceUri,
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
      throw StreamRangeLeaseException(_mapFetchStatus(result.status));
    }
    try {
      return _validateProbeResponse(result.response!);
    } on _LeaseFailure catch (failure) {
      throw StreamRangeLeaseException(failure.reason);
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

  int get totalBytes => _metadata.totalBytes;

  String? get validatedStrongEtag => _metadata.etag;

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
      StreamFetchResult result;
      try {
        result = await _transport.getRange(
          sourceUri,
          start: cursor,
          end: chunkEnd,
          headers: fixedHeaders,
          maxBytes: expected,
          cancellation: cancellation,
          allowShorterRange: true,
          allowSensitiveQuery: true,
        );
      } catch (_) {
        result = StreamFetchResult.failure(StreamFetchStatus.protocolError);
      }
      if (cancellation.isCancelled || _released) {
        socket.destroy();
        return;
      }
      if (!result.ok || result.response == null) {
        final reason = _mapFetchStatus(result.status);
        if (headersWritten) {
          socket.destroy();
        } else if (reason == StreamRangeLeaseError.timeout) {
          await _writeError(socket, HttpStatus.gatewayTimeout, reason);
        } else if (reason == StreamRangeLeaseError.cancelled) {
          socket.destroy();
        } else {
          await _writeError(socket, HttpStatus.badGateway, reason);
        }
        return;
      }
      final _ValidatedChunk chunk;
      try {
        chunk = _validateRangeResponse(
          result.response!,
          _metadata,
          cursor,
          chunkEnd,
        );
      } on _LeaseFailure catch (failure) {
        if (headersWritten) {
          socket.destroy();
        } else {
          await _writeError(
            socket,
            HttpStatus.badGateway,
            failure.reason,
          );
        }
        return;
      }
      if (!headersWritten) {
        final head = _partialResponseHead(
          contentType: _metadata.contentType,
          contentRange:
              'bytes ${range.start}-${range.end}/${_metadata.totalBytes}',
          contentLength: range.length,
        );
        try {
          socket.add(latin1.encode(head));
        } catch (_) {
          cancellation.cancel();
          socket.destroy();
          return;
        }
        headersWritten = true;
      }
      try {
        await _writeChunk(socket, chunk.body, cancellation, () => _released);
      } catch (_) {
        cancellation.cancel();
        socket.destroy();
        return;
      }
      cursor += chunk.body.length;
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
      socket.add(bytes.sublist(offset, end));
      await socket.flush();
      offset = end;
    }
  }
}

final class _ParsedRequest {
  const _ParsedRequest({
    required this.method,
    required this.target,
    required this.headers,
  });

  final String method;
  final String target;
  final Map<String, String> headers;
}

final class _EntityMetadata {
  const _EntityMetadata({
    required this.totalBytes,
    required this.contentType,
    required this.upstreamContentType,
    required this.etag,
    required this.lastModified,
  });

  final int totalBytes;
  final String contentType;
  final String upstreamContentType;
  final String? etag;
  final String? lastModified;
}

final class _ByteRange {
  const _ByteRange({required this.start, required this.end});

  final int start;
  final int end;

  int get length => end - start + 1;
}

final class _ContentRange {
  const _ContentRange({
    required this.start,
    required this.end,
    required this.total,
  });

  final int start;
  final int end;
  final int total;
}

final class _ValidatedChunk {
  const _ValidatedChunk(this.body);

  final Uint8List body;
}

final class _LeaseFailure implements Exception {
  const _LeaseFailure(this.reason);

  final StreamRangeLeaseError reason;
}

final class _LeaseCancelled implements Exception {
  const _LeaseCancelled();
}

final class _BadRequest implements Exception {
  const _BadRequest();
}

final class _ClientClosed implements Exception {
  const _ClientClosed();
}

int _headerEnd(List<int> bytes) {
  for (var index = 0; index + 3 < bytes.length; index++) {
    if (bytes[index] == 13 &&
        bytes[index + 1] == 10 &&
        bytes[index + 2] == 13 &&
        bytes[index + 3] == 10) {
      return index;
    }
  }
  return -1;
}

_ParsedRequest _parseRequest(List<int> headerBytes) {
  final text = latin1.decode(headerBytes);
  if (text.contains('\u0000')) {
    throw const _BadRequest();
  }
  final lines = text.split('\r\n');
  if (lines.isEmpty) {
    throw const _BadRequest();
  }
  final requestLine = lines.first.split(' ');
  if (requestLine.length != 3) {
    throw const _BadRequest();
  }
  final method = requestLine[0];
  final target = requestLine[1];
  if (requestLine[2] != 'HTTP/1.1' ||
      method.isEmpty ||
      target.isEmpty ||
      target.length > 2048) {
    throw const _BadRequest();
  }
  final headers = <String, String>{};
  for (final line in lines.skip(1)) {
    if (line.isEmpty) continue;
    if (line.startsWith(' ') || line.startsWith('\t')) {
      throw const _BadRequest();
    }
    final colon = line.indexOf(':');
    if (colon <= 0) {
      throw const _BadRequest();
    }
    final rawName = line.substring(0, colon);
    if (rawName != rawName.trim() ||
        !RegExp(r'^[A-Za-z0-9-]+$').hasMatch(rawName)) {
      throw const _BadRequest();
    }
    final value = line.substring(colon + 1).trim();
    if (value.isEmpty || RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      throw const _BadRequest();
    }
    final name = rawName.toLowerCase();
    if (headers.containsKey(name)) {
      throw const _BadRequest();
    }
    headers[name] = value;
  }
  return _ParsedRequest(method: method, target: target, headers: headers);
}

String _partialResponseHead({
  required String contentType,
  required String contentRange,
  required int contentLength,
}) {
  return 'HTTP/1.1 206 Partial Content\r\n'
      'Content-Type: $contentType\r\n'
      'Content-Range: $contentRange\r\n'
      'Content-Length: $contentLength\r\n'
      'Accept-Ranges: bytes\r\n'
      'Cache-Control: no-store\r\n'
      'X-Content-Type-Options: nosniff\r\n'
      'Connection: close\r\n\r\n';
}

Future<void> _writeHead(
  Socket socket, {
  required String contentType,
  required int contentLength,
  required String? contentRange,
}) async {
  final head = StringBuffer('HTTP/1.1 ');
  if (contentRange == null) {
    head.write('200 OK\r\n');
    head.write('Content-Type: $contentType\r\n');
    head.write('Content-Length: $contentLength\r\n');
  } else {
    head.write('206 Partial Content\r\n');
    head.write('Content-Type: $contentType\r\n');
    head.write('Content-Range: $contentRange\r\n');
    head.write('Content-Length: $contentLength\r\n');
  }
  head.write('Accept-Ranges: bytes\r\n');
  head.write('Cache-Control: no-store\r\n');
  head.write('X-Content-Type-Options: nosniff\r\n');
  head.write('Connection: close\r\n\r\n');
  try {
    socket.add(latin1.encode(head.toString()));
    await socket.flush();
  } catch (_) {
    socket.destroy();
  }
}

String _reasonPhrase(int statusCode) {
  return switch (statusCode) {
    HttpStatus.badRequest => 'Bad Request',
    HttpStatus.forbidden => 'Forbidden',
    HttpStatus.notFound => 'Not Found',
    HttpStatus.methodNotAllowed => 'Method Not Allowed',
    HttpStatus.requestedRangeNotSatisfiable => 'Range Not Satisfiable',
    HttpStatus.badGateway => 'Bad Gateway',
    HttpStatus.gatewayTimeout => 'Gateway Timeout',
    _ => 'Error',
  };
}

Future<void> _writeError(
  Socket socket,
  int statusCode,
  StreamRangeLeaseError reason, {
  String? allow,
  String? contentRange,
  bool headOnly = false,
}) async {
  final body = utf8.encode(reason.safeMessage);
  final head = StringBuffer();
  head.write('HTTP/1.1 $statusCode ${_reasonPhrase(statusCode)}\r\n');
  head.write('Content-Type: text/plain; charset=utf-8\r\n');
  head.write('Content-Length: ${body.length}\r\n');
  head.write('Cache-Control: no-store\r\n');
  head.write('X-Content-Type-Options: nosniff\r\n');
  if (allow != null) {
    head.write('Allow: $allow\r\n');
  }
  if (contentRange != null) {
    head.write('Content-Range: $contentRange\r\n');
  }
  head.write('Connection: close\r\n\r\n');
  try {
    socket.add(latin1.encode(head.toString()));
    if (!headOnly) {
      socket.add(body);
    }
    await socket.flush();
  } catch (_) {
    socket.destroy();
  }
}

StreamRangeLeaseError _mapFetchStatus(StreamFetchStatus status) {
  return switch (status) {
    StreamFetchStatus.cancelled => StreamRangeLeaseError.cancelled,
    StreamFetchStatus.timeout => StreamRangeLeaseError.timeout,
    StreamFetchStatus.closed => StreamRangeLeaseError.closed,
    StreamFetchStatus.blockedAddress => StreamRangeLeaseError.blockedAddress,
    StreamFetchStatus.blockedHeader => StreamRangeLeaseError.blockedHeader,
    _ => StreamRangeLeaseError.upstreamRejected,
  };
}

String _generateStrongToken() {
  final random = Random.secure();
  final bytes = List<int>.generate(32, (_) => random.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}

_ByteRange _parseRequestRange(String raw, int total) {
  if (raw.length > 64 || raw.trim() != raw) {
    throw const _LeaseFailure(StreamRangeLeaseError.invalidRange);
  }
  final match = RegExp(r'^bytes=([0-9]{1,15})-([0-9]{0,15})$').firstMatch(raw);
  if (match == null) {
    throw const _LeaseFailure(StreamRangeLeaseError.invalidRange);
  }
  final start = int.tryParse(match.group(1)!);
  if (start == null || start < 0) {
    throw const _LeaseFailure(StreamRangeLeaseError.invalidRange);
  }
  if (start >= total) {
    throw const _LeaseFailure(StreamRangeLeaseError.rangeNotSatisfiable);
  }
  final endText = match.group(2)!;
  int end;
  if (endText.isEmpty) {
    end = total - 1;
  } else {
    final parsedEnd = int.tryParse(endText);
    if (parsedEnd == null || parsedEnd < start) {
      throw const _LeaseFailure(StreamRangeLeaseError.invalidRange);
    }
    end = parsedEnd >= total ? total - 1 : parsedEnd;
  }
  if (end < start || end >= total) {
    throw const _LeaseFailure(StreamRangeLeaseError.invalidRange);
  }
  return _ByteRange(start: start, end: end);
}

_EntityMetadata _validateProbeResponse(StreamFetchResponse response) {
  if (response.statusCode != HttpStatus.partialContent) {
    throw const _LeaseFailure(StreamRangeLeaseError.upstreamRejected);
  }
  final headers = _normalizeHeaders(response.headers);
  final contentRange = _parseContentRange(headers['content-range']);
  if (contentRange.start != 0 ||
      contentRange.end != _probeLength - 1 ||
      contentRange.total < _probeLength) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  if (response.rangeStart != 0 ||
      response.rangeEnd != _probeLength - 1 ||
      response.totalBytes != contentRange.total) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  _validateContentLength(headers['content-length'], _probeLength);
  if (response.bodyBytes.length < _probeLength) {
    throw const _LeaseFailure(StreamRangeLeaseError.shortRead);
  }
  if (response.bodyBytes.length > _probeLength) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final rawContentType = headers['content-type'];
  final upstreamContentType = _parseMp4MediaType(rawContentType, probe: true);
  _validateIdentityEncoding(headers['content-encoding']);
  final etag = _parseStrongEtag(headers['etag']);
  final lastModified = _parseLastModified(headers['last-modified']);
  final detectedContentType = _detectContainerContentType(
    response.bodyBytes,
    totalBytes: contentRange.total,
  );
  if (detectedContentType == null) {
    throw const _LeaseFailure(StreamRangeLeaseError.unsupportedMedia);
  }
  final rawBase = (rawContentType ?? '').split(';').first.trim().toLowerCase();
  final servedContentType =
      (rawBase == 'application/octet-stream' ||
          rawBase == 'binary/octet-stream')
      ? detectedContentType
      : upstreamContentType;
  return _EntityMetadata(
    totalBytes: contentRange.total,
    contentType: servedContentType,
    upstreamContentType: upstreamContentType,
    etag: etag,
    lastModified: lastModified,
  );
}

_ValidatedChunk _validateRangeResponse(
  StreamFetchResponse response,
  _EntityMetadata metadata,
  int start,
  int maxEnd,
) {
  if (response.statusCode != HttpStatus.partialContent) {
    throw const _LeaseFailure(StreamRangeLeaseError.upstreamRejected);
  }
  final headers = _normalizeHeaders(response.headers);
  final contentRange = _parseContentRange(headers['content-range']);
  if (contentRange.start != start ||
      contentRange.end < start ||
      contentRange.end > maxEnd) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final actualEnd = contentRange.end;
  final expected = actualEnd - start + 1;
  if (response.rangeStart != start ||
      response.rangeEnd != actualEnd ||
      response.totalBytes != contentRange.total) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  if (contentRange.total != metadata.totalBytes) {
    throw const _LeaseFailure(StreamRangeLeaseError.entityChanged);
  }
  _validateContentLength(headers['content-length'], expected);
  if (response.bodyBytes.length < expected) {
    throw const _LeaseFailure(StreamRangeLeaseError.shortRead);
  }
  if (response.bodyBytes.length > expected) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final mediaType = _parseMp4MediaType(headers['content-type'], probe: false);
  if (mediaType != metadata.upstreamContentType) {
    throw const _LeaseFailure(StreamRangeLeaseError.entityChanged);
  }
  _validateIdentityEncoding(headers['content-encoding']);
  return _ValidatedChunk(response.bodyBytes);
}

Map<String, String> _normalizeHeaders(Map<String, String> headers) {
  final normalized = <String, String>{};
  for (final entry in headers.entries) {
    final name = entry.key.toLowerCase();
    if (normalized.containsKey(name)) {
      throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
    }
    normalized[name] = entry.value;
  }
  return normalized;
}

_ContentRange _parseContentRange(String? raw) {
  if (raw == null) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final match = RegExp(
    r'^bytes ([0-9]{1,15})-([0-9]{1,15})/([0-9]{1,15})$',
  ).firstMatch(raw.trim());
  if (match == null) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final start = int.tryParse(match.group(1)!);
  final end = int.tryParse(match.group(2)!);
  final total = int.tryParse(match.group(3)!);
  if (start == null ||
      end == null ||
      total == null ||
      start < 0 ||
      end < start ||
      total <= 0 ||
      end >= total) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  return _ContentRange(start: start, end: end, total: total);
}

void _validateContentLength(String? raw, int expected) {
  if (raw == null || !RegExp(r'^[0-9]{1,15}$').hasMatch(raw)) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  final value = int.tryParse(raw);
  if (value == null || value != expected) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
}

String _parseMp4MediaType(String? raw, {required bool probe}) {
  if (raw == null) {
    throw _LeaseFailure(
      probe
          ? StreamRangeLeaseError.unsupportedMedia
          : StreamRangeLeaseError.protocolError,
    );
  }
  final semicolon = raw.indexOf(';');
  final base = (semicolon < 0 ? raw : raw.substring(0, semicolon))
      .trim()
      .toLowerCase();
  if (base == 'video/mp4' ||
      base == 'application/mp4' ||
      base == 'application/octet-stream' ||
      base == 'binary/octet-stream') {
    return 'video/mp4';
  }
  if (base == 'video/x-matroska' ||
      base == 'video/webm' ||
      base == 'video/quicktime' ||
      base == 'video/x-flv') {
    return base;
  }
  throw _LeaseFailure(
    probe
        ? StreamRangeLeaseError.unsupportedMedia
        : StreamRangeLeaseError.entityChanged,
  );
}

void _validateIdentityEncoding(String? raw) {
  if (raw == null) return;
  final value = raw.trim().toLowerCase();
  if (value.isEmpty || value == 'identity') return;
  throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
}

String? _parseStrongEtag(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.length < 2 ||
      value.toLowerCase().startsWith('w/') ||
      !value.startsWith('"') ||
      !value.endsWith('"') ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
    return null;
  }
  return value;
}

String? _parseLastModified(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.isEmpty || RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
    return null;
  }
  try {
    HttpDate.parse(value);
  } catch (_) {
    return null;
  }
  return value;
}

String? _detectContainerContentType(
  Uint8List bytes, {
  required int totalBytes,
}) {
  if (bytes.length >= 4 &&
      bytes[0] == 0x1A &&
      bytes[1] == 0x45 &&
      bytes[2] == 0xDF &&
      bytes[3] == 0xA3) {
    return 'video/x-matroska';
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x46 &&
      bytes[1] == 0x4C &&
      bytes[2] == 0x56) {
    return 'video/x-flv';
  }
  if (bytes.length < 8) return null;
  if (bytes[4] != 0x66 ||
      bytes[5] != 0x74 ||
      bytes[6] != 0x79 ||
      bytes[7] != 0x70) {
    return null;
  }
  final firstBoxSize =
      (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];
  if (firstBoxSize >= 16 && firstBoxSize <= totalBytes - 8) {
    return 'video/mp4';
  }
  return null;
}
