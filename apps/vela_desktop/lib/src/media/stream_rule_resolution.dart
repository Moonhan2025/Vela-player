import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';
import 'webview_media_sniffer.dart';

export 'stream_rule_adapter.dart' show StreamMediaKind;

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
  transportFailure('请求失败'),
  cancelled('请求已取消'),
  timeout('请求超时');

  const StreamRuleResolutionStatus(this.safeMessage);

  final String safeMessage;
}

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

typedef StreamRuleWorkSelector =
    int? Function(List<StreamRuleSearchItem> candidates);

final class StreamRuleCallbackWorkMatchIndex implements StreamRuleWorkMatchIndex {
  const StreamRuleCallbackWorkMatchIndex(this._select);

  final StreamRuleWorkSelector _select;

  @override
  int? selectWork(List<StreamRuleSearchItem> candidates) => _select(candidates);
}

final class StreamRuleHttpResult {
  const StreamRuleHttpResult._(this.status, this.response, this.statusCode);

  const StreamRuleHttpResult.success(StreamRuleTransportResponse response)
    : this._(StreamFetchStatus.ok, response, null);

  const StreamRuleHttpResult.failure(StreamFetchStatus status, {int? statusCode})
    : this._(status, null, statusCode);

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
        final bodyText = request.bodyText;
        if (bodyText == null) {
          result = await _transport.postTemplate(
            uri: request.uri,
            bodyTemplate: '{{_empty}}',
            variables: const <String, String>{'_empty': ''},
            contentType: 'application/x-www-form-urlencoded; charset=utf-8',
            headers: request.headers,
            cancellation: cancellation,
          );
        } else {
          if (bodyText.contains('{{')) {
            return const StreamRuleHttpResult.failure(
              StreamFetchStatus.blockedPostTemplate,
            );
          }
          result = await _transport.postTemplate(
            uri: request.uri,
            bodyTemplate: bodyText,
            variables: const <String, String>{},
            contentType: _contentTypeFor(request.headers, bodyText),
            headers: request.headers,
            cancellation: cancellation,
          );
        }
      } else {
        return const StreamRuleHttpResult.failure(
          StreamFetchStatus.invalidRequest,
        );
      }
    } catch (_) {
      return const StreamRuleHttpResult.failure(
        StreamFetchStatus.protocolError,
      );
    }
    if (!result.ok || result.response == null) {
      return StreamRuleHttpResult.failure(
        result.status,
        statusCode: result.statusCode,
      );
    }
    final response = result.response!;
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: response.statusCode,
        bodyText: response.text,
        headers: response.headers,
        finalUri: response.uri,
      ),
    );
  }

  static String _contentTypeFor(
    Map<String, String> headers,
    String bodyText,
  ) {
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
    required this.kind,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this.expiresAt,
    required this.headers,
  });

  final Uri mediaUri;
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
    required this.kind,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this._headers,
    required this.createdAt,
    required this.expiresAt,
    required this._clock,
  });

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
  });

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

final class StreamRuleResolver {
  StreamRuleResolver({
    required this._transport,
    required Iterable<String> approvedHosts,
    this._adapter = const StreamRuleAdapter(),
    Duration requestTimeout = const Duration(seconds: 8),
    Duration leaseTtl = const Duration(seconds: 30),
    int maxPageBytes = 2 * 1024 * 1024,
    DateTime Function()? clock,
    this._webViewSniffer,
    this._webViewTimeout = const Duration(seconds: 90),
    this._onWebViewChallengeRequired,
  }) : _approvedHosts = _normalizeApprovedHosts(approvedHosts),
       _requestTimeout = requestTimeout,
       _leaseTtl = leaseTtl,
       _maxPageBytes = maxPageBytes,
       _clock = clock ?? DateTime.now {
    if (requestTimeout <= Duration.zero) {
      throw ArgumentError.value(requestTimeout, 'requestTimeout');
    }
    if (leaseTtl <= Duration.zero) {
      throw ArgumentError.value(leaseTtl, 'leaseTtl');
    }
    if (maxPageBytes <= 0) {
      throw ArgumentError.value(maxPageBytes, 'maxPageBytes');
    }
    if (_webViewTimeout <= Duration.zero) {
      throw ArgumentError.value(_webViewTimeout, 'webViewTimeout');
    }
  }

  factory StreamRuleResolver.forTransport(
    StreamTransport transport, {
    StreamRuleAdapter adapter = const StreamRuleAdapter(),
    Duration requestTimeout = const Duration(seconds: 8),
    Duration leaseTtl = const Duration(seconds: 30),
    int maxPageBytes = 2 * 1024 * 1024,
    DateTime Function()? clock,
    StreamWebViewSniffer? webViewSniffer,
    Duration webViewTimeout = const Duration(seconds: 90),
    WebViewChallengeCallback? onWebViewChallengeRequired,
  }) => StreamRuleResolver(
    transport: StreamTransportRuleHttpClient(transport),
    approvedHosts: transport.allowedHosts,
    adapter: adapter,
    requestTimeout: requestTimeout,
    leaseTtl: leaseTtl,
    maxPageBytes: maxPageBytes,
    clock: clock,
    webViewSniffer: webViewSniffer,
    webViewTimeout: webViewTimeout,
    onWebViewChallengeRequired: onWebViewChallengeRequired,
  );

  final StreamRuleHttpClient _transport;
  final Set<String> _approvedHosts;
  final StreamRuleAdapter _adapter;
  final Duration _requestTimeout;
  final Duration _leaseTtl;
  final int _maxPageBytes;
  final DateTime Function() _clock;
  final StreamWebViewSniffer? _webViewSniffer;
  final Duration _webViewTimeout;
  final WebViewChallengeCallback? _onWebViewChallengeRequired;
  static int _webViewSessionCounter = 0;

  String _nextWebViewSessionId(CompiledStreamRule rule) {
    final sanitized = rule.document.id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final prefix = sanitized.length > 48 ? sanitized.substring(0, 48) : sanitized;
    final seq = ++_webViewSessionCounter;
    return 'vw-$seq-${prefix.isEmpty ? 'rule' : prefix}';
  }

