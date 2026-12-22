import 'dart:convert';
import 'dart:io';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';

final class MediaCandidate {
  const MediaCandidate({required this.uri, required this.kind});

  final Uri uri;
  final StreamMediaKind kind;
}

final class MediaValidation {
  const MediaValidation._({this.candidate, this.unsafe = false});

  const MediaValidation.valid(MediaCandidate candidate)
    : this._(candidate: candidate);

  const MediaValidation.unsupported() : this._();

  const MediaValidation.unsafe() : this._(unsafe: true);

  final MediaCandidate? candidate;
  final bool unsafe;
}

final class StaticMediaTag {
  const StaticMediaTag({required this.src, this.type});

  final String src;
  final String? type;
}

StreamMediaKind? _mediaKindFor(
  Uri uri,
  String? declaredType, {
  bool allowMismatchedExtension = false,
}) {
  final path = uri.path.toLowerCase();
  if (RegExp(r'\.(?:ts|mts|m4s|mpd|key|aac|vtt|cmfv|cmfa)$').hasMatch(path)) {
    return null;
  }
  if (path.endsWith('.mp4') ||
      path.endsWith('.mknvideo') ||
      path.endsWith('.mkv') ||
      path.endsWith('.m4v') ||
      path.endsWith('.mov') ||
      path.endsWith('.webm') ||
      path.endsWith('.flv')) {
    return StreamMediaKind.mp4;
  }
  if (path.endsWith('.m3u8')) return StreamMediaKind.hls;
  final type = (declaredType ?? '').split(';').first.trim().toLowerCase();
  if (type.isEmpty) return null;
  if (!allowMismatchedExtension && _hasDisallowedExtension(path)) return null;
  if (type == 'video/mp4' ||
      type == 'video/x-matroska' ||
      type == 'video/webm' ||
      type == 'video/quicktime' ||
      type == 'video/x-flv') {
    return StreamMediaKind.mp4;
  }
  if (type == 'application/vnd.apple.mpegurl' ||
      type == 'application/x-mpegurl' ||
      type == 'audio/mpegurl' ||
      type == 'audio/x-mpegurl') {
    return StreamMediaKind.hls;
  }
  return null;
}

bool _hasDisallowedExtension(String path) {
  final slash = path.lastIndexOf('/');
  final segment = slash == -1 ? path : path.substring(slash + 1);
  final dot = segment.lastIndexOf('.');
  if (dot <= 0) return false;
  return dot < segment.length - 1;
}

List<StaticMediaTag> extractStaticMediaTags(String body) {
  final tags = <StaticMediaTag>[];
  final lower = body.toLowerCase();
  final length = body.length;
  var index = 0;
  while (index < length) {
    final lt = body.indexOf('<', index);
    if (lt < 0) break;
    if (body.startsWith('<!--', lt)) {
      final end = body.indexOf('-->', lt + 4);
      if (end < 0) break;
      index = end + 3;
      continue;
    }
    if (body.startsWith('<!', lt) || body.startsWith('<?', lt)) {
      final end = body.indexOf('>', lt + 2);
      if (end < 0) break;
      index = end + 1;
      continue;
    }
    var cursor = lt + 1;
    var closing = false;
    if (cursor < length && body.codeUnitAt(cursor) == 0x2f) {
      closing = true;
      cursor++;
    }
    final nameStart = cursor;
    while (cursor < length && _isTagNameCode(body.codeUnitAt(cursor))) {
      cursor++;
    }
    if (cursor == nameStart) {
      index = lt + 1;
      continue;
    }
    final name = body.substring(nameStart, cursor).toLowerCase();
    final attrStart = cursor;
    var quote = 0;
    while (cursor < length) {
      final code = body.codeUnitAt(cursor);
      if (quote != 0) {
        if (code == quote) quote = 0;
      } else if (code == 0x22 || code == 0x27) {
        quote = code;
      } else if (code == 0x3e) {
        break;
      }
      cursor++;
    }
    final tagEnd = cursor;
    if (!closing && _isRawTextElement(name)) {
      final closePattern = '</$name';
      final closeIndex = lower.indexOf(closePattern, tagEnd);
      if (closeIndex < 0) break;
      final closeEnd = body.indexOf('>', closeIndex + closePattern.length);
      index = closeEnd < 0 ? length : closeEnd + 1;
      continue;
    }
    if (!closing && (name == 'video' || name == 'source')) {
      final attrs = _parseHtmlAttributes(body.substring(attrStart, tagEnd));
      final src = (attrs['src']?.trim().isNotEmpty ?? false)
          ? attrs['src']
          : attrs['data-src'];
      if (src != null && src.trim().isNotEmpty) {
        tags.add(StaticMediaTag(src: src.trim(), type: attrs['type']?.trim()));
      }
    }
    if (!closing && name == 'iframe') {
      final attrs = _parseHtmlAttributes(body.substring(attrStart, tagEnd));
      final src = attrs['src']?.trim();
      if (src != null && src.isNotEmpty) {
        final parsed = Uri.tryParse(src);
        if (parsed != null) {
          for (final values in parsed.queryParametersAll.values) {
            for (final value in values) {
              final candidate = value.trim();
              if (candidate.isNotEmpty && _looksLikeMediaReference(candidate)) {
                tags.add(StaticMediaTag(src: candidate));
              }
            }
          }
        }
        if (_looksLikeMediaReference(src)) {
          tags.add(StaticMediaTag(src: src));
        }
      }
    }
    index = tagEnd >= length ? length : tagEnd + 1;
    if (tags.length >= 64) break;
  }
  if (tags.length < 64) {
    final escapedMedia = RegExp(
      r'https:\\/\\/[^\s"<>]+?\.(?:m3u8|mp4)(?:\?[^\s"<>]*)?',
      caseSensitive: false,
    );
    for (final match in escapedMedia.allMatches(body)) {
      if (tags.length >= 64) break;
      final candidate = match.group(0)!.replaceAll(r'\/', '/');
      if (_looksLikeMediaReference(candidate)) {
        tags.add(StaticMediaTag(src: candidate));
      }
    }
  }
  return tags;
}

