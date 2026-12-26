import 'dart:async';
import 'dart:convert';
import 'dart:io' show TlsException;

import 'package:crypto/crypto.dart';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';
import '../../webview_media_sniffer.dart';
import '../templates.dart' show StageHeaders;

enum StreamRuleResolutionStatus {
  ok('解析成功'),
  invalidRule('规则不兼容或缺少必要阶段'),
  invalidSelection('作品或章节选择无效'),
  noWorkMatch('未找到匹配作品'),
  noChapters('未找到可用线路或章节'),
  noMedia('播放页未找到受支持的媒体地址'),
  unsafeMedia('媒体地址不安全或不在允许域名内'),
  challengeDetected('目标站点要求人机验证'),
  siteBlocked('目标站点拦截访问'),
  httpError('服务器返回错误状态'),
  parseFailed('规则响应解析失败'),
  browserFailure('浏览器不可用或执行失败'),
  transportFailure('请求失败'),
  cancelled('请求已取消'),
  timeout('请求超时');

  const StreamRuleResolutionStatus(this.safeMessage);

  final String safeMessage;
}

/// The next permitted transition belongs to the resolver, including lease
/// rejection. Consumers exhaust alternatives before following it.
enum StreamResolutionMode { automatic, staticOnly, browserRecovery }

enum StreamResolutionPhase { staticPage, browser }

/// Only bounded metadata crosses the diagnostic boundary.
typedef StreamResolutionTrace = void Function(
  StreamResolutionPhase phase,
  StreamRuleResolutionStatus status,
  int? httpStatus,
  StreamFetchStatus? fetchStatus,
  String? code,
);

enum StreamMediaLeaseConsumeStatus {
  granted('已授予媒体租约'),
  alreadyConsumed('媒体租约已使用'),
  expired('媒体租约已过期');

  const StreamMediaLeaseConsumeStatus(this.safeMessage);

  final String safeMessage;
}

final class StreamRuleChapterSelection {
  const StreamRuleChapterSelection({
    required this.roadIndex,
    required this.episodeIndex,
  });

  final int roadIndex;
  final int episodeIndex;
}

abstract interface class StreamRuleWorkMatchIndex {
  int? selectWork(List<StreamRuleSearchItem> candidates);
}

typedef StreamRuleWorkSelector = int? Function(
  List<StreamRuleSearchItem> candidates,
);

final class StreamRuleCallbackWorkMatchIndex
    implements StreamRuleWorkMatchIndex {
  const StreamRuleCallbackWorkMatchIndex(this._select);

  final StreamRuleWorkSelector _select;

  @override
  int? selectWork(List<StreamRuleSearchItem> candidates) => _select(candidates);
}

final class StreamRuleHttpResult {
  const StreamRuleHttpResult._(this.status, this.response, this.statusCode, [this.blockCode]);
  final String? blockCode;

  const StreamRuleHttpResult.success(StreamRuleTransportResponse response)
    : this._(StreamFetchStatus.ok, response, null);

  const StreamRuleHttpResult.failure(
    StreamFetchStatus status, {
    int? statusCode,
    String? blockCode,
  }) : this._(status, null, statusCode, blockCode);

  final StreamFetchStatus status;
  final StreamRuleTransportResponse? response;
  final int? statusCode;

  bool get ok => status == StreamFetchStatus.ok && response != null;
}

abstract interface class StreamRuleHttpClient {
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  });
}

/// Bridges R1 request models to R2's restricted HTTPS transport. R2 remains
/// responsible for allowlists, DNS pinning, redirects, limits and timeouts.
final class StreamTransportRuleHttpClient implements StreamRuleHttpClient {
  const StreamTransportRuleHttpClient(this._transport);

  final StreamTransport _transport;
  static final sessionResponses = Expando<bool>();

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    final StreamFetchResult result;
    try {
      if (request.method == 'GET') {
        result = await _transport.get(
          request.uri,
          headers: request.headers,
          cancellation: cancellation,
        );
      } else if (request.method == 'POST') {
        final body = request.bodyText;
        result = await _transport.postBody(
          uri: request.uri,
          body: body,
          contentType: body == null ? '' : _contentTypeFor(request.headers, body),
          headers: request.headers,
          cancellation: cancellation,
        );
      } else {
        return const StreamRuleHttpResult.failure(
          StreamFetchStatus.invalidRequest,
        );
      }
    } catch (error) {
      return ruleHttpException(error);
    }
    if (!result.ok || result.response == null) {
      return StreamRuleHttpResult.failure(
        result.status,
        statusCode: result.statusCode,
        blockCode: result.blockCode,
      );
    }
    final response = result.response!;
    final page = StreamRuleTransportResponse(
        statusCode: response.statusCode,
        bodyText: response.text,
        headers: {
          for (final header in response.headers.entries)
            if (header.key.toLowerCase() != 'set-cookie') header.key: header.value,
        },
        finalUri: response.uri,
    );
    if (_transport.ruleRoute?.usedSession == true) sessionResponses[page] = true;
    return StreamRuleHttpResult.success(page);
  }

  static String _contentTypeFor(Map<String, String> headers, String bodyText) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type') {
        return entry.value.trim();
      }
    }
    final trimmed = bodyText.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      return 'application/json; charset=utf-8';
    }
    return 'application/x-www-form-urlencoded; charset=utf-8';
  }
}

