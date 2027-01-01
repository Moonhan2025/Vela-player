final class StreamRepositoryException implements Exception {
  const StreamRepositoryException(
    this.code, [
    this.message = '',
    this.statusCode,
  ]);

  final int? statusCode;
  bool get isNetworkFailure => const {
    'timeout',
    'tlsError',
    'unreachable',
    'proxyUnavailable',
  }.contains(code);

  final String code;
  final String message;

  @override
  String toString() => 'StreamRepositoryException($code)';
}

final class StreamRepositoryLocation {
  const StreamRepositoryLocation._({
    required this.directoryUri,
    required this.indexUri,
    required this.host,
    required this.origin,
  });

  factory StreamRepositoryLocation.isolatedLoopbackForTesting(
    Uri directoryUri,
  ) {
    if (directoryUri.scheme.toLowerCase() != 'http' ||
        !directoryUri.hasPort ||
        directoryUri.port <= 0 ||
        directoryUri.port > 65535 ||
        directoryUri.userInfo.isNotEmpty ||
        directoryUri.hasQuery ||
        directoryUri.hasFragment) {
      throw const StreamRepositoryException(
        'invalidRepositoryUrl',
        '隔离回环仓库地址无效',
      );
    }
    final host = directoryUri.host.toLowerCase();
    if (host != '127.0.0.1' && host != '::1') {
      throw const StreamRepositoryException(
        'invalidRepositoryUrl',
        '隔离回环仅允许本机回环地址',
      );
    }
    final rawPath = directoryUri.path.isEmpty ? '/' : directoryUri.path;
    if (rawPath.contains('\\') ||
        RegExp(r'%2f|%5c|%00', caseSensitive: false).hasMatch(rawPath)) {
      throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
    }
    final parts = rawPath.split('/');
    final segments = <String>[];
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      if (part.isEmpty) {
        if (i == parts.length - 1) continue;
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      final decoded = Uri.decodeComponent(part);
      if (decoded.isEmpty ||
          decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(decoded)) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      segments.add(part);
    }
    final isFile =
        !rawPath.endsWith('/') &&
        segments.isNotEmpty &&
        Uri.decodeComponent(segments.last).toLowerCase().endsWith('.json');
    if (isFile) segments.removeLast();
    final directoryPath =
        segments.isEmpty ? '/' : '/${segments.join('/')}/';
    final authority =
        host.contains(':') ? '[$host]:${directoryUri.port}' : '$host:${directoryUri.port}';
    final directory = Uri.parse('http://$authority$directoryPath');
    return StreamRepositoryLocation._(
      directoryUri: directory,
      indexUri: isFile ? directoryUri : directory.resolve('index.json'),
      host: directory.host.toLowerCase(),
      origin: directory.origin,
    );
  }

  final Uri directoryUri;
  final Uri indexUri;
  final String host;
  final String origin;

  // Preserve existing directory identities, but distinguish sibling JSON files.
  String get upstreamId => indexUri == directoryUri.resolve('index.json')
      ? directoryUri.toString()
      : indexUri.toString();

