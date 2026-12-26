import 'dart:async';
import 'dart:convert';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';
import '../../webview_media_sniffer.dart';
import '../templates.dart';
import 'models.dart' show StreamRuleResolutionStatus;

/// Only bounded, typed observations cross the diagnostic boundary.
enum StreamBrowserEvent {
  capture,
  retryTls,
  reuseTls,
  unavailable,
  unsupported,
  rejected,
  failed,
  verified,
  timeout,
  cancelled;

  static StreamBrowserEvent failure(StreamRuleResolutionStatus? status) => switch (status) {
    StreamRuleResolutionStatus.timeout => timeout,
    StreamRuleResolutionStatus.cancelled => cancelled,
    _ => failed,
  };

  void report(StreamRuleStageKind stage) {
    final observer =
        Zone.current[StreamBrowserEvent] as void Function(StreamRuleStageKind, StreamBrowserEvent)?;
    observer?.call(stage, this);
  }
}

/// Owned by one candidate (or a standalone resolver). Directory sessions
/// borrow it. Closing the owner is terminal, including for late callbacks.
final class StreamTlsFallbackState {
  StreamTlsFallbackState(this.rule, [StreamRuleRoute? route]) : _route = route ?? StreamRuleRoute(rule);

  final CompiledStreamRule rule;
  final StreamRuleRoute _route;
  final _origins = <String>{};
  bool _closed = false;

  bool get current {
    if (!_route.current || !identical(rule, _route.rule)) clear();
    return !_closed;
  }

  bool prefersBrowser(Uri uri) => current && uri.scheme == 'https' && _origins.contains(uri.origin);

  void confirmBrowser(Uri uri) {
    if (current && uri.scheme == 'https' && _origins.length < 8) {
      _origins.add(uri.origin);
    }
  }

  void clear() {
    _closed = true;
    _origins.clear();
  }

  static bool readOnly(StreamRuleTransportRequest request) {
    final headers = request.headers;
    return request.method == 'GET' &&
        request.body == null &&
        !(headers is StageHeaders && headers.method != 'GET');
  }

  // Called after ordinary outbound validation. Never translate authenticated
  // requests into navigations or silently drop a required business header.
  String? rejection(
    StreamRuleTransportRequest request, {
    required bool available,
    CompiledStreamRuleStage? apiStep,
  }) {
    final uri = request.uri;
    if (!current ||
        !readOnly(request) ||
        uri.scheme != 'https' ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        !StreamRuleUrlGuard.isSafeUri(uri) ||
        StreamRuleSafety.hasCredentials(uri) ||
        _route.usedSession ||
        _route.verified) {
      return 'tls_replay_denied';
    }
    if (apiStep != null && rule.baseUri?.origin != uri.origin) {
      // A variable such as {nextUrl} cannot authorize an extra authority.
      final template = Uri.tryParse(apiStep.urlTemplate);
      if (template == null ||
          !template.hasAuthority ||
          template.host != uri.host ||
          template.hasScheme && template.scheme != 'https' ||
          (template.hasScheme ? template : template.replace(scheme: 'https')).origin != uri.origin ||
          !rule.declaredPlayHosts.contains(uri.host)) {
        return 'tls_replay_denied';
      }
    }
    final safe = sanitizeWebViewSniffHeaders(request.headers);
    if (safe.length != request.headers.length) return 'browser_headers_unsupported';
    for (final entry in request.headers.entries) {
      final name = entry.key.toLowerCase();
      if (name != 'user-agent' && name != 'referer' ||
          !safe.entries.any((e) => e.key.toLowerCase() == name && e.value == entry.value)) {
        return 'browser_headers_unsupported';
      }
      if (name == 'referer') {
        final ref = Uri.tryParse(entry.value);
        if (ref == null ||
            ref.scheme != 'https' ||
            ref.hasFragment ||
            ref.userInfo.isNotEmpty ||
            StreamRuleSafety.hasCredentials(ref)) {
          return 'tls_replay_denied';
        }
      }
    }
    return available ? null : 'browser_unavailable';
  }

  static bool isValidCapturedOrigin(Uri requested, Uri? finalUri) =>
      finalUri != null &&
      finalUri.scheme == 'https' &&
      StreamRuleUrlGuard.isSafeUri(finalUri) &&
      finalUri.origin == requested.origin &&
      !finalUri.hasFragment &&
      !StreamRuleSafety.hasCredentials(finalUri);

  static StreamFetchStatus? invalidPage(WebViewPageResult result, Uri requested, {required bool preferText}) {
    if (!isValidCapturedOrigin(requested, result.finalUrl)) {
      return StreamFetchStatus.blockedRedirect;
    }
    if (result.statusCode < 200 || result.statusCode >= 300) return StreamFetchStatus.httpError;
    if (result.truncated) return StreamFetchStatus.responseTooLarge;
    final body = preferText ? result.text : result.html;
    if (body == null || body.trim().isEmpty || preferText && body.trimLeft().startsWith('<')) {
      return StreamFetchStatus.protocolError;
    }
    if (utf8.encode(body).length > 2 * 1024 * 1024) return StreamFetchStatus.responseTooLarge;
    return null;
  }

  static void reportRejection(StreamRuleStageKind stage, String code) {
    final event = switch (code) {
      'browser_headers_unsupported' => StreamBrowserEvent.unsupported,
      'browser_unavailable' => StreamBrowserEvent.unavailable,
      _ => StreamBrowserEvent.rejected,
    };
    event.report(stage);
  }
}
