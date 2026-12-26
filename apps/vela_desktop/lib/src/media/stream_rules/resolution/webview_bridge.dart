import 'dart:async';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';
import '../../webview_media_sniffer.dart';
import '../templates.dart';
import 'error_mapper.dart';
import 'media_extractor.dart';
import 'models.dart';
import 'tls_fallback.dart';

/// Optional hooks for a foreground source race. Standalone resolvers keep
/// their own timeout and interactive behavior.
abstract interface class WebViewChallengePolicy implements BudgetedWebViewSniffer {
  bool get allowInteractiveChallenge;
  bool beginVerification(String sessionId);
  void recordCaptureFailure(StreamRulePageCaptureResult failure);
}

String _withDepth(String code, int? depth) =>
    depth != null && depth >= 0 && depth <= 3 ? '$code:iframe:$depth' : code;

final class WebViewSniffOutcome {
  const WebViewSniffOutcome._({this.candidate, this.headers, this.failure});

  const WebViewSniffOutcome.success(
    MediaCandidate candidate,
    Map<String, String> headers,
  ) : this._(candidate: candidate, headers: headers);

  const WebViewSniffOutcome.failure(StreamRuleResolutionResult failure)
    : this._(failure: failure);

  final MediaCandidate? candidate;
  final Map<String, String>? headers;
  final StreamRuleResolutionResult? failure;

  bool get ok => candidate != null && failure == null;
}

final class ResolutionWebViewBridge {
  ResolutionWebViewBridge({
    required this.rule,
    required this.cancel,
    required this.excludedMediaUrls,
    required this.mediaValidator,
    required this.webViewSniffer,
    required this.webViewTimeout,
    required this.onWebViewChallengeRequired,
  });

  final CompiledStreamRule rule;
  final StreamRequestCancellation cancel;
  final Set<String> excludedMediaUrls;
  final MediaValidator mediaValidator;
  final StreamWebViewSniffer? webViewSniffer;
  final Duration webViewTimeout;
  final WebViewChallengeCallback? onWebViewChallengeRequired;
  List<WebViewSniffResult> alternatives = const [];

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

  bool get _cancelled => cancel.isCancelled;
  StreamRuleResolutionResult _cancelledFailure() => resolutionFailure(
    StreamRuleResolutionStatus.cancelled,
    fetchStatus: StreamFetchStatus.cancelled,
  );

