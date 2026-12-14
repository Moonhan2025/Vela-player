import 'dart:io';

import 'package:xml/xml.dart';

import 'webdav_path.dart';

final class WebdavEntry {
  const WebdavEntry({
    required this.relativePath,
    required this.segments,
    required this.name,
    required this.isDirectory,
    this.sizeBytes,
    this.modifiedAt,
    this.etag,
    this.contentType,
  });

  final String relativePath;
  final List<String> segments;
  final String name;
  final bool isDirectory;
  final int? sizeBytes;
  final DateTime? modifiedAt;
  final String? etag;
  final String? contentType;
}

/// Namespace-tolerant WebDAV `207 Multi-Status` XML parser.
///
/// Accepts arbitrary namespace prefixes (`d:`, `D:`, default `DAV:`, etc.) by
/// matching XML local element names and honoring HTTP 200 `<propstat>` blocks.
abstract final class WebdavPropfindParser {
  static List<WebdavEntry> parseMultistatus(
    String xmlBody, {
    required Uri baseHttpUri,
  }) {
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(xmlBody);
    } on XmlException {
      throw const FormatException('Invalid WebDAV XML');
    }

    final root = doc.rootElement;
    if (!_isDavLocal(root, 'multistatus')) {
      throw const FormatException('Missing WebDAV multistatus root');
    }

    final entries = <WebdavEntry>[];
    for (final response in root.childElements.where(
      (e) => _isDavLocal(e, 'response'),
    )) {
      final hrefElem = _firstChild(response, 'href');
      if (hrefElem == null) continue;
      final segments = WebdavPath.decodeHrefToRelativeSegments(
        baseHttpUri,
        hrefElem.innerText,
      );
      final relPath = WebdavPath.joinSegments(segments);

      String? displayName;
      var isDir = false;
      int? sizeBytes;
      DateTime? modifiedAt;
      String? etag;
      String? contentType;

      for (final propstat in response.childElements.where(
        (e) => _isDavLocal(e, 'propstat'),
      )) {
        final statusElem = _firstChild(propstat, 'status');
        if (statusElem != null &&
            !RegExp(r'\b200\b').hasMatch(statusElem.innerText)) {
          continue;
        }
        final prop = _firstChild(propstat, 'prop');
        if (prop == null) continue;

        final dn = _firstChild(prop, 'displayname')?.innerText.trim();
        if (dn != null && dn.isNotEmpty) displayName = dn;

        final rt = _firstChild(prop, 'resourcetype');
        if (rt != null &&
            rt.childElements.any((c) => _isDavLocal(c, 'collection'))) {
          isDir = true;
        }

        final lenText = _firstChild(prop, 'getcontentlength')?.innerText.trim();
        if (lenText != null && lenText.isNotEmpty) {
          final parsed = int.tryParse(lenText);
          if (parsed != null && parsed >= 0) sizeBytes = parsed;
        }

        final modText = _firstChild(prop, 'getlastmodified')?.innerText.trim();
        if (modText != null && modText.isNotEmpty) {
          modifiedAt = _parseDate(modText);
        }

        final etagText = _firstChild(prop, 'getetag')?.innerText.trim();
        if (etagText != null && etagText.isNotEmpty) {
          etag = _cleanEtag(etagText);
        }

        final ctText = _firstChild(prop, 'getcontenttype')?.innerText.trim();
        if (ctText != null && ctText.isNotEmpty) {
          contentType = ctText;
        }
      }

      entries.add(
        WebdavEntry(
          relativePath: relPath,
          segments: segments,
          name: segments.isNotEmpty
              ? segments.last
              : (displayName ?? 'webdav'),
          isDirectory: isDir,
          sizeBytes: sizeBytes,
          modifiedAt: modifiedAt,
          etag: etag,
          contentType: contentType,
        ),
      );
    }

    return List.unmodifiable(entries);
  }

  static bool _isDavLocal(XmlElement element, String localName) {
    if (element.name.local.toLowerCase() != localName) return false;
    final ns = element.name.namespaceUri;
    return ns == null || ns.isEmpty || ns.toUpperCase() == 'DAV:';
  }

  static XmlElement? _firstChild(XmlElement parent, String localName) {
    for (final child in parent.childElements) {
      if (_isDavLocal(child, localName)) return child;
    }
    return null;
  }

  static DateTime? _parseDate(String raw) {
    try {
      return HttpDate.parse(raw).toUtc();
    } on HttpException {
      return DateTime.tryParse(raw)?.toUtc();
    } on FormatException {
      return DateTime.tryParse(raw)?.toUtc();
    }
  }

  static String? _cleanEtag(String raw) {
    var s = raw.trim();
    if (s.startsWith('W/') || s.startsWith('w/')) {
      s = s.substring(2).trim();
    }
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      s = s.substring(1, s.length - 1);
    }
    return s.isEmpty ? null : s;
  }
}
