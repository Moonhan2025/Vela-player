import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_catalog_cache.dart';
import '../../media/stream_source_probe_pool.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../../media/stream_source_collection/validation.dart';
import '../../media/webview_media_sniffer.dart';
import 'probe_coordinator.dart' show catalogRuleRevision;

typedef EnabledRuleReader = Future<List<CompiledStreamRule>?> Function();

({String id, bool verified, String? restriction}) streamRuleStatus(CompiledStreamRule rule) {
  final route = StreamRuleRoute(rule);
  return (id: route.id, verified: route.verified, restriction: streamRuleRestriction(route.id));
}

String? streamRuleRestriction(String id) => StreamRuleRoute.restricted[id];

void invalidateStreamRule(String id) => StreamRuleRoute.invalidate(id);

void clearStreamRuleSessions() => StreamRuleRoute.clear();

void applyStreamSourceHealth(Map<String, SourceHealthResult> result) {
  for (final entry in result.entries) {
    final id = entry.key;
    final state = entry.value.status;
    if (state == SourceHealth.dead) {
      StreamRuleRoute.recordUnreachable(id);
    } else if (state == SourceHealth.restricted && entry.value.reason.contains('验证')) {
      StreamRuleRoute.restricted[id] = 'manual_verification_required';
    } else if (state == SourceHealth.available || state == SourceHealth.slow) {
      StreamRuleRoute.reachable(id);
    }
  }
}

Future<bool> verifyStreamRule(CompiledStreamRule rule) =>
    _verifySnapshot(StreamRuleRoute(rule), MethodChannelWebViewSniffer());

Future<bool> _verifySnapshot(StreamRuleRoute snapshot, MethodChannelWebViewSniffer browser) async {
  final uri = snapshot.rule.baseUri;
  try {
    if (uri == null || uri.scheme != 'https') return false;
    final route = await snapshot.resolve();
    final ok = await browser.manualVerify(
      sessionId: 'manual-${DateTime.now().microsecondsSinceEpoch}',
      baseUrl: uri, scope: snapshot.scope(route), jar: StreamRuleRoute.jar, route: route);
    if (!ok || !snapshot.current) return false;
    snapshot.verifiedWith(route);
    StreamCatalogCache.shared.invalidate();
    return snapshot.verified;
  } catch (_) {
    return false;
  } finally {
    await browser.dispose();
  }
}

Future<bool> streamRuleStillEnabled(
  CompiledStreamRule rule,
  Future<List<CompiledStreamRule>?> Function() read,
) async {
  final revision = catalogRuleRevision(rule);
  try {
    final latest = await read().timeout(const Duration(seconds: 1));
    // The reader filters by the workspace toggle. document.enabled is the
    // import default, which can be false for a subsequently enabled rule.
    return latest?.any((r) {
      if (r.document.id != rule.document.id) return false;
      if (catalogRuleRevision(r) == revision) return true;
      // SQLite sorts object keys. Accept only a full document match after
      // sorting, without changing the catalog's existing cache keys.
      return canonicalJson(r.document.toJson()) == canonicalJson(rule.document.toJson());
    }) == true;
  } catch (_) {
    // An unreadable snapshot cannot authorize the old rule.
    return false;
  }
}

/// Owns the prompt and routed browser. Attempt ownership stays with playback.
final class StreamRuleVerification {
  StreamRuleVerification({
    required this.currentAttempt,
    required this.opening,
    required this.disposed,
    required this.reader,
    required this.reject,
    required this.onFeedback,
    required this.timeout,
    required this.onChallengeChanged,
    StreamWebViewSniffer? sniffer,
  }) : _webViewSniffer = sniffer ?? MethodChannelWebViewSniffer();

  final int Function() currentAttempt;
  final bool Function() opening;
  final bool Function() disposed;
  final EnabledRuleReader? Function() reader;
  final void Function(String message) reject;
  final void Function(String message) onFeedback;
  final Duration timeout;
  final void Function(WebViewChallengeEvent? event)? onChallengeChanged;
  final StreamWebViewSniffer _webViewSniffer;
  MethodChannelWebViewSniffer? _routedBrowser;
  StreamWebViewSniffer get _browser => _routedBrowser ?? _webViewSniffer;
  final challenge = ValueNotifier<WebViewChallengeEvent?>(null);
  WebViewChallengeEvent? _activeWebViewChallenge;
  int? _webViewChallengeAttempt;
  bool _webViewChallengeWindowShown = false;
  WebViewChallengeEvent? get activeWebViewChallenge => _activeWebViewChallenge;
  ({StreamRuleRoute route, Completer<bool> done, MethodChannelWebViewSniffer browser})? _pendingVerification;