  static Set<String> _normalizeApprovedHosts(Iterable<String> hosts) {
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
        final labelPattern = RegExp(
          r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
        );
        if (labels.any((label) => !labelPattern.hasMatch(label))) {
          throw ArgumentError.value(raw, 'approvedHosts');
        }
      }
      normalized.add(host);
    }
    return Set<String>.unmodifiable(normalized);
  }

  Future<StreamRuleResolutionResult> resolve({
    required CompiledStreamRule rule,
    required String keyword,
    required StreamRuleWorkMatchIndex workMatchIndex,
    required StreamRuleChapterSelection chapterSelection,
    StreamRequestCancellation? cancellation,
    bool forceWebViewSniff = false,
    StreamRuleSearchItem? preloadedWorkItem,
    List<StreamRuleChapterRoad>? preloadedChapterRoads,
  }) {
    if (cancellation?.isCancelled ?? false) {
      return Future<StreamRuleResolutionResult>.value(
        _failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
        ),
      );
    }
    if (!rule.compatible ||
        (!rule.playReady && !rule.requiresWebview) ||
        !rule.stages.containsKey(StreamRuleStageKind.search) ||
        !rule.stages.containsKey(StreamRuleStageKind.chapter)) {
      return Future<StreamRuleResolutionResult>.value(
        _failure(StreamRuleResolutionStatus.invalidRule),
      );
    }
    final internalCancel = StreamRequestCancellation();
    if (cancellation != null) {
      unawaited(cancellation.whenCancelled.then((_) => internalCancel.cancel()));
    }
    return _ResolutionRun(
      resolver: this,
      rule: rule,
      keyword: keyword,
      workMatchIndex: workMatchIndex,
      chapterSelection: chapterSelection,
      cancel: internalCancel,
      forceWebViewSniff: forceWebViewSniff,
      preloadedWorkItem: preloadedWorkItem,
      preloadedChapterRoads: preloadedChapterRoads,
    ).execute();
  }

  StreamRuleResolutionResult _failure(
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
}

final RegExp _benignHtmlDoctype = RegExp(
  r'^(?:\uFEFF)?\s*<!doctype\s+html\s*>',
  caseSensitive: false,
);

StreamRuleTransportResponse _ruleParserResponse(
  StreamRuleTransportResponse response,
) {
  final match = _benignHtmlDoctype.firstMatch(response.bodyText);
  if (match == null) return response;
  final body = response.bodyText;
  return StreamRuleTransportResponse(
    statusCode: response.statusCode,
    bodyText: body.substring(0, match.start) + body.substring(match.end),
    headers: response.headers,
    finalUri: response.finalUri,
  );
}

const List<String> _challengeMarkers = <String>[
  'just a moment',
  'checking your browser',
  'cf-chl',
  'challenge-platform',
  'captcha',
  'g-recaptcha',
  'h-captcha',
  'verify you are human',
  '人机验证',
  '安全验证',
  '访问验证',
  '请完成验证',
];

final class _FetchOutcome {
  const _FetchOutcome._({this.response, this.failure});

  final StreamRuleTransportResponse? response;
  final StreamRuleResolutionResult? failure;

  bool get ok => failure == null && response != null;
}

final class _MediaCandidate {
  const _MediaCandidate({required this.uri, required this.kind});

  final Uri uri;
  final StreamMediaKind kind;
}

final class _MediaValidation {
  const _MediaValidation._({this.candidate, this.unsafe = false});

  const _MediaValidation.valid(_MediaCandidate candidate)
    : this._(candidate: candidate);

  const _MediaValidation.unsupported() : this._();

  const _MediaValidation.unsafe() : this._(unsafe: true);

  final _MediaCandidate? candidate;
  final bool unsafe;
}

final class _StaticMediaTag {
  const _StaticMediaTag({required this.src, this.type});

  final String src;
  final String? type;
}

final class _WebViewSniffOutcome {
  const _WebViewSniffOutcome._({this.candidate, this.headers, this.failure});

  const _WebViewSniffOutcome.success(
    _MediaCandidate candidate,
    Map<String, String> headers,
  ) : this._(candidate: candidate, headers: headers);

  const _WebViewSniffOutcome.failure(StreamRuleResolutionResult failure)
    : this._(failure: failure);

  final _MediaCandidate? candidate;
  final Map<String, String>? headers;
  final StreamRuleResolutionResult? failure;

  bool get ok => candidate != null && failure == null;
}

final class StreamRulePageCaptureResult {
  const StreamRulePageCaptureResult._({
    this.response,
    this.status,
    this.fetchStatus,
    this.diagnosticCode,
  });

  const StreamRulePageCaptureResult.success(StreamRuleTransportResponse response)
    : this._(response: response);

  const StreamRulePageCaptureResult.failure(
    StreamRuleResolutionStatus status, {
    StreamFetchStatus? fetchStatus,
    String? diagnosticCode,
  }) : this._(
         status: status,
         fetchStatus: fetchStatus,
         diagnosticCode: diagnosticCode,
       );

  final StreamRuleTransportResponse? response;
  final StreamRuleResolutionStatus? status;
  final StreamFetchStatus? fetchStatus;
  final String? diagnosticCode;

  bool get ok => response != null;
}

int _pageCaptureSessionCounter = 0;

String nextPageCaptureSessionId(CompiledStreamRule rule) {
  final sanitized = rule.document.id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  final prefix = sanitized.length > 48 ? sanitized.substring(0, 48) : sanitized;
  final seq = ++_pageCaptureSessionCounter;
  return 'vp-$seq-${prefix.isEmpty ? 'rule' : prefix}';
}