  static StreamRepositoryLocation parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 2048 ||
        RegExp(r'[\x00-\x1f\x7f\s]').hasMatch(trimmed)) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw const StreamRepositoryException('schemeNotAllowed', '仅支持 HTTPS 仓库地址');
    }
    if (uri.userInfo.isNotEmpty) {
      throw const StreamRepositoryException('credentialsNotAllowed', '仓库地址不允许包含凭据');
    }
    if (uri.hasQuery) {
      throw const StreamRepositoryException('queryNotAllowed', '仓库地址不允许包含查询参数');
    }
    if (uri.hasFragment) {
      throw const StreamRepositoryException('fragmentNotAllowed', '仓库地址不允许包含片段');
    }
    if (uri.hasPort && uri.port != 443) {
      throw const StreamRepositoryException('portNotAllowed', '仓库地址仅支持 443 端口');
    }

    final host = uri.host.toLowerCase();
    if (!RegExp(r'^[a-z0-9-]+(?:\.[a-z0-9-]+)+$').hasMatch(host) ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal') ||
        RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
            .hasMatch(host)) {
      throw const StreamRepositoryException(
        'blockedAddress',
        '请使用公网 HTTPS 域名，不能使用本机、内网或数字地址。',
      );
    }
    final rawPath = _rawUrlPath(trimmed);
    if (rawPath.isEmpty) {
      throw const StreamRepositoryException('invalidRepositoryUrl', '仓库地址无效');
    }
    if (rawPath.contains('\\') ||
        RegExp(r'%2f|%5c|%00', caseSensitive: false).hasMatch(rawPath)) {
      throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
    }
    final parts = rawPath.split('/');
    final segments = <String>[];
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      if (part.isEmpty) {
        if (i == parts.length - 1) continue;
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      final String decoded;
      try {
        decoded = Uri.decodeComponent(part);
      } catch (_) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      if (decoded == '.' ||
          decoded == '..' ||
          decoded.contains('/') ||
          decoded.contains('\\') ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(decoded)) {
        throw const StreamRepositoryException('pathNotAllowed', '仓库路径不安全');
      }
      segments.add(part);
    }
    final isFile =
        !rawPath.endsWith('/') &&
        segments.isNotEmpty &&
        Uri.decodeComponent(segments.last).toLowerCase().endsWith('.json');
    if (isFile) segments.removeLast();
    final directoryPath =
        segments.isEmpty ? '/' : '/${segments.join('/')}/';
    final authority = uri.hasPort
        ? '${uri.host.toLowerCase()}:${uri.port}'
        : uri.host.toLowerCase();
    final directoryUri = Uri.parse('https://$authority$directoryPath');
    return StreamRepositoryLocation._(
      directoryUri: directoryUri,
      indexUri: isFile ? uri : directoryUri.resolve('index.json'),
      host: directoryUri.host.toLowerCase(),
      origin: directoryUri.origin,
    );
  }

  static String _rawUrlPath(String raw) {
    final scheme = raw.indexOf('://');
    if (scheme < 0) return '';
    final authorityStart = scheme + 3;
    var end = raw.length;
    final query = raw.indexOf('?', authorityStart);
    if (query >= 0 && query < end) end = query;
    final fragment = raw.indexOf('#', authorityStart);
    if (fragment >= 0 && fragment < end) end = fragment;
    final slash = raw.indexOf('/', authorityStart);
    if (slash < 0 || slash >= end) return '/';
    return raw.substring(slash, end);
  }

  static bool isSafeRuleName(String name) {
    if (name.isEmpty ||
        name.length > 128 ||
        name.trim() != name ||
        name.startsWith('.') ||
        name.contains('..')) {
      return false;
    }
    return !RegExp(r'[\x00-\x1f\x7f\\/:*?"<>|%#]').hasMatch(name);
  }

  static bool isRuleReference(String value) {
    if (value.length > 2048 ||
        value.trim() != value ||
        !value.toLowerCase().endsWith('.json') ||
        RegExp(r'[\\?#\x00-\x1f\x7f]|%(?:2f|5c|25|2e)', caseSensitive: false)
            .hasMatch(value)) {
      return false;
    }
    final ref = Uri.tryParse(value);
    return ref != null && !ref.hasAuthority && !ref.hasScheme &&
        !value.split('/').contains('..');
  }

  Uri ruleUriFor(String name, {String? reference}) {
    if (!isSafeRuleName(name)) {
      throw const StreamRepositoryException('unsafeRuleName', '规则名称不安全');
    }
    if (reference != null) {
      const invalid = StreamRepositoryException(
        'pathNotAllowed',
        '规则路径须位于当前仓库目录',
      );
      if (!isRuleReference(reference)) throw invalid;
      try {
        final uri = indexUri.resolve(reference);
        if (!_isInsideDirectory(uri) || uri.pathSegments.any((segment) =>
            segment.isEmpty || RegExp(r'[\x00-\x1f\x7f\\/:]').hasMatch(segment))) {
          throw invalid;
        }
        return uri;
      } on FormatException {
        throw invalid;
      }
    }
    final baseSegments = directoryUri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    final uri = directoryUri.replace(
      pathSegments: <String>[...baseSegments, '$name.json'],
      query: null,
      fragment: null,
    );
    if (!_isInsideDirectory(uri)) {
      throw const StreamRepositoryException('unsafeRuleName', '规则地址越过仓库目录');
    }
    return uri;
  }

  bool _isInsideDirectory(Uri uri) {
    if (uri.scheme != directoryUri.scheme ||
        uri.host.toLowerCase() != host ||
        uri.port != directoryUri.port ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return false;
    }
    final directorySegments = directoryUri.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    final segments = uri.pathSegments;
    if (segments.length <= directorySegments.length) return false;
    for (var i = 0; i < directorySegments.length; i++) {
      if (segments[i] != directorySegments[i]) return false;
    }
    return segments.last.isNotEmpty;
  }

  static bool isSameExactUri(Uri expected, Uri actual) {
    final expectedScheme = expected.scheme.toLowerCase();
    if (expectedScheme != 'https' &&
        !(expectedScheme == 'http' && _isLoopbackHost(expected.host))) {
      return false;
    }
    if (actual.scheme.toLowerCase() != expectedScheme ||
        actual.userInfo.isNotEmpty ||
        actual.hasQuery ||
        actual.hasFragment) {
      return false;
    }
    if (actual.scheme != expected.scheme ||
        actual.host.toLowerCase() != expected.host.toLowerCase() ||
        actual.port != expected.port) {
      return false;
    }
    final left = actual.pathSegments;
    final right = expected.pathSegments;
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }

  static bool _isLoopbackHost(String host) {
    final lower = host.toLowerCase();
    return lower == '127.0.0.1' || lower == '::1';
  }
}