  StreamWebViewSniffer prepareBrowser() {
    final host = _webViewSniffer;
    if (host is MethodChannelWebViewSniffer) {
      _routedBrowser ??= routedStreamBrowser(host);
    }
    return _browser;
  }

  void disposeBrowser() => unawaited(_routedBrowser?.dispose());

  void cancelFor(int attempt) {
    if (_webViewChallengeAttempt == attempt) cancel();
  }

  void _notifyChallenge(WebViewChallengeEvent? event) {
    if (!disposed()) challenge.value = event;
    onChallengeChanged?.call(event);
  }

  Future<bool> offer(int attempt, StreamRuleRoute route) async {
    if (disposed() || !opening() || attempt != currentAttempt() || _pendingVerification != null) return false;
    final pending = (route: route, done: Completer<bool>(), browser: MethodChannelWebViewSniffer());
    _pendingVerification = pending;
    final id = 'verify-$attempt';
    try {
      handleChallenge(attempt, WebViewChallengeEvent(sessionId: id, url: route.rule.baseUri));
      final verified = await pending.done.future.timeout(timeout, onTimeout: () => false);
      if (!verified || disposed() || attempt != currentAttempt() || !route.current) return false;
      final read = reader();
      final enabled = read != null && await streamRuleStillEnabled(route.rule, read);
      if (disposed() || attempt != currentAttempt() || !route.current) return false;
      if (!enabled) {
        StreamRuleRoute.invalidate(route.id);
        reject('播放来源规则已更改，请重新选择');
        return false;
      }
      return true;
    } finally {
      if (identical(_pendingVerification?.done, pending.done)) {
        _pendingVerification = null;
        sessionEnded(id);
      }
      await pending.browser.dispose();
    }
  }

  Future<void> openWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    final pending = _pendingVerification;
    if (pending != null) {
      if (_webViewChallengeWindowShown || pending.done.isCompleted) return;
      _webViewChallengeWindowShown = true;
      final ok = await _verifySnapshot(pending.route, pending.browser);
      if (!pending.done.isCompleted) pending.done.complete(ok);
      return;
    }
    _webViewChallengeWindowShown = true;
    var shown = false;
    try {
      shown = await _browser.showChallengeWindow(challenge.sessionId);
    } catch (_) {
      shown = false;
    }
    if (shown) return;
    if (_activeWebViewChallenge?.sessionId != challenge.sessionId) return;
    onFeedback('验证窗口已失效或超时，请重新点击播放');
    _webViewChallengeWindowShown = false;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _notifyChallenge(null);
  }

  Future<void> hideWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    if (_pendingVerification != null) {
      cancel();
      return;
    }
    _webViewChallengeWindowShown = false;
    try {
      await _browser.hideChallengeWindow(challenge.sessionId);
    } catch (_) {}
  }

  void handleChallenge(int attempt, WebViewChallengeEvent event) {
    if (disposed() || attempt != currentAttempt() || !opening()) return;
    _activeWebViewChallenge = event;
    _webViewChallengeAttempt = attempt;
    _webViewChallengeWindowShown = false;
    _notifyChallenge(event);
  }

  void sessionEnded(String sessionId) {
    if (disposed()) return;
    final active = _activeWebViewChallenge;
    if (active == null || active.sessionId != sessionId) return;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    _notifyChallenge(null);
  }

  void cancel() {
    final pending = _pendingVerification;
    _pendingVerification = null;
    if (pending != null && !pending.done.isCompleted) pending.done.complete(false);
    final challenge = _activeWebViewChallenge;
    final sniffer = _browser;
    final shown = _webViewChallengeWindowShown;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    if (challenge != null) {
      _notifyChallenge(null);
      if (pending != null) return;
      if (shown) {
        unawaited(_ignoreAsync(sniffer.hideChallengeWindow(challenge.sessionId)));
      }
      unawaited(_ignoreAsync(sniffer.cancelSession(challenge.sessionId)));
    }
  }

  Future<void> _ignoreAsync(Future<void> future) async {
    try {
      await future;
    } catch (_) {}
  }
}