Future<StreamRulePageCaptureResult> captureStreamRulePage({
  required StreamWebViewSniffer? sniffer,
  required Uri url,
  required Set<String> approvedHosts,
  required bool preferText,
  required Map<String, String> headers,
  required Duration timeout,
  required StreamRequestCancellation cancel,
  required String sessionId,
  WebViewChallengeCallback? onChallengeRequired,
}) async {
  if (cancel.isCancelled) {
    return const StreamRulePageCaptureResult.failure(
      StreamRuleResolutionStatus.cancelled,
      fetchStatus: StreamFetchStatus.cancelled,
    );
  }
  final scheme = url.scheme.toLowerCase();
  final host = url.host.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') ||
      host.endsWith('.') ||
      !approvedHosts.contains(host) ||
      url.userInfo.isNotEmpty ||
      url.hasFragment ||
      !StreamRuleUrlGuard.isSafeUri(url)) {
    return const StreamRulePageCaptureResult.failure(
      StreamRuleResolutionStatus.transportFailure,
      fetchStatus: StreamFetchStatus.invalidRequest,
      diagnosticCode: 'invalid_page_url',
    );
  }
  if (sniffer == null) {
    return const StreamRulePageCaptureResult.failure(
      StreamRuleResolutionStatus.transportFailure,
      diagnosticCode: kWebViewRuntimeMissingErrorCode,
    );
  }
  final request = WebViewPageRequest(
    sessionId: sessionId,
    url: url,
    headers: headers,
    timeoutMs: timeout.inMilliseconds,
    interactiveChallengeAllowed: true,
  );
  final completer = Completer<StreamRulePageCaptureResult>();
  StreamSubscription<WebViewChallengeEvent>? challengeSubscription;
  StreamSubscription<String>? closedSubscription;
  Timer? timeoutTimer;

  void disposeListeners() {
    final challenge = challengeSubscription;
    final closed = closedSubscription;
    challengeSubscription = null;
    closedSubscription = null;
    if (challenge != null) unawaited(challenge.cancel());
    if (closed != null) unawaited(closed.cancel());
    timeoutTimer?.cancel();
    timeoutTimer = null;
  }

  void cancelRemote() {
    unawaited(() async {
      try {
        await sniffer.cancelSession(sessionId);
      } catch (_) {}
    }());
  }

  void completeWith(StreamRulePageCaptureResult outcome) {
    if (completer.isCompleted) return;
    disposeListeners();
    completer.complete(outcome);
  }

  challengeSubscription = sniffer.challengeRequired.listen(
    (event) {
      if (event.sessionId != sessionId || completer.isCompleted) return;
      final callback = onChallengeRequired;
      if (callback != null) {
        unawaited(() async {
          try {
            await callback(event);
          } catch (_) {}
        }());
      } else {
        unawaited(() async {
          try {
            await sniffer.showChallengeWindow(sessionId);
          } catch (_) {}
        }());
      }
    },
    onError: (Object _) {},
  );
  closedSubscription = sniffer.challengeWindowClosed.listen(
    (closedSessionId) {
      if (closedSessionId != sessionId || completer.isCompleted) return;
      cancelRemote();
      completeWith(
        const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
          diagnosticCode: 'challenge_window_closed',
        ),
      );
    },
    onError: (Object _) {},
  );
  timeoutTimer = Timer(timeout, () {
    if (completer.isCompleted) return;
    cancelRemote();
    completeWith(
      const StreamRulePageCaptureResult.failure(
        StreamRuleResolutionStatus.timeout,
        fetchStatus: StreamFetchStatus.timeout,
        diagnosticCode: 'webview_timeout',
      ),
    );
  });
  unawaited(
    cancel.whenCancelled.then((_) {
      if (completer.isCompleted) return;
      cancelRemote();
      completeWith(
        const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
        ),
      );
    }),
  );
  unawaited(() async {
    try {
      final result = await sniffer.capturePage(request);
      if (completer.isCompleted) return;
      if (cancel.isCancelled) {
        cancelRemote();
        completeWith(
          const StreamRulePageCaptureResult.failure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
          ),
        );
        return;
      }
      if (result.ok) {
        final html = (result.html ?? '').trim();
        final text = (result.text ?? '').trim();
        final body = preferText && text.isNotEmpty
            ? text
            : (html.isNotEmpty ? html : text);
        if (body.isEmpty) {
          cancelRemote();
          completeWith(
            const StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.parseFailed,
              diagnosticCode: 'webview_empty_page',
            ),
          );
          return;
        }
        if (_looksLikeChallenge(const <String, String>{}, body)) {
          cancelRemote();
          completeWith(
            const StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.challengeDetected,
              diagnosticCode: 'challenge_detected',
            ),
          );
          return;
        }
        Uri? finalUri;
        final rawFinal = result.finalUrl;
        if (rawFinal != null &&
            (rawFinal.scheme.toLowerCase() == 'http' ||
                rawFinal.scheme.toLowerCase() == 'https') &&
            !rawFinal.hasFragment &&
            rawFinal.userInfo.isEmpty &&
            approvedHosts.contains(rawFinal.host.toLowerCase()) &&
            StreamRuleUrlGuard.isSafeUri(rawFinal)) {
          finalUri = rawFinal;
        }
        completeWith(
          StreamRulePageCaptureResult.success(
            StreamRuleTransportResponse(
              statusCode: 200,
              bodyText: body,
              headers: const <String, String>{},
              finalUri: finalUri,
            ),
          ),
        );
        return;
      }
      final code = result.errorCode ?? 'no_media';
      final mapped = switch (code) {
        'cancelled' => const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
        ),
        'timeout' => const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.timeout,
          fetchStatus: StreamFetchStatus.timeout,
          diagnosticCode: 'webview_timeout',
        ),
        'challenge_detected' => const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.challengeDetected,
          diagnosticCode: 'challenge_detected',
        ),
        'site_blocked' => const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.siteBlocked,
          diagnosticCode: 'site_blocked',
        ),
        'challenge_window_closed' => const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
          diagnosticCode: 'challenge_window_closed',
        ),
        kWebViewRuntimeMissingErrorCode =>
          const StreamRulePageCaptureResult.failure(
            StreamRuleResolutionStatus.transportFailure,
            diagnosticCode: kWebViewRuntimeMissingErrorCode,
          ),
        _ => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.transportFailure,
          diagnosticCode: code,
        ),
      };
      if (!mapped.ok) cancelRemote();
      completeWith(mapped);
    } catch (_) {
      if (completer.isCompleted) return;
      cancelRemote();
      completeWith(
        const StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.transportFailure,
          diagnosticCode: 'webview_page_failed',
        ),
      );
    }
  }());
  return completer.future;
}

final class _ResolutionRun {
  _ResolutionRun({
    required this.resolver,
    required this.rule,
    required this.keyword,
    required this.workMatchIndex,
    required this.chapterSelection,
    required this.cancel,
    this.forceWebViewSniff = false,
    this.preloadedWorkItem,
    this.preloadedChapterRoads,
  });

