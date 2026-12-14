import 'package:meta/meta.dart';

/// Result of validating a user-supplied direct danmaku URL against
/// [DanmakuDirectUrlPolicy].
@immutable
final class DanmakuDirectUrlValidationResult {
  const DanmakuDirectUrlValidationResult({
    required this.isAllowed,
    this.normalizedUrl,
    this.platformId,
    this.canonicalTargetKey = '',
    this.errorCode,
    this.errorMessage,
  });

  const DanmakuDirectUrlValidationResult.rejected({
    required String this.errorCode,
    required String this.errorMessage,
  }) : isAllowed = false,
       normalizedUrl = null,
       platformId = null,
       canonicalTargetKey = '';

  final bool isAllowed;
  final String? normalizedUrl;
  final String? platformId;

  /// Safe, query-free target key suitable for persistence. Empty for
  /// rejected URLs or opaque short links that cannot be reconstructed without
  /// re-resolving.
  final String canonicalTargetKey;
  final String? errorCode;
  final String? errorMessage;

  bool get isRebuildable => isAllowed && canonicalTargetKey.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuDirectUrlValidationResult &&
          isAllowed == other.isAllowed &&
          normalizedUrl == other.normalizedUrl &&
          platformId == other.platformId &&
          canonicalTargetKey == other.canonicalTargetKey &&
          errorCode == other.errorCode &&
          errorMessage == other.errorMessage;

  @override
  int get hashCode => Object.hash(
    isAllowed,
    normalizedUrl,
    platformId,
    canonicalTargetKey,
    errorCode,
    errorMessage,
  );
}

/// Pure-Dart HTTPS public-platform whitelist and SSRF static validator for
/// direct danmaku link fetching.
///
/// 3A LAN endpoint exceptions are intentionally NEVER applied to this policy.
abstract final class DanmakuDirectUrlPolicy {
  static const Set<String> allowedHosts = <String>{
    'www.bilibili.com',
    'm.bilibili.com',
    'b23.tv',
    'v.qq.com',
    'www.iqiyi.com',
    'm.iqiyi.com',
    'v.youku.com',
    'www.mgtv.com',
    'ani.gamer.com.tw',
    'www.acfun.cn',
    'www.youtube.com',
    'm.youtube.com',
    'youtu.be',
  };

  static final RegExp _controlOrSpaceRegex = RegExp(r'[\x00-\x20\x7F\\]');
  static final RegExp _dotDotSegmentRegex = RegExp(r'(?:^|/)\.\.(?:/|\?|#|$)');
  static final RegExp _batchOrOffsetSyntaxRegex = RegExp(
    r'[,|;]|(?:^|[?&#])(?:offset|time_offset|shift)\s*=',
    caseSensitive: false,
  );
  static final RegExp _encodedDangerRegex = RegExp(
    r'%(?:0[0-9a-f]|1[0-9a-f]|2e|2f|40|5c|7f)',
    caseSensitive: false,
  );
  static final RegExp _numericOrIpHostRegex = RegExp(
    r'^(?:0x[0-9a-f]+|0[0-7]*|\d+)(?:\.(?:0x[0-9a-f]+|0[0-7]*|\d+))*$',
    caseSensitive: false,
  );
  static const Set<String> _forbiddenSuffixes = <String>{
    '.localhost',
    '.local',
    '.lan',
    '.internal',
    '.home.arpa',
    '.intranet',
    '.arpa',
  };
  static const Set<String> _forbiddenQueryKeys = <String>{
    'token',
    'access_token',
    'refresh_token',
    'api_token',
    'apikey',
    'api_key',
    'secret',
    'password',
    'authorization',
    'cookie',
    'cookies',
    'credential',
    'credentials',
    'auth',
    'sig',
    'signature',
    'offset',
    'time_offset',
    'shift',
  };

  static final RegExp _bilibiliVideoRegex = RegExp(
    r'^/video/(BV[0-9A-Za-z]{6,20}|av\d+)/?$',
  );
  static final RegExp _bilibiliBangumiRegex = RegExp(
    r'^/bangumi/play/(ep\d+|ss\d+)/?$',
  );
  static final RegExp _b23ShortRegex = RegExp(r'^/([A-Za-z0-9_-]{3,32})/?$');
  static final RegExp _qqCoverEpisodeRegex = RegExp(
    r'^/x/cover/([A-Za-z0-9_-]{4,64})/([A-Za-z0-9_-]{4,64})\.html$',
  );
  static final RegExp _qqCoverRegex = RegExp(
    r'^/x/cover/([A-Za-z0-9_-]{4,64})\.html$',
  );
  static final RegExp _qqPageRegex = RegExp(
    r'^/x/page/([A-Za-z0-9_-]{4,64})\.html$',
  );
  static final RegExp _iqiyiRegex = RegExp(
    r'^/([vwa])_([A-Za-z0-9_-]{4,64})\.html$',
  );
  static final RegExp _youkuRegex = RegExp(
    r'^/v_show/id_([A-Za-z0-9_=-]{4,64})\.html$',
  );
  static final RegExp _mgtvRegex = RegExp(r'^/b/(\d+)/(\d+)\.html$');
  static final RegExp _acfunRegex = RegExp(
    r'^/(?:v/(ac\d+)|bangumi/(aa\d+(?:_\d+_\d+)?))/?$',
  );
  static final RegExp _youtubeIdRegex = RegExp(r'^[A-Za-z0-9_-]{6,32}$');
  static final RegExp _youtubeAltPathRegex = RegExp(
    r'^/(?:shorts|live)/([A-Za-z0-9_-]{6,32})/?$',
  );