final RegExp _playerAaaaPattern = RegExp(
  r'player_aaaa\s*=\s*(\{[^<]{1,8192}\})',
);

List<StaticMediaTag> extractInlinePlayerMediaUrls(String body) {
  if (!body.contains('player_aaaa')) return const <StaticMediaTag>[];
  final tags = <StaticMediaTag>[];
  for (final match in _playerAaaaPattern.allMatches(body)) {
    if (tags.length >= 16) break;
    final jsonText = match.group(1);
    if (jsonText == null || jsonText.isEmpty) continue;
    Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } catch (_) {
      continue;
    }
    if (decoded is! Map) continue;
    final rawUrl = decoded['url'];
    if (rawUrl is! String || rawUrl.trim().isEmpty) continue;
    final rawEncrypt = decoded['encrypt'];
    final int encrypt;
    if (rawEncrypt == null) {
      encrypt = 0;
    } else if (rawEncrypt is int) {
      encrypt = rawEncrypt;
    } else if (rawEncrypt is num) {
      encrypt = rawEncrypt.toInt();
    } else if (rawEncrypt is String) {
      final parsed = int.tryParse(rawEncrypt.trim());
      if (parsed == null) continue;
      encrypt = parsed;
    } else {
      continue;
    }
    String candidate;
    try {
      if (encrypt == 0) {
        candidate = rawUrl.trim();
      } else if (encrypt == 1) {
        candidate = Uri.decodeComponent(rawUrl.trim()).trim();
      } else if (encrypt == 2) {
        final b64 = utf8.decode(base64.decode(rawUrl.trim()));
        candidate = Uri.decodeComponent(b64).trim();
      } else {
        continue;
      }
    } catch (_) {
      continue;
    }
    if (candidate.isEmpty || !_looksLikeMediaReference(candidate)) continue;
    tags.add(StaticMediaTag(src: candidate));
  }
  return tags;
}

bool _looksLikeMediaReference(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  return path.endsWith('.mp4') ||
      path.endsWith('.mknvideo') ||
      path.endsWith('.mkv') ||
      path.endsWith('.m4v') ||
      path.endsWith('.mov') ||
      path.endsWith('.webm') ||
      path.endsWith('.flv') ||
      path.endsWith('.m3u8');
}

bool _isRawTextElement(String name) =>
    name == 'script' ||
    name == 'style' ||
    name == 'textarea' ||
    name == 'title' ||
    name == 'noscript' ||
    name == 'template';

bool _isTagNameCode(int code) =>
    (code >= 0x41 && code <= 0x5a) ||
    (code >= 0x61 && code <= 0x7a) ||
    (code >= 0x30 && code <= 0x39) ||
    code == 0x2d ||
    code == 0x3a ||
    code == 0x5f;

bool _isWhitespace(int code) =>
    code == 0x09 ||
    code == 0x0a ||
    code == 0x0b ||
    code == 0x0c ||
    code == 0x0d ||
    code == 0x20;

