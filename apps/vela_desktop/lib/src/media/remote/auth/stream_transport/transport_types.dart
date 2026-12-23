import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gbk_decoder.dart';
import 'transport_client.dart' show StreamRuleRoute;

/// Production policy rejects loopback, private, link-local, multicast,
/// documentation and otherwise reserved addresses. The isolated loopback
/// policy exists only for offline tests and permits loopback only. Desktop
/// additionally permits exact TUN fake-ip ranges and the system proxy.
final class StreamAddressPolicy {
  const StreamAddressPolicy._(
    this._loopbackTest,
    this._allowInsecureHttp, {
    this._allowTunFakeIp = false,
    this._useSystemProxy = false,
    this.useRepositoryProxy = false,
    this.useGlobalRoute = false,
    this.ruleRoute,
    this.mediaRoute,
    this.allowInteractiveChallenge = true,
    this._routes = const {},
    this.manualVerification,
  });

  final StreamRuleRoute? ruleRoute;
  final StreamRuleRoute? mediaRoute;
  final bool allowInteractiveChallenge;
  final Map<Object, StreamRuleRoute> _routes;
  final Future<bool> Function(StreamRuleRoute)? manualVerification;

  // Directory discovery builds a second probe input. Carry the same immutable
  // snapshot through that boundary and through any retry of this candidate.
  StreamAddressPolicy forRace(Iterable<StreamRuleRoute> routes, {
    required bool interactive,
    Future<bool> Function(StreamRuleRoute)? verify,
  }) => StreamAddressPolicy._(
    _loopbackTest, _allowInsecureHttp, allowTunFakeIp: _allowTunFakeIp,
    useSystemProxy: _useSystemProxy, useRepositoryProxy: useRepositoryProxy,
    useGlobalRoute: useGlobalRoute, allowInteractiveChallenge: interactive && allowInteractiveChallenge,
    routes: Map.unmodifiable({for (final route in routes) route.rule: route}),
    manualVerification: verify ?? manualVerification,
  );

  StreamRuleRoute? routeFor(Object rule) =>
      identical(ruleRoute?.rule, rule) ? ruleRoute : _routes[rule];

  StreamAddressPolicy forRule(StreamRuleRoute snapshot, {bool mediaLease = false}) => StreamAddressPolicy._(
    _loopbackTest, _allowInsecureHttp, allowTunFakeIp: _allowTunFakeIp,
    useSystemProxy: _useSystemProxy, useRepositoryProxy: useRepositoryProxy,
    useGlobalRoute: useGlobalRoute, ruleRoute: snapshot,
    mediaRoute: mediaLease ? StreamRuleRoute.forMediaLease(snapshot) : null,
    allowInteractiveChallenge: allowInteractiveChallenge, manualVerification: manualVerification,
  );

  const StreamAddressPolicy.production()
    : this._(false, false, useRepositoryProxy: true);

  /// Public artwork follows global settings, independently of rule routing.
  const StreamAddressPolicy.artwork()
    : this._(
        false,
        false,
        allowTunFakeIp: true,
        useSystemProxy: true,
        useGlobalRoute: true,
      );

  const StreamAddressPolicy.desktop({
    bool allowTunFakeIp = true,
    bool useSystemProxy = true,
  }) : this._(
         false,
         false,
         allowTunFakeIp: allowTunFakeIp,
         useSystemProxy: useSystemProxy,
         useRepositoryProxy: useSystemProxy,
       );

  const StreamAddressPolicy.isolatedLoopbackForTesting({
    bool allowInsecureHttp = false,
  }) : this._(true, allowInsecureHttp);

  final bool _loopbackTest;
  final bool _allowInsecureHttp;
  final bool _allowTunFakeIp;
  final bool _useSystemProxy;

  /// Opt into the user's proxy for HTTPS no-redirect fetches only.
  /// Ordinary production playback keeps its direct-only policy.
  final bool useRepositoryProxy;
  final bool useGlobalRoute;

  bool get isLoopbackTest => _loopbackTest;
  bool get allowsInsecureHttp => _loopbackTest && _allowInsecureHttp;
  bool get allowTunFakeIp => _allowTunFakeIp;
  bool get useSystemProxy => _useSystemProxy;