  Future<WebViewSniffOutcome> sniffWebView(Uri pageUri, {Duration? timeout}) async {
    if (_cancelled) {
      return WebViewSniffOutcome.failure(_cancelledFailure());
    }
    final sniffer = webViewSniffer!;
    final sessionId = _nextWebViewSessionId(rule);
    final request = WebViewSniffRequest(
      sessionId: sessionId,
      url: pageUri,
      fastStart: sniffer is BudgetedWebViewSniffer && sniffer.fastStart,
      useLegacyParser: rule.useLegacyParser,
      adBlocker: rule.adBlocker,
      excludedUrls: excludedMediaUrls,
      headers: mediaGrantHeaders(),
      timeoutMs: (timeout ?? webViewTimeout).inMilliseconds,
      interactiveChallengeAllowed: sniffer is! WebViewChallengePolicy || sniffer.allowInteractiveChallenge,
    );
    final completer = Completer<WebViewSniffOutcome>();
    int? verificationDepth;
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

    void completeWith(WebViewSniffOutcome outcome) {
      if (completer.isCompleted) return;
      disposeListeners();
      completer.complete(outcome);
    }

    challengeSubscription = sniffer.challengeRequired.listen((event) {
      if (event.sessionId != sessionId || completer.isCompleted) return;
      verificationDepth = event.iframeDepth;
      if (sniffer is WebViewChallengePolicy && !sniffer.beginVerification(sessionId)) return;
      final callback = onWebViewChallengeRequired;
      if (callback != null) {
        unawaited(_invokeChallengeCallback(callback, event));
      } else {
        unawaited(_showSniffChallenge(sniffer, sessionId));
      }
    }, onError: (Object _) {});
    closedSubscription = sniffer.challengeWindowClosed.listen((
      closedSessionId,
    ) {
      if (closedSessionId != sessionId || completer.isCompleted) return;
      cancelRemote();
      completeWith(
        WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
            diagnosticCode: _withDepth('challenge_window_closed', verificationDepth),
          ),
        ),
      );
    }, onError: (Object _) {});
    if (sniffer is! BudgetedWebViewSniffer && sniffer is! MethodChannelWebViewSniffer) {
      timeoutTimer = Timer(timeout ?? webViewTimeout, () {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(
          WebViewSniffOutcome.failure(
            resolutionFailure(
              StreamRuleResolutionStatus.timeout,
              fetchStatus: StreamFetchStatus.timeout,
              diagnosticCode: _withDepth('webview_timeout', verificationDepth),
            ),
          ),
        );
      });
    }
    unawaited(
      cancel.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(WebViewSniffOutcome.failure(_cancelledFailure()));
      }),
    );
    unawaited(() async {
      try {
        final result = await sniffer.sniff(request);
        if (completer.isCompleted) return;
        if (_cancelled) {
          cancelRemote();
          completeWith(WebViewSniffOutcome.failure(_cancelledFailure()));
          return;
        }
        final outcome = _mapSniffResult(result, pageUri, verificationDepth);
        if (!outcome.ok) cancelRemote();
        completeWith(outcome);
      } catch (_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(
          WebViewSniffOutcome.failure(
            resolutionFailure(
              StreamRuleResolutionStatus.browserFailure,
              diagnosticCode: 'webview_sniff_failed',
            ),
          ),
        );
      }
    }());
    return completer.future;
  }

  WebViewSniffOutcome _mapSniffResult(WebViewSniffResult result, Uri pageUri, int? verificationDepth) {
    if (result.found) {
      final choices = <WebViewSniffResult>[];
      var unsafe = false;
      for (final option in [result, ...result.alternatives.take(11)]) {
        final raw = option.mediaUrl;
        final kind = option.mediaKind;
        if (raw == null || kind == null) continue;
        final validation = mediaValidator.validateMediaUri(
          raw,
          baseUri: pageUri,
          declaredType: kind == StreamMediaKind.hls
              ? 'application/vnd.apple.mpegurl'
              : 'video/mp4',
          allowMismatchedExtension: true,
        );
        final media = validation.candidate;
        if (media == null) {
          unsafe = unsafe || validation.unsafe;
          continue;
        }
        choices.add(
          WebViewSniffResult.found(
            mediaUrl: media.uri.toString(),
            mediaKind: media.kind,
            headers: _mergeMediaHeaders(option.headers),
          ),
        );
      }
      if (choices.isEmpty) {
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            unsafe
                ? StreamRuleResolutionStatus.unsafeMedia
                : StreamRuleResolutionStatus.noMedia,
            diagnosticCode: _withDepth('webview_invalid_media_url', result.iframeDepth ?? verificationDepth),
          ),
        );
      }
      alternatives = List.unmodifiable(choices.skip(1));
      final first = choices.first;
      return WebViewSniffOutcome.success(
        MediaCandidate(uri: first.mediaUri!, kind: first.mediaKind!),
        first.headers,
      );
    }
    final code = result.errorCode ?? 'no_media';
    switch (code) {
      case 'cancelled':
        return WebViewSniffOutcome.failure(resolutionFailure(
          StreamRuleResolutionStatus.cancelled, fetchStatus: StreamFetchStatus.cancelled,
          diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
        ));
      case 'webview_iframe_failed':
        return WebViewSniffOutcome.failure(resolutionFailure(
          StreamRuleResolutionStatus.browserFailure,
          diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
        ));
      case 'timeout':
        final timeoutCode = _withDepth('webview_timeout', result.iframeDepth ?? verificationDepth);
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
            diagnosticCode: timeoutCode,
          ),
        );
      case 'challenge_detected':
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.challengeDetected,
            diagnosticCode: _withDepth('challenge_detected', result.iframeDepth ?? verificationDepth),
          ),
        );
      case 'site_blocked':
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.siteBlocked,
            diagnosticCode: _withDepth('site_blocked', result.iframeDepth ?? verificationDepth),
          ),
        );
      case 'challenge_window_closed':
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
            diagnosticCode: _withDepth('challenge_window_closed', result.iframeDepth ?? verificationDepth),
          ),
        );
      case kWebViewRuntimeMissingErrorCode:
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: _withDepth(kWebViewRuntimeMissingErrorCode, result.iframeDepth ?? verificationDepth),
          ),
        );
      case 'no_media':
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.noMedia,
            diagnosticCode: _withDepth('webview_no_media', result.iframeDepth ?? verificationDepth),
          ),
        );
      case 'invalid_media_url':
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.unsafeMedia,
            diagnosticCode: _withDepth('webview_invalid_media_url', result.iframeDepth ?? verificationDepth),
          ),
        );
      default:
        return WebViewSniffOutcome.failure(
          resolutionFailure(
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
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
    final merged = Map<String, String>.from(mediaGrantHeaders());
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

  Map<String, String> expandedHeaders = const {};

  Map<String, String> mediaGrantHeaders() {
    String? referer;
    String? userAgent;
    for (final entry in expandedHeaders.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'referer' && referer == null) referer = entry.value;
      if (lower == 'user-agent' && userAgent == null) userAgent = entry.value;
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
  bool tlsRetry = false,
  WebViewChallengeCallback? onChallengeRequired,
}) async {
  if (cancel.isCancelled) {
    return const StreamRulePageCaptureResult.failure(
      StreamRuleResolutionStatus.cancelled,
      fetchStatus: StreamFetchStatus.cancelled,
    );
  }
  if (headers is StageHeaders && headers.method != 'GET') {
    return const StreamRulePageCaptureResult.failure(
      StreamRuleResolutionStatus.transportFailure,
      fetchStatus: StreamFetchStatus.invalidRequest,
      diagnosticCode: 'non_get_page_capture',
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
    interactiveChallengeAllowed: sniffer is! WebViewChallengePolicy || sniffer.allowInteractiveChallenge,
  );
  final completer = Completer<StreamRulePageCaptureResult>();
  int? verificationDepth;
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
    if (!outcome.ok && sniffer is WebViewChallengePolicy) {
      sniffer.recordCaptureFailure(outcome);
    }
    disposeListeners();
    completer.complete(outcome);
  }

  challengeSubscription = sniffer.challengeRequired.listen((event) {
    if (event.sessionId != sessionId || completer.isCompleted) return;
    verificationDepth = event.iframeDepth;
    if (sniffer is WebViewChallengePolicy && !sniffer.beginVerification(sessionId)) return;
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
      StreamRulePageCaptureResult.failure(
        StreamRuleResolutionStatus.cancelled,
        fetchStatus: StreamFetchStatus.cancelled,
        diagnosticCode: _withDepth('challenge_window_closed', verificationDepth),
      ),
    );
  }, onError: (Object _) {});
  if (sniffer is! BudgetedWebViewSniffer && sniffer is! MethodChannelWebViewSniffer) {
    timeoutTimer = Timer(timeout, () {
      if (completer.isCompleted) return;
      cancelRemote();
      completeWith(
        StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.timeout,
          fetchStatus: StreamFetchStatus.timeout,
          diagnosticCode: _withDepth('webview_timeout', verificationDepth),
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
            StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.parseFailed,
              diagnosticCode: _withDepth('webview_empty_page', result.iframeDepth ?? verificationDepth),
            ),
          );
          return;
        }
        if (streamRuleLooksLikeChallenge(const {}, body, statusCode: result.statusCode)) {
          cancelRemote();
          completeWith(
            StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.challengeDetected,
              diagnosticCode: _withDepth('challenge_detected', result.iframeDepth ?? verificationDepth),
            ),
          );
          return;
        }
        final invalid = tlsRetry ? StreamTlsFallbackState.invalidPage(result, url, preferText: preferText) : null;
        if (invalid != null) {
          cancelRemote();
          completeWith(StreamRulePageCaptureResult.failure(
            invalid == StreamFetchStatus.httpError
                ? StreamRuleResolutionStatus.httpError : StreamRuleResolutionStatus.transportFailure,
            fetchStatus: invalid, diagnosticCode: 'invalid_tls_page',
          ));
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
            StreamRulePageCaptureResult.failure(
              StreamRuleResolutionStatus.transportFailure,
              fetchStatus: StreamFetchStatus.invalidRequest,
              diagnosticCode: _withDepth('invalid_page_url', result.iframeDepth ?? verificationDepth),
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
        'cancelled' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
          fetchStatus: StreamFetchStatus.cancelled,
        ),
        'webview_iframe_failed' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.browserFailure,
          diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
        ),
        'timeout' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.timeout,
          fetchStatus: StreamFetchStatus.timeout,
          diagnosticCode: _withDepth('webview_timeout', result.iframeDepth ?? verificationDepth),
        ),
        'challenge_detected' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.challengeDetected,
          diagnosticCode: _withDepth('challenge_detected', result.iframeDepth ?? verificationDepth),
        ),
        'site_blocked' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.siteBlocked,
          diagnosticCode: _withDepth('site_blocked', result.iframeDepth ?? verificationDepth),
        ),
        'challenge_window_closed' => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
          diagnosticCode: _withDepth('challenge_window_closed', result.iframeDepth ?? verificationDepth),
        ),
        kWebViewRuntimeMissingErrorCode =>
          StreamRulePageCaptureResult.failure(
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: _withDepth(kWebViewRuntimeMissingErrorCode, result.iframeDepth ?? verificationDepth),
          ),
        _ => StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.browserFailure,
          diagnosticCode: _withDepth(code, result.iframeDepth ?? verificationDepth),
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