  final StreamRuleResolver resolver;
  final CompiledStreamRule rule;
  final String keyword;
  final StreamRuleWorkMatchIndex workMatchIndex;
  final StreamRuleChapterSelection chapterSelection;
  final StreamRequestCancellation cancel;
  final bool forceWebViewSniff;
  final StreamRuleSearchItem? preloadedWorkItem;
  final List<StreamRuleChapterRoad>? preloadedChapterRoads;

  bool get _cancelled => cancel.isCancelled;

  bool get _canUseWebView =>
      rule.requiresWebview || resolver._webViewSniffer != null;

  StreamRuleResolutionResult _cancelledFailure() => resolver._failure(
    StreamRuleResolutionStatus.cancelled,
    fetchStatus: StreamFetchStatus.cancelled,
  );

  StreamRuleResolutionResult _failure(StreamRuleResolutionStatus status) =>
      resolver._failure(status);

  Future<StreamRuleResolutionResult> execute() async {
    final adapter = resolver._adapter;

    final preloadedWork = preloadedWorkItem;
    final StreamRuleSearchItem selected;
    if (preloadedWork != null &&
        (((preloadedWork.source ?? '').trim().isNotEmpty) ||
            preloadedWork.url != null)) {
      selected = preloadedWork;
    } else {
      final StreamRuleTransportRequest searchRequest;
      try {
        searchRequest = adapter.buildSearchRequest(rule, keyword: keyword);
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      final searchOutcome = await _fetchStage(
        searchRequest,
        responseFormat:
            rule.stages[StreamRuleStageKind.search]?.responseFormat ??
            StreamRuleResponseFormat.xpath,
      );
      if (!searchOutcome.ok) return searchOutcome.failure!;
      final searchResponse = searchOutcome.response!;
      final searchStatusFailure = _checkHttpStatus(searchResponse.statusCode);
      if (searchStatusFailure != null) return searchStatusFailure;
      if (_cancelled) return _cancelledFailure();

      var searchItems = <StreamRuleSearchItem>[];
      try {
        searchItems = adapter.parseSearchResponse(
          rule,
          _ruleParserResponse(searchResponse),
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (searchItems.isEmpty && rule.requiresWebview) {
        final captured = await _captureStagePage(
          searchRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.search]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
        final capturedResponse = captured.response;
        if (captured.ok &&
            capturedResponse != null &&
            capturedResponse.statusCode >= 200 &&
            capturedResponse.statusCode < 300) {
          try {
            final reparsed = adapter.parseSearchResponse(
              rule,
              _ruleParserResponse(capturedResponse),
            );
            if (reparsed.isNotEmpty) searchItems = reparsed;
          } catch (_) {}
        }
      }
      if (searchItems.isEmpty) {
        return _failure(StreamRuleResolutionStatus.noWorkMatch);
      }

      int? matchedIndex;
      try {
        matchedIndex = workMatchIndex.selectWork(
          List<StreamRuleSearchItem>.unmodifiable(searchItems),
        );
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.noWorkMatch);
      }
      if (matchedIndex == null ||
          matchedIndex < 0 ||
          matchedIndex >= searchItems.length) {
        return _failure(StreamRuleResolutionStatus.noWorkMatch);
      }
      selected = searchItems[matchedIndex];
      if (((selected.source ?? '').trim().isEmpty) && selected.url == null) {
        return _failure(StreamRuleResolutionStatus.noWorkMatch);
      }
    }
    if (_cancelled) return _cancelledFailure();

    final preloadedRoads = preloadedChapterRoads;
    var roads = <StreamRuleChapterRoad>[];
    if (preloadedRoads != null && preloadedRoads.isNotEmpty) {
      roads = preloadedRoads;
    } else {
      final StreamRuleTransportRequest chapterRequest;
      try {
        chapterRequest = adapter.buildChapterRequest(
          rule,
          source: selected.source,
          detailUrl: selected.url,
          keyword: keyword,
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      final chapterOutcome = await _fetchStage(
        chapterRequest,
        responseFormat:
            rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
            StreamRuleResponseFormat.xpath,
      );
      if (!chapterOutcome.ok) return chapterOutcome.failure!;
      final chapterResponse = chapterOutcome.response!;
      final chapterStatusFailure = _checkHttpStatus(chapterResponse.statusCode);
      if (chapterStatusFailure != null) return chapterStatusFailure;
      if (_cancelled) return _cancelledFailure();

      try {
        roads = adapter.parseChapterRoadsResponse(
          rule,
          _ruleParserResponse(chapterResponse),
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (roads.isEmpty && rule.requiresWebview) {
        final captured = await _captureStagePage(
          chapterRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
        final capturedResponse = captured.response;
        if (captured.ok &&
            capturedResponse != null &&
            capturedResponse.statusCode >= 200 &&
            capturedResponse.statusCode < 300) {
          try {
            final reparsed = adapter.parseChapterRoadsResponse(
              rule,
              _ruleParserResponse(capturedResponse),
            );
            if (reparsed.isNotEmpty) roads = reparsed;
          } catch (_) {}
        }
      }
    }
    if (roads.isEmpty) {
      return _failure(StreamRuleResolutionStatus.noChapters);
    }
    if (chapterSelection.roadIndex < 0 ||
        chapterSelection.episodeIndex < 0 ||
        chapterSelection.roadIndex >= roads.length) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final road = roads[chapterSelection.roadIndex];
    if (chapterSelection.episodeIndex >= road.episodes.length) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final chapter = road.episodes[chapterSelection.episodeIndex];

    final playStage = rule.stages[StreamRuleStageKind.play];
    final chapterStage = rule.stages[StreamRuleStageKind.chapter];
    var declarativeLines = false;
    StreamRuleTransportRequest pageRequest;
    if (playStage != null) {
      try {
        if (playStage.listPlan == null && playStage.fieldPlans.isEmpty) {
          pageRequest = adapter.buildEpisodePageRequest(
            rule,
            source: selected.source ?? selected.id ?? '',
            chapter: chapter,
          );
        } else {
          declarativeLines = true;
          pageRequest = adapter.buildRequest(
            rule,
            StreamRuleStageKind.play,
            _playVariables(selected, road, chapter),
          );
        }
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
    } else {
      final layout = chapterStage?.chapterConfig?.layout;
      final pageFromChapterUrl =
          layout == null ||
          layout == StreamRuleChapterLayout.itemList ||
          layout == StreamRuleChapterLayout.xpathRoads;
      if (!pageFromChapterUrl || chapter.url == null) {
        return _failure(StreamRuleResolutionStatus.invalidRule);
      }
      pageRequest = StreamRuleTransportRequest(
        stage: StreamRuleStageKind.play,
        format: StreamRuleRequestFormat.xpath,
        method: 'GET',
        uri: chapter.url!,
        headers: Map<String, String>.unmodifiable(
          chapterStage?.headers ??
              rule.stages[StreamRuleStageKind.search]?.headers ??
              const <String, String>{},
        ),
      );
    }

    final skipPageFetch =
        rule.requiresWebview &&
        _canUseWebView &&
        resolver._webViewSniffer != null &&
        (forceWebViewSniff || !declarativeLines);
    final pageOutcome = skipPageFetch
        ? const _FetchOutcome._()
        : await _fetch(pageRequest);
    StreamRuleTransportResponse? pageResponse;
    StreamRuleResolutionResult? pageFailure;
    if (!skipPageFetch) {
      if (pageOutcome.ok) {
        pageResponse = pageOutcome.response!;
        final pageStatusFailure = _checkHttpStatus(pageResponse.statusCode);
        if (pageStatusFailure != null) {
          final sniffable =
              _canUseWebView &&
              (pageResponse.statusCode == 403 ||
                  pageResponse.statusCode == 503);
          if (!sniffable) return pageStatusFailure;
          pageFailure = pageStatusFailure;
        }
      } else {
        final failure = pageOutcome.failure!;
        final sniffable =
            _canUseWebView &&
            failure.status != StreamRuleResolutionStatus.cancelled &&
            failure.status != StreamRuleResolutionStatus.timeout;
        if (!sniffable) return failure;
        pageFailure = failure;
      }
    }
    if (_cancelled) return _cancelledFailure();

    _MediaCandidate? media;
    var sawCandidate = false;
    var sawUnsafe = false;
    var mediaHeaders = _mediaGrantHeaders();
    if (pageFailure == null && !skipPageFetch) {
      if (declarativeLines) {
        final pageBody = pageResponse!;
        List<StreamRulePlayLine>? lines;
        try {
          lines = adapter.parsePlayResponse(
            rule,
            _ruleParserResponse(pageBody),
          );
        } on StreamRuleFormatException catch (error) {
          if (!(_canUseWebView && error.code == 'challenge_detected')) {
            return _ruleError(error);
          }
        } catch (_) {
          if (!_canUseWebView) {
            return _failure(StreamRuleResolutionStatus.parseFailed);
          }
        }
        if (lines != null && lines.isNotEmpty) {
          final baseUri = _mediaBaseUri(pageBody, pageRequest.uri);
          if (baseUri == null) {
            if (!_canUseWebView) {
              return _failure(StreamRuleResolutionStatus.unsafeMedia);
            }
          } else {
            for (final line in lines) {
              sawCandidate = true;
              final validation = _validateMediaUri(
                line.url.toString(),
                baseUri: baseUri,
                declaredType: null,
              );
              if (validation.candidate != null) {
                media = validation.candidate;
                break;
              }
              if (validation.unsafe) sawUnsafe = true;
            }
          }
        }
      } else {
        final pageBody = pageResponse!;
        final bodyBytes = utf8.encode(pageBody.bodyText).length;
        if (bodyBytes > resolver._maxPageBytes) {
          return resolver._failure(
            StreamRuleResolutionStatus.transportFailure,
            fetchStatus: StreamFetchStatus.responseTooLarge,
          );
        }
        final challenge = _looksLikeChallenge(
          pageBody.headers,
          pageBody.bodyText,
        );
        if (challenge && !_canUseWebView) {
          return resolver._failure(
            StreamRuleResolutionStatus.challengeDetected,
            diagnosticCode: 'challenge_detected',
          );
        }
        if (!challenge || _canUseWebView) {
          final staticTags = challenge
              ? const <_StaticMediaTag>[]
              : _extractStaticMediaTags(pageBody.bodyText);
          final tags = (!challenge && staticTags.isEmpty)
              ? _extractInlinePlayerMediaUrls(pageBody.bodyText)
              : staticTags;
          if (tags.isNotEmpty) {
            final baseUri = _mediaBaseUri(pageBody, pageRequest.uri);
            if (baseUri == null) {
              if (!_canUseWebView) {
                return _failure(StreamRuleResolutionStatus.unsafeMedia);
              }
            } else {
              for (final tag in tags) {
                sawCandidate = true;
                final validation = _validateMediaUri(
                  tag.src,
                  baseUri: baseUri,
                  declaredType: tag.type,
                );
                if (validation.candidate != null) {
                  media = validation.candidate;
                  break;
                }
                if (validation.unsafe) sawUnsafe = true;
              }
            }
          }
        }
      }
    }

    if (media == null && _canUseWebView) {
      final sniffed = await _sniffWebView(
        _pageUriForSniff(pageResponse, pageRequest),
      );
      if (sniffed.failure != null) return sniffed.failure!;
      media = sniffed.candidate;
      if (sniffed.headers != null) mediaHeaders = sniffed.headers!;
    }
    if (pageFailure != null && !_canUseWebView) return pageFailure;
    if (media == null) {
      return _failure(
        sawCandidate && sawUnsafe
            ? StreamRuleResolutionStatus.unsafeMedia
            : StreamRuleResolutionStatus.noMedia,
      );
    }
    final now = resolver._clock();
    final lease = StreamRuleMediaLease._(
      mediaUri: media.uri,
      kind: media.kind,
      workName: selected.name,
      roadName: road.name.trim().isEmpty
          ? '线路 ${road.number}'
          : road.name.trim(),
      chapterName: chapter.name,
      headers: mediaHeaders,
      createdAt: now,
      expiresAt: now.add(resolver._leaseTtl),
      clock: resolver._clock,
    );
    return StreamRuleResolutionResult._(
      status: StreamRuleResolutionStatus.ok,
      safeMessage: StreamRuleResolutionStatus.ok.safeMessage,
      lease: lease,
    );
  }

  Future<_FetchOutcome> _fetchStage(
    StreamRuleTransportRequest request, {
    required StreamRuleResponseFormat responseFormat,
  }) async {
    final initial = await _fetch(request);
    if (!_canUseWebView || !_stageBlocked(initial, request)) return initial;
    return _captureStagePage(request, responseFormat: responseFormat);
  }

  Future<_FetchOutcome> _captureStagePage(
    StreamRuleTransportRequest request, {
    required StreamRuleResponseFormat responseFormat,
  }) async {
    final capture = await captureStreamRulePage(
      sniffer: resolver._webViewSniffer,
      url: request.uri,
      approvedHosts: resolver._approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: request.headers,
      timeout: resolver._webViewTimeout,
      cancel: cancel,
      sessionId: nextPageCaptureSessionId(rule),
      onChallengeRequired: resolver._onWebViewChallengeRequired,
    );
    if (capture.ok) return _FetchOutcome._(response: capture.response!);
    return _FetchOutcome._(
      failure: resolver._failure(
        capture.status ?? StreamRuleResolutionStatus.transportFailure,
        fetchStatus: capture.fetchStatus,
        diagnosticCode: capture.diagnosticCode,
      ),
    );
  }

  static bool _isWebViewFallbackHttpStatus(int statusCode) =>
      statusCode == 403 ||
      statusCode == 429 ||
      statusCode == 503 ||
      statusCode == 520 ||
      statusCode == 521 ||
      statusCode == 522 ||
      statusCode == 525;

  bool _stageBlocked(
    _FetchOutcome outcome,
    StreamRuleTransportRequest request,
  ) {
    if (request.method.toUpperCase() != 'GET') return false;
    if (outcome.ok) {
      final response = outcome.response!;
      if (_isWebViewFallbackHttpStatus(response.statusCode)) {
        return true;
      }
      return _looksLikeChallenge(response.headers, response.bodyText);
    }
    final failure = outcome.failure;
    if (failure == null) return false;
    final statusCode = failure.httpStatusCode;
    if (statusCode != null && _isWebViewFallbackHttpStatus(statusCode)) {
      return true;
    }
    return failure.fetchStatus == StreamFetchStatus.tlsError ||
        failure.fetchStatus == StreamFetchStatus.unreachable ||
        failure.fetchStatus == StreamFetchStatus.protocolError;
  }

  Uri _pageUriForSniff(
    StreamRuleTransportResponse? response,
    StreamRuleTransportRequest request,
  ) {
    final finalUri = response?.finalUri;
    if (finalUri != null &&
        (finalUri.scheme.toLowerCase() == 'http' ||
            finalUri.scheme.toLowerCase() == 'https') &&
        !finalUri.hasFragment &&
        finalUri.userInfo.isEmpty &&
        StreamRuleUrlGuard.isSafeUri(finalUri)) {
      final host = finalUri.host.toLowerCase();
      if (!host.endsWith('.') && resolver._approvedHosts.contains(host)) {
        return finalUri;
      }
    }
    return request.uri;
  }

  Future<_WebViewSniffOutcome> _sniffWebView(Uri pageUri) async {
    if (_cancelled) {
      return _WebViewSniffOutcome.failure(_cancelledFailure());
    }
    final sniffer = resolver._webViewSniffer;
    if (sniffer == null) {
      return _WebViewSniffOutcome.failure(
        resolver._failure(
          StreamRuleResolutionStatus.transportFailure,
          diagnosticCode: kWebViewRuntimeMissingErrorCode,
        ),
      );
    }
    final sessionId = resolver._nextWebViewSessionId(rule);
    final request = WebViewSniffRequest(
      sessionId: sessionId,
      url: pageUri,
      headers: _mediaGrantHeaders(),
      timeoutMs: resolver._webViewTimeout.inMilliseconds,
      interactiveChallengeAllowed: true,
    );
    final completer = Completer<_WebViewSniffOutcome>();
    StreamSubscription<WebViewChallengeEvent>? challengeSubscription;
    StreamSubscription<String>? closedSubscription;
    Timer? timeoutTimer;

    void disposeListeners() {
      final challenge = challengeSubscription;
      final closed = closedSubscription;
      challengeSubscription = null;
      closedSubscription = null;
      if (challenge != null) unawaited(challenge.cancel());
      if (closed != null) unawaited(closed.cancel());
      timeoutTimer?.cancel();
      timeoutTimer = null;
    }

    void cancelRemote() {
      unawaited(_cancelSniffSession(sniffer, sessionId));
    }

    void completeWith(_WebViewSniffOutcome outcome) {
      if (completer.isCompleted) return;
      disposeListeners();
      completer.complete(outcome);
    }

    challengeSubscription = sniffer.challengeRequired.listen(
      (event) {
        if (event.sessionId != sessionId || completer.isCompleted) return;
        final callback = resolver._onWebViewChallengeRequired;
        if (callback != null) {
          unawaited(_invokeChallengeCallback(callback, event));
        } else {
          unawaited(_showSniffChallenge(sniffer, sessionId));
        }
      },
      onError: (Object _) {},
    );
    closedSubscription = sniffer.challengeWindowClosed.listen(
      (closedSessionId) {
        if (closedSessionId != sessionId || completer.isCompleted) return;
        cancelRemote();
        completeWith(
          _WebViewSniffOutcome.failure(
            resolver._failure(
              StreamRuleResolutionStatus.cancelled,
              fetchStatus: StreamFetchStatus.cancelled,
              diagnosticCode: 'challenge_window_closed',
            ),
          ),
        );
      },
      onError: (Object _) {},
    );
    timeoutTimer = Timer(resolver._webViewTimeout, () {
      if (completer.isCompleted) return;
      cancelRemote();
      completeWith(
        _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
            diagnosticCode: 'webview_timeout',
          ),
        ),
      );
    });
    unawaited(
      cancel.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(_WebViewSniffOutcome.failure(_cancelledFailure()));
      }),
    );
    unawaited(() async {
      try {
        final result = await sniffer.sniff(request);
        if (completer.isCompleted) return;
        if (_cancelled) {
          cancelRemote();
          completeWith(_WebViewSniffOutcome.failure(_cancelledFailure()));
          return;
        }
        final outcome = _mapSniffResult(result, pageUri);
        if (!outcome.ok) cancelRemote();
        completeWith(outcome);
      } catch (_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(
          _WebViewSniffOutcome.failure(
            resolver._failure(
              StreamRuleResolutionStatus.transportFailure,
              diagnosticCode: 'webview_sniff_failed',
            ),
          ),
        );
      }
    }());
    return completer.future;
  }

  _WebViewSniffOutcome _mapSniffResult(
    WebViewSniffResult result,
    Uri pageUri,
  ) {
    if (result.found) {
      final mediaUrl = result.mediaUrl!;
      final kind = result.mediaKind ?? classifyWebViewMediaUrl(mediaUrl);
      if (kind == null) {
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.unsafeMedia,
            diagnosticCode: 'webview_invalid_media_url',
          ),
        );
      }
      final validation = _validateMediaUri(
        mediaUrl,
        baseUri: pageUri,
        declaredType: kind == StreamMediaKind.hls
            ? 'application/vnd.apple.mpegurl'
            : 'video/mp4',
        allowMismatchedExtension: true,
      );
      if (validation.candidate == null) {
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            validation.unsafe
                ? StreamRuleResolutionStatus.unsafeMedia
                : StreamRuleResolutionStatus.noMedia,
            diagnosticCode: 'webview_invalid_media_url',
          ),
        );
      }
      return _WebViewSniffOutcome.success(
        validation.candidate!,
        _mergeMediaHeaders(result.headers),
      );
    }
    final code = result.errorCode ?? 'no_media';
    switch (code) {
      case 'cancelled':
        return _WebViewSniffOutcome.failure(_cancelledFailure());
      case 'timeout':
        final depth = result.iframeDepth;
        final timeoutCode = depth != null && depth > 0
            ? 'webview_timeout:iframe:$depth'
            : 'webview_timeout';
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
            diagnosticCode: timeoutCode,
          ),
        );
      case 'challenge_detected':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.challengeDetected,
            diagnosticCode: 'challenge_detected',
          ),
        );
      case 'site_blocked':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.siteBlocked,
            diagnosticCode: 'site_blocked',
          ),
        );
      case 'challenge_window_closed':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
            diagnosticCode: 'challenge_window_closed',
          ),
        );
      case kWebViewRuntimeMissingErrorCode:
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.transportFailure,
            diagnosticCode: kWebViewRuntimeMissingErrorCode,
          ),
        );
      case 'no_media':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.noMedia,
            diagnosticCode: 'webview_no_media',
          ),
        );
      case 'invalid_media_url':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.unsafeMedia,
            diagnosticCode: 'webview_invalid_media_url',
          ),
        );
      default:
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.transportFailure,
            diagnosticCode: code,
          ),
        );
    }
  }

  Future<void> _invokeChallengeCallback(
    WebViewChallengeCallback callback,
    WebViewChallengeEvent event,
  ) async {
    try {
      await callback(event);
    } catch (_) {}
  }

  Future<void> _showSniffChallenge(
    StreamWebViewSniffer sniffer,
    String sessionId,
  ) async {
    try {
      await sniffer.showChallengeWindow(sessionId);
    } catch (_) {}
  }

  Future<void> _cancelSniffSession(
    StreamWebViewSniffer sniffer,
    String sessionId,
  ) async {
    try {
      await sniffer.cancelSession(sessionId);
    } catch (_) {}
  }

  Map<String, String> _mergeMediaHeaders(Map<String, String> sniffHeaders) {
    final merged = Map<String, String>.from(_mediaGrantHeaders());
    for (final entry in safeWebViewResponseHeaders(sniffHeaders).entries) {
      if (entry.key.toLowerCase() == 'cookie') {
        merged['Cookie'] = entry.value;
        continue;
      }
      try {
        StreamRuleSafety.validateHeader(entry.key, entry.value);
      } on StreamRuleFormatException {
        continue;
      }
      merged[entry.key] = entry.value;
    }
    return Map<String, String>.unmodifiable(merged);
  }

  Map<String, String> _mediaGrantHeaders() {
    String? referer;
    String? userAgent;
    for (final stage in rule.stages.values) {
      for (final entry in stage.headers.entries) {
        final lower = entry.key.toLowerCase();
        if (lower == 'referer' && referer == null) referer = entry.value;
        if (lower == 'user-agent' && userAgent == null) userAgent = entry.value;
      }
    }
    final headers = <String, String>{};
    if (referer != null && referer.trim().isNotEmpty) {
      headers['Referer'] = referer;
    }
    if (userAgent != null && userAgent.trim().isNotEmpty) {
      headers['User-Agent'] = userAgent;
    }
    return Map<String, String>.unmodifiable(headers);
  }

  Map<String, String> _playVariables(
    StreamRuleSearchItem selected,
    StreamRuleChapterRoad road,
    StreamRuleChapter chapter,
  ) {
    final chapterUrl = chapter.url?.toString() ?? chapter.rawUrl ?? '';
    final rawUrl = chapter.rawUrl ?? chapterUrl;
    return <String, String>{
      'source': selected.source ?? selected.id ?? '',
      'url': chapterUrl,
      'detailUrl': chapterUrl,
      'chapterUrl': chapterUrl,
      'chapterPath': chapter.url?.path ?? '',
      'episodeUrl': rawUrl,
      'roadNumber': '${road.number}',
      'roadIndex': '${road.index}',
    };
  }

  StreamRuleResolutionResult _ruleError(StreamRuleFormatException error) {
    final code = error.code;
    final status = switch (code) {
      'challenge_detected' => StreamRuleResolutionStatus.challengeDetected,
      'http_status' => StreamRuleResolutionStatus.httpError,
      'stage_not_compiled' => StreamRuleResolutionStatus.invalidRule,
      _ => StreamRuleResolutionStatus.parseFailed,
    };
    return resolver._failure(status, diagnosticCode: code);
  }

  StreamRuleResolutionResult? _checkHttpStatus(int statusCode) {
    if (statusCode >= 200 && statusCode < 300) return null;
    return resolver._failure(
      StreamRuleResolutionStatus.httpError,
      httpStatusCode: statusCode,
    );
  }

  StreamRuleResolutionResult? _validateOutbound(
    StreamRuleTransportRequest request,
  ) {
    if (request.method != 'GET' && request.method != 'POST') {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final uri = request.uri;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.schemeNotAllowed,
      );
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri) ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !resolver._approvedHosts.contains(host)) {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.hostNotAllowed,
      );
    }
    for (final entry in request.headers.entries) {
      try {
        StreamRuleSafety.validateHeader(entry.key, entry.value);
      } on StreamRuleFormatException {
        return resolver._failure(
          StreamRuleResolutionStatus.transportFailure,
          fetchStatus: StreamFetchStatus.blockedHeader,
        );
      }
    }
    return null;
  }

  Future<_FetchOutcome> _fetch(StreamRuleTransportRequest request) {
    if (_cancelled) {
      return Future<_FetchOutcome>.value(
        _FetchOutcome._(failure: _cancelledFailure()),
      );
    }
    final validation = _validateOutbound(request);
    if (validation != null) {
      return Future<_FetchOutcome>.value(
        _FetchOutcome._(failure: validation),
      );
    }
    final completer = Completer<_FetchOutcome>();
    late final Timer timer;
    timer = Timer(resolver._requestTimeout, () {
      if (completer.isCompleted) return;
      completer.complete(
        _FetchOutcome._(
          failure: resolver._failure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
          ),
        ),
      );
      cancel.cancel();
    });
    unawaited(
      cancel.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          _FetchOutcome._(failure: _cancelledFailure()),
        );
      }),
    );
    Future<StreamRuleHttpResult>.sync(
      () => resolver._transport.send(request, cancellation: cancel),
    ).then(
      (StreamRuleHttpResult result) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(_mapHttpResult(result));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          _FetchOutcome._(
            failure: resolver._failure(
              StreamRuleResolutionStatus.transportFailure,
              fetchStatus: StreamFetchStatus.protocolError,
            ),
          ),
        );
      },
    );
    return completer.future;
  }

  _FetchOutcome _mapHttpResult(StreamRuleHttpResult result) {
    final response = result.response;
    if (result.ok && response != null) {
      return _FetchOutcome._(response: response);
    }
    final fetchStatus = result.status;
    final status = switch (fetchStatus) {
      StreamFetchStatus.cancelled => StreamRuleResolutionStatus.cancelled,
      StreamFetchStatus.timeout => StreamRuleResolutionStatus.timeout,
      StreamFetchStatus.httpError => StreamRuleResolutionStatus.httpError,
      _ => StreamRuleResolutionStatus.transportFailure,
    };
    return _FetchOutcome._(
      failure: resolver._failure(
        status,
        fetchStatus: fetchStatus,
        httpStatusCode: result.statusCode,
      ),
    );
  }

  bool _isApprovedUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (uri.hasFragment || uri.userInfo.isNotEmpty) return false;
    if (!StreamRuleUrlGuard.isSafeUri(uri)) return false;
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !resolver._approvedHosts.contains(host)) {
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
    if (host.endsWith('.') || host == 'localhost' || host.endsWith('.localhost')) {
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
    if (StreamRuleSafety.containsSecretValue(raw) ||
        StreamRuleSafety.containsDangerousValue(raw)) {
      return false;
    }
    return true;
  }

  Uri? _mediaBaseUri(
    StreamRuleTransportResponse response,
    Uri requestUri,
  ) {
    final finalUri = response.finalUri;
    if (finalUri != null) {
      return _isApprovedUri(finalUri) ? finalUri : null;
    }
    return _isApprovedUri(requestUri) ? requestUri : null;
  }

  _MediaValidation _validateMediaUri(
    String raw, {
    required Uri baseUri,
    required String? declaredType,
    bool allowMismatchedExtension = false,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const _MediaValidation.unsafe();
    final Uri resolved;
    try {
      resolved = StreamRuleUrlGuard.resolveUrl(trimmed, baseUri: baseUri);
    } on StreamRuleFormatException {
      return const _MediaValidation.unsafe();
    }
    if (!_isPublicMediaUri(resolved)) {
      return const _MediaValidation.unsafe();
    }
    final kind = _mediaKindFor(
      resolved,
      declaredType,
      allowMismatchedExtension: allowMismatchedExtension,
    );
    if (kind == null) return const _MediaValidation.unsupported();
    return _MediaValidation.valid(
      _MediaCandidate(uri: resolved, kind: kind),
    );
  }
}

bool streamRuleLooksLikeChallenge(
  Map<String, String> headers,
  String body,
) => _looksLikeChallenge(headers, body);

bool _looksLikeChallenge(Map<String, String> headers, String body) {
  for (final entry in headers.entries) {
    final name = entry.key.toLowerCase();
    final value = entry.value.toLowerCase();
    if ((name == 'cf-mitigated' || name == 'x-challenge') &&
        value.contains('challenge')) {
      return true;
    }
  }
  final lower = body.toLowerCase();
  return _challengeMarkers.any((marker) => lower.contains(marker));
}

StreamMediaKind? _mediaKindFor(
  Uri uri,
  String? declaredType, {
  bool allowMismatchedExtension = false,
}) {
  final path = uri.path.toLowerCase();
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

List<_StaticMediaTag> _extractStaticMediaTags(String body) {
  final tags = <_StaticMediaTag>[];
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
      final src = attrs['src'];
      if (src != null && src.trim().isNotEmpty) {
        tags.add(
          _StaticMediaTag(src: src.trim(), type: attrs['type']?.trim()),
        );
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
                tags.add(_StaticMediaTag(src: candidate));
              }
            }
          }
        }
        if (_looksLikeMediaReference(src)) {
          tags.add(_StaticMediaTag(src: src));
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
        tags.add(_StaticMediaTag(src: candidate));
      }
    }
  }
  return tags;
}

final RegExp _playerAaaaPattern =
    RegExp(r'player_aaaa\s*=\s*(\{[^<]{1,8192}\})');

List<_StaticMediaTag> _extractInlinePlayerMediaUrls(String body) {
  if (!body.contains('player_aaaa')) return const <_StaticMediaTag>[];
  final tags = <_StaticMediaTag>[];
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
    tags.add(_StaticMediaTag(src: candidate));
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
