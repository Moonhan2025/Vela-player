import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';
import 'webview_media_sniffer.dart';

export 'stream_rule_adapter.dart' show StreamMediaKind;
part 'stream_rules/resolution_run.dart';
part 'stream_rules/resolution_media.dart';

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
  const StreamRuleHttpResult._(this.status, this.response, this.statusCode);

  const StreamRuleHttpResult.success(StreamRuleTransportResponse response)
    : this._(StreamFetchStatus.ok, response, null);

  const StreamRuleHttpResult.failure(
    StreamFetchStatus status, {
    int? statusCode,
  }) : this._(status, null, statusCode);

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
        final body = request.bodyText ?? '';
        result = await _transport.postBody(
          uri: request.uri,
          body: body,
          contentType: _contentTypeFor(request.headers, body),
          headers: request.headers,
          cancellation: cancellation,
        );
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
    final sanitized = rule.document.id.replaceAll(
      RegExp(r'[^A-Za-z0-9._-]'),
      '_',
    );
    final prefix = sanitized.length > 48
        ? sanitized.substring(0, 48)
        : sanitized;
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
        final labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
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
    Set<String> excludedMediaUrls = const {},
    bool forceWebViewSniff = false,
    StreamResolutionMode mode = StreamResolutionMode.automatic,
    StreamResolutionTrace? onPhase,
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
      unawaited(
        cancellation.whenCancelled.then((_) => internalCancel.cancel()),
      );
    }
    return _ResolutionRun(
      resolver: this,
      rule: rule,
      keyword: keyword,
      workMatchIndex: workMatchIndex,
      chapterSelection: chapterSelection,
      cancel: internalCancel,
      excludedMediaUrls: Set.unmodifiable(excludedMediaUrls),
      mode: forceWebViewSniff ? StreamResolutionMode.browserRecovery : mode,
      onPhase: onPhase,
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

  const StreamRulePageCaptureResult.success(
    StreamRuleTransportResponse response,
  ) : this._(response: response);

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
  final sanitized = rule.document.id.replaceAll(
    RegExp(r'[^A-Za-z0-9._-]'),
    '_',
  );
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
      StreamRuleResolutionStatus.browserFailure,
      diagnosticCode: 'browser_unavailable',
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

  challengeSubscription = sniffer.challengeRequired.listen((event) {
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
  }, onError: (Object _) {});
  closedSubscription = sniffer.challengeWindowClosed.listen((closedSessionId) {
    if (closedSessionId != sessionId || completer.isCompleted) return;
    cancelRemote();
    completeWith(
      const StreamRulePageCaptureResult.failure(
        StreamRuleResolutionStatus.cancelled,
        fetchStatus: StreamFetchStatus.cancelled,
        diagnosticCode: 'challenge_window_closed',
      ),
    );
  }, onError: (Object _) {});
  if (sniffer is! BudgetedWebViewSniffer) {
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
  }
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
        if (rawFinal != null && finalUri == null) {
          completeWith(
            const StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.transportFailure,
              fetchStatus: StreamFetchStatus.invalidRequest,
              diagnosticCode: 'invalid_page_url',
            ),
          );
          return;
        }
        completeWith(
          StreamRulePageCaptureResult.success(
            StreamRuleTransportResponse(
              statusCode: result.statusCode,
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
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: kWebViewRuntimeMissingErrorCode,
          ),
        _ => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.browserFailure,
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
          StreamRuleResolutionStatus.browserFailure,
          diagnosticCode: 'webview_page_failed',
        ),
      );
    }
  }());
  return completer.future;
}
