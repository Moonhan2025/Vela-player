part of '../stream_range_lease.dart';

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
  final bool seekable;
  _EntityMetadata({
    this.seekable = true,
    required this.totalBytes,
    required this.contentType,
    required this.upstreamContentType,
    required this.etag,
    required this.resource,
    required this.lastModified,
  });

  final int totalBytes;
  final String contentType;
  final String upstreamContentType;
  // Only the probe can supply playback identity. A validator first seen
  // during a later read can still protect subsequent reads of this lease.
  final String? etag;
  late String? pinnedEtag = etag;
  String? resource;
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
  bool seekable = true,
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
  head.write('Accept-Ranges: ${seekable ? "bytes" : "none"}\r\n');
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

StreamRangeLeaseError _mapFetchStatus(StreamFetchStatus status, int? code) {
  return switch (status) {
    StreamFetchStatus.cancelled => StreamRangeLeaseError.cancelled,
    StreamFetchStatus.timeout => StreamRangeLeaseError.timeout,
    StreamFetchStatus.closed => StreamRangeLeaseError.closed,
    StreamFetchStatus.blockedAddress => StreamRangeLeaseError.blockedAddress,
    StreamFetchStatus.blockedHeader => StreamRangeLeaseError.blockedHeader,
    StreamFetchStatus.httpError =>
      code == 403
          ? StreamRangeLeaseError.upstreamRejected
          : StreamRangeLeaseError.httpError,
    StreamFetchStatus.tlsError => StreamRangeLeaseError.tlsError,
    StreamFetchStatus.unreachable => StreamRangeLeaseError.unreachable,
    StreamFetchStatus.blockedRedirect ||
    StreamFetchStatus.tooManyRedirects ||
    StreamFetchStatus.redirectLoop => StreamRangeLeaseError.redirectRejected,
    _ => StreamRangeLeaseError.protocolError,
  };
}

String _generateStrongToken() {
  final random = Random.secure();
  final bytes = List<int>.generate(32, (_) => random.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}

_ByteRange _parseRequestRange(String rangeHeader, int total) {
  final raw = rangeHeader.trim().toLowerCase();
  if (raw.length > 64) {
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
  final headers = _normalizeHeaders(response.headers);
  final sequential = response.statusCode == HttpStatus.ok;
  final total = response.totalBytes;
  if (total == null || total < _probeLength) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  if (!sequential) {
    final range = _parseContentRange(headers['content-range']);
    if (response.statusCode != HttpStatus.partialContent ||
        response.rangeStart != 0 || response.rangeEnd != _probeLength - 1 ||
        range.start != 0 ||
        range.end != _probeLength - 1 ||
        range.total != total) {
      throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
    }
  } else if (headers.containsKey('content-range')) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
  }
  _validateContentLength(
    headers['content-length'],
    sequential ? total : _probeLength,
  );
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
    totalBytes: total,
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
    totalBytes: total,
    seekable: !sequential,
    contentType: servedContentType,
    upstreamContentType: upstreamContentType,
    etag: etag,
    resource: _resourceIdentity(response.uri, headers['content-location']),
    lastModified: lastModified,
  );
}

// Content-Location can be relative or signed. Do not retain query tokens
// or treat a refreshed signature as a different resource.
String? _resourceIdentity(Uri source, String? location) {
  if (location == null || location.trim().isEmpty) return null;
  final uri = Uri.tryParse(location.trim());
  if (uri == null) return null;
  final resolved = source.resolveUri(uri);
  if ((resolved.scheme != 'http' && resolved.scheme != 'https') ||
      resolved.host.isEmpty || resolved.userInfo.isNotEmpty) {
    return null;
  }
  return '${resolved.origin}${resolved.path}';
}

void _validateEntity(
  _EntityMetadata metadata,
  Uri source,
  Map<String, String> headers,
  int totalBytes,
) {
  final etag = _parseStrongEtag(headers['etag']);
  final resource = _resourceIdentity(source, headers['content-location']);
  if (totalBytes != metadata.totalBytes ||
      (etag != null && metadata.pinnedEtag != null && etag != metadata.pinnedEtag) ||
      (resource != null && metadata.resource != null && resource != metadata.resource) ||
      _parseMp4MediaType(headers['content-type'], probe: false) != metadata.upstreamContentType) {
    throw const _LeaseFailure(StreamRangeLeaseError.entityChanged);
  }
  _validateIdentityEncoding(headers['content-encoding']);
  metadata.pinnedEtag ??= etag;
  metadata.resource ??= resource;
}

int _validateRangeResponse(
  StreamRangeOpenResponse response,
  _EntityMetadata metadata,
  Uri source,
  int start,
  int maxEnd,
) {
  if (response.statusCode != HttpStatus.partialContent) {
    throw const _LeaseFailure(StreamRangeLeaseError.protocolError);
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
  _validateContentLength(headers['content-length'], expected);
  _validateEntity(metadata, source, headers, contentRange.total);
  return expected;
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
  final match = RegExp(r'^bytes ([0-9]{1,15})-([0-9]{1,15})/([0-9]{1,15})$')
      .firstMatch(raw.trim());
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
  if (raw == null) return;
  if (!RegExp(r'^[0-9]{1,15}$').hasMatch(raw)) {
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
  if (!RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(value)) {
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
  final box = String.fromCharCodes(bytes, 4, 8);
  if (box == 'free' || box == 'skip' || box == 'wide') {
    final size = ByteData.sublistView(bytes).getUint32(0);
    if (size == 8 &&
        bytes.length >= 16 &&
        String.fromCharCodes(bytes, 12, 16) == 'ftyp') {
      final ftyp = ByteData.sublistView(bytes).getUint32(8);
      return ftyp >= 16 && ftyp <= totalBytes - 16 ? 'video/mp4' : null;
    }
    return null;
  }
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