final class StreamMediaLeaseGrant {
  const StreamMediaLeaseGrant._({
    required this.mediaUri,
    required this.alternatives,
    required this.kind,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this.expiresAt,
    required this.headers,
  });

  Iterable<StreamMediaLeaseGrant> get candidates sync* {
    yield this;
    final seen = {mediaUri};
    for (final option in alternatives) {
      final uri = option.mediaUri;
      if (!option.found || uri == null || !seen.add(uri)) continue;
      yield StreamMediaLeaseGrant._(
        mediaUri: uri,
        kind: option.mediaKind!,
        headers: option.headers,
        workName: workName,
        roadName: roadName,
        chapterName: chapterName,
        expiresAt: expiresAt,
        alternatives: const [],
      );
    }
  }

  final Uri mediaUri;
  final List<WebViewSniffResult> alternatives;
  final StreamMediaKind kind;
  final String workName;
  final String roadName;
  final String chapterName;
  final DateTime expiresAt;
  final Map<String, String> headers;

  @override
  String toString() =>
      'StreamMediaLeaseGrant(kind: ${kind.name}, expiresAt: $expiresAt)';
}

final class StreamMediaLeaseConsumption {
  const StreamMediaLeaseConsumption._(this.status, this.grant);

  final StreamMediaLeaseConsumeStatus status;
  final StreamMediaLeaseGrant? grant;

  bool get granted =>
      status == StreamMediaLeaseConsumeStatus.granted && grant != null;

  @override
  String toString() => 'StreamMediaLeaseConsumption(${status.name})';
}

/// Short-lived single-consume lease. The media URI is only released once by
/// [consume]; late or repeated consumption fails closed.
final class StreamRuleMediaLease {
  StreamRuleMediaLease._({
    required this._mediaUri,
    required this._alternatives,
    required this.kind,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this._headers,
    required this.createdAt,
    required this.expiresAt,
    required this._clock,
  });
  final List<WebViewSniffResult> _alternatives;

  final Uri _mediaUri;
  final Map<String, String> _headers;
  final DateTime Function() _clock;
  final StreamMediaKind kind;
  final String workName;
  final String roadName;
  final String chapterName;
  final DateTime createdAt;
  final DateTime expiresAt;
  bool _consumed = false;

  bool get consumed => _consumed;

  bool get isExpired => !_clock().isBefore(expiresAt);

  bool get isValid => !_consumed && !isExpired;

  StreamMediaLeaseConsumption consume() {
    if (_consumed) {
      return const StreamMediaLeaseConsumption._(
        StreamMediaLeaseConsumeStatus.alreadyConsumed,
        null,
      );
    }
    if (!_clock().isBefore(expiresAt)) {
      return const StreamMediaLeaseConsumption._(
        StreamMediaLeaseConsumeStatus.expired,
        null,
      );
    }
    _consumed = true;
    return StreamMediaLeaseConsumption._(
      StreamMediaLeaseConsumeStatus.granted,
      StreamMediaLeaseGrant._(
        mediaUri: _mediaUri,
        alternatives: _alternatives,
        kind: kind,
        workName: workName,
        roadName: roadName,
        chapterName: chapterName,
        expiresAt: expiresAt,
        headers: _headers,
      ),
    );
  }

  @override
  String toString() =>
      'StreamRuleMediaLease(kind: ${kind.name}, consumed: $_consumed, '
      'expired: $isExpired)';
}

final class StreamRuleResolutionResult {
  const StreamRuleResolutionResult._({
    required this.status,
    required this.safeMessage,
    this.fetchStatus,
    this.httpStatusCode,
    this.diagnosticCode,
    this.lease,
    this.afterLeaseRejection,
  });

  final StreamResolutionMode? afterLeaseRejection;
  final StreamRuleResolutionStatus status;
  final String safeMessage;
  final StreamFetchStatus? fetchStatus;
  final int? httpStatusCode;
  final String? diagnosticCode;
  final StreamRuleMediaLease? lease;

  bool get ok => status == StreamRuleResolutionStatus.ok && lease != null;

  @override
  String toString() => 'StreamRuleResolutionResult(${status.name})';
}

StreamRuleResolutionResult resolutionFailure(
  StreamRuleResolutionStatus status, {
  StreamFetchStatus? fetchStatus,
  int? httpStatusCode,
  String? diagnosticCode,
}) => StreamRuleResolutionResult._(
  status: status,
  safeMessage: fetchStatus?.safeMessage ?? status.safeMessage,
  fetchStatus: fetchStatus,
  httpStatusCode: httpStatusCode,
  diagnosticCode: diagnosticCode,
);