Map<String, String> _parseHtmlAttributes(String text) {
  final attrs = <String, String>{};
  final length = text.length;
  var index = 0;
  while (index < length) {
    while (index < length && _isWhitespace(text.codeUnitAt(index))) {
      index++;
    }
    if (index >= length) break;
    if (text.codeUnitAt(index) == 0x2f) {
      index++;
      continue;
    }
    final nameStart = index;
    while (index < length) {
      final code = text.codeUnitAt(index);
      if (_isWhitespace(code) || code == 0x3d || code == 0x2f) break;
      index++;
    }
    if (index == nameStart) {
      index++;
      continue;
    }
    final name = text.substring(nameStart, index).toLowerCase();
    while (index < length && _isWhitespace(text.codeUnitAt(index))) {
      index++;
    }
    var value = '';
    if (index < length && text.codeUnitAt(index) == 0x3d) {
      index++;
      while (index < length && _isWhitespace(text.codeUnitAt(index))) {
        index++;
      }
      if (index < length &&
          (text.codeUnitAt(index) == 0x22 || text.codeUnitAt(index) == 0x27)) {
        final quote = text.codeUnitAt(index);
        index++;
        final valueStart = index;
        while (index < length && text.codeUnitAt(index) != quote) {
          index++;
        }
        value = text.substring(valueStart, index);
        if (index < length) index++;
      } else {
        final valueStart = index;
        while (index < length &&
            !_isWhitespace(text.codeUnitAt(index)) &&
            text.codeUnitAt(index) != 0x3e) {
          index++;
        }
        value = text.substring(valueStart, index);
      }
    }
    if (!attrs.containsKey(name)) {
      attrs[name] = _decodeHtmlEntities(value);
    }
  }
  return attrs;
}

String _decodeHtmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,8});'),
    (match) {
      final entity = match.group(1)!;
      if (entity == 'amp') return '&';
      if (entity == 'lt') return '<';
      if (entity == 'gt') return '>';
      if (entity == 'quot') return '"';
      if (entity == 'apos') return "'";
      if (entity.startsWith('#x') || entity.startsWith('#X')) {
        final code = int.tryParse(entity.substring(2), radix: 16);
        return _safeEntityChar(code) ?? match.group(0)!;
      }
      if (entity.startsWith('#')) {
        final code = int.tryParse(entity.substring(1));
        return _safeEntityChar(code) ?? match.group(0)!;
      }
      return match.group(0)!;
    },
  );
}

String? _safeEntityChar(int? code) {
  if (code == null || code <= 0 || code > 0x10ffff) return null;
  if (code >= 0xd800 && code <= 0xdfff) return null;
  if (code < 0x20 && code != 0x09 && code != 0x0a && code != 0x0d) {
    return null;
  }
  return String.fromCharCode(code);
}

/// A media-looking chapter is evidence only. Playback still issues a lease.
Uri? directMediaHint(Uri pageUri, {required Set<String> excludedMediaUrls}) {
  if (!RegExp(r'\.(mp4|m3u8)$', caseSensitive: false).hasMatch(pageUri.path)) return null;
  final validator = MediaValidator({pageUri.host}, excludedMediaUrls);
  return validator.validateMediaUri(
    pageUri.toString(), baseUri: pageUri, declaredType: null,
  ).candidate?.uri;
}

final class MediaValidator {
  MediaValidator(this.approvedHosts, this.excludedMediaUrls);

  final Set<String> approvedHosts;
  final Set<String> excludedMediaUrls;

  bool _isApprovedUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (uri.hasFragment || uri.userInfo.isNotEmpty) return false;
    if (!StreamRuleUrlGuard.isSafeUri(uri)) return false;
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !approvedHosts.contains(host)) {
      return false;
    }
    final raw = uri.toString();
    if (StreamRuleSafety.containsSecretValue(raw) ||
        StreamRuleSafety.containsDangerousValue(raw)) {
      return false;
    }
    return true;
  }

  bool _isPublicMediaUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') ||
        host == 'localhost' ||
        host.endsWith('.localhost')) {
      return false;
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (!StreamAddressPolicy.isPublicAddress(literal)) return false;
    } else {
      if (host.contains(':')) return false;
      final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
      if (host.length > 253 ||
          host.split('.').any((part) => !label.hasMatch(part))) {
        return false;
      }
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri)) return false;
    final raw = uri.toString();
    if (StreamRuleSafety.containsSecretValue(raw.split("?").first) ||
        StreamRuleSafety.containsDangerousValue(raw)) {
      return false;
    }
    return true;
  }

  Uri? mediaBaseUri(StreamRuleTransportResponse response, Uri requestUri) {
    final finalUri = response.finalUri;
    if (finalUri != null) {
      return _isApprovedUri(finalUri) ? finalUri : null;
    }
    return _isApprovedUri(requestUri) ? requestUri : null;
  }

  MediaValidation validateMediaUri(
    String raw, {
    required Uri baseUri,
    required String? declaredType,
    bool allowMismatchedExtension = false,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const MediaValidation.unsafe();
    final Uri resolved;
    try {
      resolved = StreamRuleUrlGuard.resolveMediaUrl(trimmed, baseUri: baseUri);
    } on StreamRuleFormatException {
      return const MediaValidation.unsafe();
    }
    if (excludedMediaUrls.contains(resolved.toString())) {
      return const MediaValidation.unsupported();
    }
    if (!_isPublicMediaUri(resolved)) {
      return const MediaValidation.unsafe();
    }
    final kind = _mediaKindFor(
      resolved,
      declaredType,
      allowMismatchedExtension: allowMismatchedExtension,
    );
    if (kind == null) return const MediaValidation.unsupported();
    return MediaValidation.valid(MediaCandidate(uri: resolved, kind: kind));
  }
}
