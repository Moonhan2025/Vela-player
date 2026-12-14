import 'dart:convert';

import '../common/remote_scan_batch_builder.dart';

/// Canonical WebDAV path and URI helpers.
///
/// Guarantees:
/// - Single-pass percent-encoding/decoding (prevents double-encoding `%25`).
/// - Rejects path traversal (`.`, `..`, `%2e%2e`, backslashes, null bytes).
/// - Maps `dav://`/`webdav://` -> `http://` and `davs://`/`webdavs://` -> `https://`.
/// - Produces deterministic, secret-free, reversible `providerItemId` values.
abstract final class WebdavPath {
  static const String _idPrefix = 'dav:';
  static const String _subIdPrefix = 'davsub:';

  static Uri toHttpBaseUri(Uri baseUri) {
    final scheme = switch (baseUri.scheme.toLowerCase()) {
      'http' || 'dav' || 'webdav' => 'http',
      'https' || 'davs' || 'webdavs' => 'https',
      _ => throw const FormatException('Unsupported WebDAV scheme'),
    };
    if (baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment) {
      throw const FormatException('Unsafe WebDAV base URI');
    }
    final basePath = baseUri.path.isEmpty ? '/' : baseUri.path;
    final cleanPath = basePath.length > 1 && basePath.endsWith('/')
        ? basePath.substring(0, basePath.length - 1)
        : basePath;
    return Uri(
      scheme: scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: cleanPath,
    );
  }

  /// Normalizes a decoded logical POSIX relative path (e.g. `/番剧/01.mkv`).
  static List<String> normalizeSegments(String rawRelativePath) {
    final trimmed = rawRelativePath.trim();
    if (trimmed.isEmpty || trimmed == '/') return const [];
    if (trimmed.contains('\x00') || trimmed.contains('\\')) {
      throw const FormatException('Unsafe WebDAV path');
    }
    final segments = <String>[];
    for (final part in trimmed.split('/')) {
      if (part.isEmpty) continue;
      if (part == '.' || part == '..' || part.contains('\\')) {
        throw const FormatException('Path traversal rejected');
      }
      segments.add(part);
    }
    return List.unmodifiable(segments);
  }

  static String joinSegments(List<String> segments) =>
      segments.isEmpty ? '/' : '/${segments.join('/')}';

  /// Parses an `<d:href>` value from a PROPFIND XML response into decoded
  /// logical segments relative to [baseHttpUri], decoding percent-escapes once.
  static List<String> decodeHrefToRelativeSegments(
    Uri baseHttpUri,
    String rawHref,
  ) {
    var trimmed = rawHref.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Empty WebDAV href');
    }
    if (RegExp(r'[\x00\\]|%2e%2e', caseSensitive: false).hasMatch(trimmed)) {
      throw const FormatException('Unsafe WebDAV href');
    }

    // Strip query/fragment if present without re-encoding.
    final queryIdx = trimmed.indexOf('?');
    if (queryIdx != -1) trimmed = trimmed.substring(0, queryIdx);
    final fragIdx = trimmed.indexOf('#');
    if (fragIdx != -1) trimmed = trimmed.substring(0, fragIdx);

    String rawPath;
    if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed)) {
      final parsed = Uri.tryParse(trimmed);
      if (parsed == null || parsed.origin != baseHttpUri.origin) {
        throw const FormatException('Cross-origin WebDAV href');
      }
      final schemeEnd = trimmed.indexOf('://') + 3;
      final pathStart = trimmed.indexOf('/', schemeEnd);
      rawPath = pathStart == -1 ? '/' : trimmed.substring(pathStart);
    } else {
      rawPath = trimmed;
    }

    final decodedSegments = <String>[];
    for (final rawSeg in rawPath.split('/')) {
      if (rawSeg.isEmpty) continue;
      final decoded = _decodePercentOnce(rawSeg);
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          decoded.contains('\x00')) {
        throw const FormatException('Unsafe WebDAV href segment');
      }
      decodedSegments.add(decoded);
    }

    final baseSegments =
        baseHttpUri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (baseSegments.isNotEmpty) {
      if (decodedSegments.length < baseSegments.length) {
        throw const FormatException('WebDAV href escapes base path');
      }
      for (var i = 0; i < baseSegments.length; i++) {
        if (decodedSegments[i] != baseSegments[i]) {
          throw const FormatException('WebDAV href outside base path');
        }
      }
      return List.unmodifiable(decodedSegments.sublist(baseSegments.length));
    }
    return List.unmodifiable(decodedSegments);
  }

  /// Builds a percent-encoded request [Uri] from [baseHttpUri] and decoded
  /// [relativeSegments] using single-pass UTF-8 percent-encoding.
  static Uri buildRequestUri(
    Uri baseHttpUri,
    List<String> relativeSegments, {
    bool isDirectory = false,
  }) {
    final baseSegments =
        baseHttpUri.pathSegments.where((s) => s.isNotEmpty).toList();
    final allSegments = [...baseSegments, ...relativeSegments];
    final encoded = allSegments.map(Uri.encodeComponent).join('/');
    final trailingSlash = isDirectory && allSegments.isNotEmpty ? '/' : '';
    final path = encoded.isEmpty ? '/' : '/$encoded$trailingSlash';
    return Uri.parse('${baseHttpUri.origin}$path');
  }

  static String encodeProviderItemId(String relativePath) {
    final normalized = joinSegments(normalizeSegments(relativePath));
    final b64 = base64Url.encode(utf8.encode(normalized)).replaceAll('=', '');
    return '$_idPrefix$b64';
  }

  static String encodeSubtitleTrackId(String relativePath) {
    final normalized = joinSegments(normalizeSegments(relativePath));
    final b64 = base64Url.encode(utf8.encode(normalized)).replaceAll('=', '');
    return '$_subIdPrefix$b64';
  }

  static List<String> decodeIdentifierToSegments(String identifier) {
    final trimmed = identifier.trim();
    if (trimmed.startsWith(_idPrefix)) {
      return _decodeBase64Path(trimmed.substring(_idPrefix.length));
    }
    if (trimmed.startsWith(_subIdPrefix)) {
      return _decodeBase64Path(trimmed.substring(_subIdPrefix.length));
    }
    if (trimmed.startsWith('/')) {
      return normalizeSegments(trimmed);
    }
    throw const FormatException('Invalid WebDAV identifier');
  }

  static List<String> _decodeBase64Path(String raw) {
    final padLen = (4 - raw.length % 4) % 4;
    final padded = raw + ('=' * padLen);
    final decoded = utf8.decode(base64Url.decode(padded));
    return normalizeSegments(decoded);
  }

  static String _decodePercentOnce(String segment) {
    if (!segment.contains('%')) return segment;
    return Uri.decodeComponent(segment);
  }

  static String? inferSubtitleLanguage(String videoStem, String subtitleStem) {
    if (subtitleStem.length <= videoStem.length + 1) return null;
    if (!subtitleStem.toLowerCase().startsWith('${videoStem.toLowerCase()}.')) {
      return null;
    }
    final suffix = subtitleStem.substring(videoStem.length + 1).trim();
    if (suffix.isEmpty) return null;
    return RemoteScanBatchBuilder.isSafeMetadataText(suffix) ? suffix : null;
  }
}