  bool allowsAddress(InternetAddress address) {
    if (_loopbackTest) return isLoopbackAddress(address);
    if (isPublicAddress(address)) return true;
    return _allowTunFakeIp &&
        isTunFakeIpAddress(address) &&
        (!useGlobalRoute ||
            address.type == InternetAddressType.IPv4 ||
            address.rawAddress.first == 0xfd);
  }

  static bool isTunFakeIpAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final b = address.rawAddress;
      return b.length == 4 && b[0] == 198 && (b[1] == 18 || b[1] == 19);
    }
    if (address.type == InternetAddressType.IPv6) {
      final b = address.rawAddress;
      if (b.length != 16) return false;
      final mihomoDefault =
          b[0] == 0xfd &&
          b[1] == 0xfe &&
          b[2] == 0xdc &&
          b[3] == 0xba &&
          b[4] == 0x98 &&
          b[5] == 0x76;
      if (mihomoDefault) return true;
      return b[0] == 0xfc && (b[1] & 0xc0) == 0x00;
    }
    return false;
  }

  static bool isLoopbackAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final bytes = address.rawAddress;
      return bytes.length == 4 && bytes[0] == 127;
    }
    if (address.type == InternetAddressType.IPv6) {
      final bytes = address.rawAddress;
      if (bytes.length != 16) return false;
      for (var i = 0; i < 15; i++) {
        if (bytes[i] != 0) return false;
      }
      return bytes[15] == 1;
    }
    return false;
  }

  static bool isPublicAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final b = address.rawAddress;
      if (b.length != 4) return false;
      if (b[0] == 0) return false;
      if (b[0] == 10) return false;
      if (b[0] == 127) return false;
      if (b[0] == 169 && b[1] == 254) return false;
      if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false;
      if (b[0] == 192 && b[1] == 168) return false;
      if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false;
      if (b[0] == 192 && b[1] == 0 && b[2] == 0) return false;
      if (b[0] == 192 && b[1] == 0 && b[2] == 2) return false;
      if (b[0] == 192 && b[1] == 88 && b[2] == 99) return false;
      if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) return false;
      if (b[0] == 198 && b[1] == 51 && b[2] == 100) return false;
      if (b[0] == 203 && b[1] == 0 && b[2] == 113) return false;
      if (b[0] >= 224) return false;
      return true;
    }
    if (address.type == InternetAddressType.IPv6) {
      final b = address.rawAddress;
      if (b.length != 16) return false;
      // Only global unicast 2000::/3; reject unspecified, loopback, mapped,
      // unique-local, link-local, site-local, multicast and reserved ranges.
      if ((b[0] & 0xe0) != 0x20) return false;
      // Documentation, Teredo and 6to4 ranges are reserved/deprecated.
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8) {
        return false;
      }
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) {
        return false;
      }
      if (b[0] == 0x20 && b[1] == 0x02) return false;
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x02) {
        return false;
      }
      if (b[0] == 0x20 &&
          b[1] == 0x01 &&
          b[2] == 0x00 &&
          ((b[3] & 0xf0) == 0x10 || (b[3] & 0xf0) == 0x20)) {
        return false;
      }
      return true;
    }
    return false;
  }
}

enum StreamFetchStatus {
  ok('请求成功'),
  invalidRequest('请求参数不合法'),
  hostNotAllowed('域名不在允许列表中'),
  schemeNotAllowed('仅支持 HTTPS 请求'),
  portNotAllowed('仅支持 443 端口'),
  blockedAddress('目标地址属于受限网络'),
  blockedRedirect('重定向目标不安全'),
  tooManyRedirects('重定向次数超过限制'),
  redirectLoop('检测到重定向循环'),
  blockedHeader('请求头不合法'),
  blockedPostTemplate('请求模板不合法'),
  responseTooLarge('响应内容超过大小限制'),
  timeout('请求超时'),
  cancelled('请求已取消'),
  closed('传输通道已关闭'),
  httpError('服务器返回错误状态'),
  tlsError('安全连接失败'),
  unreachable('无法连接目标服务器'),
  protocolError('服务器响应异常');

  const StreamFetchStatus(this.safeMessage);
  final String safeMessage;
}