StreamRuleResolutionResult resolutionSuccess({
  required Uri mediaUri,
  required List<WebViewSniffResult> alternatives,
  required StreamMediaKind kind,
  required String workName,
  required String roadName,
  required String chapterName,
  required Map<String, String> headers,
  required DateTime createdAt,
  required DateTime expiresAt,
  required DateTime Function() clock,
  required StreamResolutionMode? afterLeaseRejection,
}) {
  final lease = StreamRuleMediaLease._(
    mediaUri: mediaUri,
    alternatives: alternatives,
    kind: kind,
    workName: workName,
    roadName: roadName,
    chapterName: chapterName,
    headers: headers,
    createdAt: createdAt,
    expiresAt: expiresAt,
    clock: clock,
  );
  return StreamRuleResolutionResult._(
    status: StreamRuleResolutionStatus.ok,
    safeMessage: StreamRuleResolutionStatus.ok.safeMessage,
    lease: lease,
    afterLeaseRejection: afterLeaseRejection,
  );
}

StreamRuleHttpResult ruleHttpException(Object error) => StreamRuleHttpResult.failure(
  error is TlsException ? StreamFetchStatus.tlsError : StreamFetchStatus.protocolError,
);

Set<String> normalizeApprovedHosts(Iterable<String> hosts) {
  final normalized = <String>{};
  for (final raw in hosts) {
    final host = raw.trim().toLowerCase();
    if (host.isEmpty ||
        host.length > 253 ||
        host.contains('/') ||
        host.contains('\\') ||
        host.contains('@') ||
        host.contains(' ') ||
        host.endsWith('.')) {
      throw ArgumentError.value(raw, 'approvedHosts');
    }
    if (!host.contains(':')) {
      final labels = host.split('.');
      final labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
      if (labels.any((label) => !labelPattern.hasMatch(label))) {
        throw ArgumentError.value(raw, 'approvedHosts');
      }
    }
    normalized.add(host);
  }
  return Set<String>.unmodifiable(normalized);
}

// The round only retains a digest of what the WebView actually receives.
String browserPageKey(Uri page, String method, Map<String, String> grantHeaders) {
  final headers = sanitizeWebViewSniffHeaders(grantHeaders);
  final parts = [page.normalizePath().toString(), method, headers['Referer'], headers['User-Agent']];
  return sha256.convert(utf8.encode(jsonEncode(parts))).toString();
}

StreamFetchStatus? validateRuleOutbound(
  StreamRuleTransportRequest request, Set<String> approvedHosts, Set<String> playHosts,
) {
  if (request.method != 'GET' && request.method != 'POST') return StreamFetchStatus.invalidRequest;
  final uri = request.uri;
  if (uri.scheme != 'http' && uri.scheme != 'https') return StreamFetchStatus.schemeNotAllowed;
  if (uri.hasFragment || uri.userInfo.isNotEmpty || !StreamRuleUrlGuard.isSafeUri(uri)) {
    return StreamFetchStatus.invalidRequest;
  }
  final host = uri.host.toLowerCase();
  final declared = request.stage == StreamRuleStageKind.play &&
      uri.scheme == 'https' && playHosts.contains(host);
  if (host.endsWith('.') || (!approvedHosts.contains(host) && !declared)) {
    return StreamFetchStatus.hostNotAllowed;
  }
  try {
    final headers = request.headers;
    for (final entry in headers.entries) {
      if (entry.key == 'Content-Type' && headers is StageHeaders && headers.generatedMultipart) {
        if (!headers.matchesMultipart(request)) return StreamFetchStatus.blockedHeader;
        continue;
      }
      StreamRuleSafety.validateHeader(entry.key, entry.value);
    }
  } on StreamRuleFormatException {
    return StreamFetchStatus.blockedHeader;
  }
  return null;
}

/// Both directory and play HTTP operations cancel only their own hop on
/// timeout. The parent token remains usable for a different road.
Future<StreamRuleHttpResult> fetchRuleHttp(
  StreamRuleHttpClient client, StreamRuleTransportRequest request,
  StreamRequestCancellation parent, Duration timeout,
) async {
  if (parent.isCancelled) return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
  final local = StreamRequestCancellation();
  final completer = Completer<StreamRuleHttpResult>();
  void stop(StreamFetchStatus reason) {
    if (completer.isCompleted) return;
    completer.complete(StreamRuleHttpResult.failure(reason));
    local.cancel();
  }
  final detach = parent.addListener(() => stop(StreamFetchStatus.cancelled));
  final timer = Timer(timeout, () => stop(StreamFetchStatus.timeout));
  try {
    unawaited(Future.sync(() => client.send(request, cancellation: local)).then<void>(
      (result) {
        if (!completer.isCompleted) completer.complete(result);
      },
      onError: (Object error) {
        if (!completer.isCompleted) completer.complete(ruleHttpException(error));
      },
    ));
    return await completer.future;
  } finally {
    timer.cancel();
    detach();
  }
}

bool fallbackHttpStatus(int? status) =>
    const {403, 429, 503, 520, 521, 522, 525}.contains(status);