  /// Verifies that a redirect target [uri] remains on a strictly public
  /// HTTPS whitelisted platform host without userinfo, IP literals, or
  /// non-standard ports.
  static bool isPublicAllowedHost(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    if (uri.userInfo.isNotEmpty) return false;
    if (uri.hasPort && uri.port != 443) return false;
    final host = uri.host.toLowerCase();
    if (_isForbiddenOrIpHost(host)) return false;
    return allowedHosts.contains(host);
  }

  static DanmakuDirectUrlValidationResult validate(String rawUrl) {
    if (rawUrl.contains('\n') || rawUrl.contains('\r')) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'invalid_characters',
        errorMessage: 'Direct URL contains newline characters.',
      );
    }
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'empty_url',
        errorMessage: 'Direct URL must not be empty.',
      );
    }
    if (_controlOrSpaceRegex.hasMatch(trimmed)) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'invalid_characters',
        errorMessage: 'Direct URL contains control characters or whitespace.',
      );
    }
    if (_dotDotSegmentRegex.hasMatch(trimmed)) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'path_traversal_forbidden',
        errorMessage: 'Relative path traversal segments are not allowed.',
      );
    }
    if (_batchOrOffsetSyntaxRegex.hasMatch(trimmed)) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'batch_or_offset_forbidden',
        errorMessage: 'Batch merge and offset syntax are not allowed.',
      );
    }
    if (_encodedDangerRegex.hasMatch(trimmed)) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'encoded_path_forbidden',
        errorMessage: 'Direct URL contains forbidden percent-encoded sequences.',
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'invalid_url',
        errorMessage: 'Direct URL is not a valid URI.',
      );
    }
    if (uri.scheme.toLowerCase() != 'https') {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'unsupported_scheme',
        errorMessage: 'Only HTTPS URLs are supported for direct loading.',
      );
    }
    if (uri.userInfo.isNotEmpty || uri.authority.contains('@')) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'userinfo_forbidden',
        errorMessage: 'Embedded userinfo is not allowed in direct URLs.',
      );
    }
    if (uri.hasPort && uri.port != 443) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'non_standard_port',
        errorMessage: 'Only standard HTTPS port 443 is allowed.',
      );
    }

    final host = uri.host.toLowerCase();
    if (_isForbiddenOrIpHost(host) || !allowedHosts.contains(host)) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'disallowed_host',
        errorMessage: 'Host is not in the public platform allowlist.',
      );
    }

    if (uri.pathSegments.any((segment) => segment == '..' || segment == '.')) {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'path_traversal_forbidden',
        errorMessage: 'Relative path traversal segments are not allowed.',
      );
    }

    try {
      for (final key in uri.queryParametersAll.keys) {
        if (_forbiddenQueryKeys.contains(key.toLowerCase())) {
          return const DanmakuDirectUrlValidationResult.rejected(
            errorCode: 'forbidden_query_parameter',
            errorMessage: 'Query contains forbidden secret or offset parameter.',
          );
        }
      }
    } on FormatException {
      return const DanmakuDirectUrlValidationResult.rejected(
        errorCode: 'invalid_query',
        errorMessage: 'Direct URL query string is malformed.',
      );
    }

    return _extractPlatformTarget(uri, host);
  }

  static bool _isForbiddenOrIpHost(String host) {
    if (host.isEmpty || host.endsWith('.') || !host.contains('.')) {
      return true;
    }
    if (host.contains(':') || host.contains('[') || host.contains(']')) {
      return true;
    }
    if (_numericOrIpHostRegex.hasMatch(host)) {
      return true;
    }
    if (host == 'localhost' || _forbiddenSuffixes.any(host.endsWith)) {
      return true;
    }
    return false;
  }

  static DanmakuDirectUrlValidationResult _extractPlatformTarget(
    Uri uri,
    String host,
  ) {
    final path = uri.path;
    switch (host) {
      case 'www.bilibili.com' || 'm.bilibili.com':
        if (_bilibiliVideoRegex.firstMatch(path) case final match?) {
          final id = match.group(1)!;
          final page = int.tryParse(uri.queryParameters['p'] ?? '');
          final hasPage = page != null && page > 1;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'bilibili',
            normalizedUrl: hasPage
                ? 'https://www.bilibili.com/video/$id?p=$page'
                : 'https://www.bilibili.com/video/$id',
            canonicalTargetKey: hasPage
                ? 'bilibili:video:$id:p$page'
                : 'bilibili:video:$id',
          );
        }
        if (_bilibiliBangumiRegex.firstMatch(path) case final match?) {
          final id = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'bilibili',
            normalizedUrl: 'https://www.bilibili.com/bangumi/play/$id',
            canonicalTargetKey: 'bilibili:bangumi:$id',
          );
        }
      case 'b23.tv':
        if (_b23ShortRegex.firstMatch(path) case final match?) {
          final code = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'bilibili',
            normalizedUrl: 'https://b23.tv/$code',
            canonicalTargetKey: '',
          );
        }
      case 'v.qq.com':
        if (_qqCoverEpisodeRegex.firstMatch(path) case final match?) {
          final cid = match.group(1)!;
          final vid = match.group(2)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'qq',
            normalizedUrl: 'https://v.qq.com/x/cover/$cid/$vid.html',
            canonicalTargetKey: 'qq:cover:$cid:$vid',
          );
        }
        if (_qqCoverRegex.firstMatch(path) case final match?) {
          final cid = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'qq',
            normalizedUrl: 'https://v.qq.com/x/cover/$cid.html',
            canonicalTargetKey: 'qq:cover:$cid',
          );
        }
        if (_qqPageRegex.firstMatch(path) case final match?) {
          final vid = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'qq',
            normalizedUrl: 'https://v.qq.com/x/page/$vid.html',
            canonicalTargetKey: 'qq:page:$vid',
          );
        }
      case 'www.iqiyi.com' || 'm.iqiyi.com':
        if (_iqiyiRegex.firstMatch(path) case final match?) {
          final prefix = match.group(1)!;
          final id = match.group(2)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'iqiyi',
            normalizedUrl: 'https://www.iqiyi.com/${prefix}_$id.html',
            canonicalTargetKey: 'iqiyi:$prefix:$id',
          );
        }
      case 'v.youku.com':
        if (_youkuRegex.firstMatch(path) case final match?) {
          final id = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'youku',
            normalizedUrl: 'https://v.youku.com/v_show/id_$id.html',
            canonicalTargetKey: 'youku:$id',
          );
        }
      case 'www.mgtv.com':
        if (_mgtvRegex.firstMatch(path) case final match?) {
          final cid = match.group(1)!;
          final vid = match.group(2)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'mgtv',
            normalizedUrl: 'https://www.mgtv.com/b/$cid/$vid.html',
            canonicalTargetKey: 'mgtv:$cid:$vid',
          );
        }
      case 'ani.gamer.com.tw':
        if (path == '/animeVideo.php') {
          final sn = uri.queryParameters['sn']?.trim() ?? '';
          if (RegExp(r'^\d+$').hasMatch(sn)) {
            return DanmakuDirectUrlValidationResult(
              isAllowed: true,
              platformId: 'bahamut',
              normalizedUrl: 'https://ani.gamer.com.tw/animeVideo.php?sn=$sn',
              canonicalTargetKey: 'bahamut:sn:$sn',
            );
          }
        }
      case 'www.acfun.cn':
        if (_acfunRegex.firstMatch(path) case final match?) {
          final ac = match.group(1);
          final aa = match.group(2);
          final cleanPath = ac != null ? '/v/$ac' : '/bangumi/$aa';
          final id = ac ?? aa!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'acfun',
            normalizedUrl: 'https://www.acfun.cn$cleanPath',
            canonicalTargetKey: 'acfun:$id',
          );
        }
      case 'www.youtube.com' || 'm.youtube.com':
        if (path == '/watch') {
          final videoId = uri.queryParameters['v']?.trim() ?? '';
          if (_youtubeIdRegex.hasMatch(videoId)) {
            return DanmakuDirectUrlValidationResult(
              isAllowed: true,
              platformId: 'youtube',
              normalizedUrl: 'https://www.youtube.com/watch?v=$videoId',
              canonicalTargetKey: 'youtube:$videoId',
            );
          }
        }
        if (_youtubeAltPathRegex.firstMatch(path) case final match?) {
          final videoId = match.group(1)!;
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'youtube',
            normalizedUrl: 'https://www.youtube.com/watch?v=$videoId',
            canonicalTargetKey: 'youtube:$videoId',
          );
        }
      case 'youtu.be':
        final seg = path.startsWith('/') ? path.substring(1) : path;
        final cleanSeg = seg.endsWith('/')
            ? seg.substring(0, seg.length - 1)
            : seg;
        if (_youtubeIdRegex.hasMatch(cleanSeg)) {
          return DanmakuDirectUrlValidationResult(
            isAllowed: true,
            platformId: 'youtube',
            normalizedUrl: 'https://youtu.be/$cleanSeg',
            canonicalTargetKey: 'youtube:$cleanSeg',
          );
        }
    }

    return const DanmakuDirectUrlValidationResult.rejected(
      errorCode: 'disallowed_path',
      errorMessage: 'URL path does not match a supported episode target.',
    );
  }
}