final class StreamByteRange {
  const StreamByteRange({required this.start, required this.end});

  final int start;
  final int end;

  int get length => end - start + 1;
  bool get isValid => start >= 0 && end >= start;
}

final class StreamFetchResponse {
  const StreamFetchResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.uri,
    this.rangeStart,
    this.rangeEnd,
    this.totalBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final Uri uri;
  final int? rangeStart;
  final int? rangeEnd;
  final int? totalBytes;

  static final _charset = RegExp(
    r'''\bcharset\s*=\s*["']?([a-z0-9_-]+)''',
    caseSensitive: false,
  );
  String get text => decodeText(bodyBytes, headers['content-type'] ?? headers['Content-Type']);

  // Drop only a valid prefix of one incomplete final scalar. A malformed
  // continuation, overlong sequence or surrogate must still fail strict UTF-8.
  static Uint8List _completeUtf8Prefix(Uint8List bytes) {
    final n = bytes.length;
    if (n == 0 || bytes.last < 0x80) return bytes;
    var i = n - 1;
    while (i > 0 && n - i < 4 && (bytes[i] & 0xc0) == 0x80) {
      i--;
    }
    final lead = bytes[i];
    final width = switch (lead) {
      >= 0xc2 && <= 0xdf => 2,
      >= 0xe0 && <= 0xef => 3,
      >= 0xf0 && <= 0xf4 => 4,
      _ => 0,
    };
    if (n - i >= width) return bytes;
    if (n - i >= 2) {
      final second = bytes[i + 1];
      if (lead == 0xe0 && second < 0xa0 || lead == 0xed && second >= 0xa0 ||
          lead == 0xf0 && second < 0x90 || lead == 0xf4 && second >= 0x90) {
        return bytes;
      }
    }
    return Uint8List.sublistView(bytes, 0, i);
  }

  static String decodeText(Uint8List bodyBytes, String? contentType, {bool partial = false}) {
    final prefix = String.fromCharCodes(
      bodyBytes,
      0,
      bodyBytes.length.clamp(0, 4096),
    );
    final meta = RegExp(
      r'<meta\b[^>]*charset[^>]*>',
      caseSensitive: false,
    ).firstMatch(prefix)?.group(0);
    final charset =
        (_charset.firstMatch(contentType ?? '') ?? _charset.firstMatch(meta ?? ''))
            ?.group(1)
            ?.toLowerCase();
    if (charset == 'utf-8' || charset == 'utf8') {
      return utf8.decode(bodyBytes, allowMalformed: true);
    }
    final big5 = const {'big5', 'big-5', 'big5-hkscs', 'cp950'}.contains(charset);
    if (big5 || const {
      'gb2312',
      'gbk',
      'gb18030',
      'cp936',
      'x-gbk',
    }.contains(charset)) {
      final decoded = tryDecodeGbk(bodyBytes, big5: big5, partial: partial);
      if (decoded != null) return decoded;
    }
    try {
      return utf8.decode(partial && charset == null ? _completeUtf8Prefix(bodyBytes) : bodyBytes);
    } on FormatException {
      return tryDecodeGbk(bodyBytes, partial: partial) ??
          utf8.decode(bodyBytes, allowMalformed: true);
    }
  }

  @override
  String toString() =>
      'StreamFetchResponse(statusCode: $statusCode, bytes: ${bodyBytes.length})';
}

final class StreamRangeOpenResponse {
  const StreamRangeOpenResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
    required this.rangeStart,
    required this.rangeEnd,
    required this.totalBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Stream<List<int>> body;
  final int rangeStart;
  final int rangeEnd;
  final int totalBytes;
}

final class TransportFailure implements Exception {
  const TransportFailure(this.status);
  final StreamFetchStatus status;
}

final class Cancelled implements Exception {
  const Cancelled();
}

/// How [StreamTransport] authorizes the hosts it contacts. The default only
/// contacts explicitly listed hosts. Media CDN deliveries opt into public
/// HTTPS media hosts while retaining address, port, redirect and header rules.
enum StreamTransportHostPolicy { explicitAllowlist, publicHttpsMediaOnly }

const String kDefaultMediaUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Safari/537.36';
