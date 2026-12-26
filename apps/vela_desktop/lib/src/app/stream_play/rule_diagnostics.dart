import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:vela_core/vela_core.dart';

import '../stream_directory_discovery.dart';
import '../stream_open_budget.dart';
import '../stream_play_request.dart';
import 'probe_coordinator.dart' show safeResolutionCode;
import 'site_policy.dart' show resolutionFailureHint;
import '../../media/stream_rules/resolution/tls_fallback.dart';
import '../../media/stream_source_health_store.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_episode_match.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../../media/webview_media_sniffer.dart';

/// One native owner per workspace. Keep both zone keys across the counting
/// decorator so diagnostics use the same two-slot pool and native drain.
final class StreamRuleDiagnosticSession {
  final _browser = MethodChannelWebViewSniffer();
  final _lifecycle = StreamOpenLifecycle();
  bool _disposed = false;

  Future<void> run(CompiledStreamRule rule, StreamRuleDiagnosticInput input,
      StreamRuleDiagnosticProgress onProgress) => runZoned(
    () => runStreamRuleDiagnostic(
      rule: rule, input: input, webViewSniffer: _browser,
      onProgress: (step) {
        if (!_disposed) onProgress(step);
      },
      lifecycle: _lifecycle,
    ),
    zoneValues: {
      MethodChannelWebViewSniffer: _browser,
      StreamRuleRoute: StreamRuleRoute(rule),
    },
  );

  Future<void> dispose() {
    _disposed = true;
    _lifecycle.dispose();
    return _browser.dispose();
  }
}

@immutable
final class StreamRuleDiagnosticInput {
  const StreamRuleDiagnosticInput({
    required this.title,
    required this.season,
    required this.episode,
    this.seasonEpisode,
  });

  final String title;
  final int season;
  final int episode;
  final int? seasonEpisode;
}

@immutable
final class StreamRuleDiagnosticStep {
  const StreamRuleDiagnosticStep({
    required this.index,
    required this.title,
    required this.detail,
  });

  final int index;
  final String title;
  final String detail;
}

typedef StreamRuleDiagnosticProgress = void Function(
  StreamRuleDiagnosticStep step,
);

final class _CountingSniffer extends StreamWebViewSniffer {
  _CountingSniffer(this._inner, this.onPage);
  final void Function(WebViewPageResult) onPage;

  final StreamWebViewSniffer _inner;
  int captureCalls = 0;
  int sniffCalls = 0;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired =>
      _inner.challengeRequired;

  @override
  Stream<String> get challengeWindowShown => _inner.challengeWindowShown;

  @override
  Stream<String> get challengeWindowClosed => _inner.challengeWindowClosed;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    sniffCalls += 1;
    return _inner.sniff(request);
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    captureCalls += 1;
    final page = await _inner.capturePage(request);
    onPage(page);
    return page;
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    return await _inner.showChallengeWindow(sessionId);
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    await _inner.hideChallengeWindow(sessionId);
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    await _inner.cancelSession(sessionId);
  }
}

/// Observe the production transport without changing its requests or results.
final class _DiagnosticHttp implements StreamRuleHttpClient {
  _DiagnosticHttp(this.inner, this.observe);
  final StreamRuleHttpClient inner;
  final void Function(StreamRuleStageKind, StreamRuleHttpResult) observe;

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    final result = await inner.send(request, cancellation: cancellation);
    if (!cancellation.isCancelled) observe(request.stage, result);
    return result;
  }
}

Future<void> runStreamRuleDiagnostic({
  required CompiledStreamRule rule,
  required StreamRuleDiagnosticInput input,
  required StreamRuleDiagnosticProgress onProgress,
  StreamWebViewSniffer? webViewSniffer,
  StreamRuleHttpClient? httpClient,
  StreamPlayLeaseFactory? leaseFactory,
  StreamOpenLifecycle? lifecycle,
}) async {
  final work = StreamEpisodeQuery(
    aliases: [input.title.trim()],
    seasonNumber: input.season,
    kind: StreamEpisodeKind.episode,
    episodeNumber: input.episode,
    seasonEpisodeNumber: input.seasonEpisode,
  );
  final episode = LogicalEpisodeKey(
    'diagnostic',
    's${input.season}e${input.episode}',
  );
  final source = StreamProbeSource(
    StreamEpisodeProbeInput(rules: [rule], work: work, episode: episode,
        addressPolicy: const StreamAddressPolicy.desktop().forRule(StreamRuleRoute(rule))),
    rule,
  );
  final search = <String>[], chapters = <String>[], phases = <String>[];
  var stage = StreamRuleStageKind.search;
  List<String> notes() => switch (stage) {
    StreamRuleStageKind.search => search,
    StreamRuleStageKind.play => phases,
    _ => chapters,
  };
  void observeBrowser(StreamRuleStageKind kind, StreamBrowserEvent event) {
    stage = kind;
    if (event == StreamBrowserEvent.capture) return;
    notes().add(switch (event) {
      StreamBrowserEvent.retryTls => 'HTTP tlsError，使用浏览器安全重试',
      StreamBrowserEvent.reuseTls => '沿用本次浏览器安全连接',
      StreamBrowserEvent.unavailable => 'HTTP tlsError，浏览器不可用',
      StreamBrowserEvent.unsupported => 'HTTP tlsError，浏览器无法等价携带请求头',
      StreamBrowserEvent.rejected => 'HTTP tlsError，请求不允许自动重放',
      StreamBrowserEvent.verified => '浏览器抓页成功',
      StreamBrowserEvent.timeout => '浏览器抓页超时',
      StreamBrowserEvent.cancelled => '浏览器抓页已取消',
      _ => '浏览器抓页失败',
    });
  }
  // Parser statistics are diagnostic only. Only the production probe selects
  // the work, season, episode and road.
  void statistics(StreamRuleTransportResponse response) {
    if (stage != StreamRuleStageKind.search) return;
    try {
      const StreamRuleAdapter().parseSearchResponse(
        rule,
        response,
        onStats: (stats) {
          search.add(
            '列表节点 ${stats.nodes}，缺名称 ${stats.missingName}，'
            '缺链接 ${stats.missingLink}，安全校验丢弃 ${stats.unsafe}',
          );
        },
      );
    } catch (_) {
      // The probe owns parse failure classification.
    }
  }

  final client = _DiagnosticHttp(
    httpClient ?? StreamTransportRuleHttpClient(source.session.transport),
    (kind, result) {
      stage = kind;
      if (stage == StreamRuleStageKind.play) return;
      notes().add(
        'HTTP ${result.response?.statusCode ?? result.statusCode ?? result.status.name}',
      );
      if (result.response case final response?) statistics(response);
    },
  );
  final browser = webViewSniffer == null
      ? null
      : _CountingSniffer(webViewSniffer, (page) {
          notes().add(
            page.ok ? 'WebView HTTP ${page.statusCode}' : 'WebView ${safeResolutionCode(page.errorCode)}',
          );
          if (page.ok) {
            statistics(
              StreamRuleTransportResponse(
                statusCode: page.statusCode,
                bodyText: page.html ?? page.text ?? '',
                finalUri: page.finalUrl,
              ),
            );
          }
        });

  void emit(int index, String title, String detail) => onProgress(
    StreamRuleDiagnosticStep(index: index, title: title, detail: detail),
  );
  var matched = false;
  void directory(StreamEpisodeProbeMatch? match, String failure) {
    emit(1, '搜索', search.isEmpty ? failure : search.join('\n'));
    emit(
      2,
      '作品匹配',
      match == null
          ? (chapters.isEmpty ? failure : '已进入章节查询')
          : '已匹配第 ${match.workIndex + 1} 项',
    );
    if (match != null) {
      final selected = match.chapterSelection;
      chapters.add(
        '线路 ${selected.roadIndex + 1}，章节 ${selected.episodeIndex + 1}',
      );
    } else {
      chapters.add(failure);
    }
    emit(3, '章节匹配', chapters.join('\n'));
  }

  String? reason;
  int? winner;
  var road = 0;
  StreamPlayOpenHandoff? lease;
  try {
    final result = await runZoned(() => openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle ?? StreamOpenLifecycle(),
        budgetConfig: const StreamOpenBudgetConfig(
          roadPolicy: StreamRoadBudgetPolicy.diagnostic,
          resolveTimeout: StreamOpenBudgetConfig.diagnosticResolveLimit,
          totalTimeout: StreamOpenBudgetConfig.diagnosticTotalLimit,
        ),
        onRoadStart: (index) => road = index + 1,
        onWinner: (match) => winner = match.chapterSelection.roadIndex + 1,
        rules: [rule],
        work: work,
        episode: episode,
        healthStore: StreamSourceHealthStore(),
        transport: source.session.transport,
        httpClient: client,
        webViewSniffer: browser,
        leaseFactory: leaseFactory,
        onProbeMatch: (match) {
          matched = true;
          directory(match, '');
        },
        onResolutionPhase: (phase, status, http, fetch, code) {
          phases.add(
            [
              '线路 $road',
              phase.name,
              status.name,
              if (http != null) 'HTTP $http',
              if (fetch != null) 'fetch=${fetch.name}',
              if (code != null) 'code=${safeResolutionCode(code)}',
              if (code != null && status == StreamRuleResolutionStatus.browserFailure)
                resolutionFailureHint(status, diagnosticCode: safeResolutionCode(code)),
            ].join(' '),
          );
        },
        onStartupTiming: (timing) => reason = timing.failureCode,
        open: (handoff) async {
          lease = handoff;
          return true;
        },
      ),
    ), zoneValues: {StreamBrowserEvent: observeBrowser});
    final code = safeResolutionCode(reason);
    final failure = switch (result.outcome) {
      StreamOpenOutcome.cancelled => '诊断已取消',
      StreamOpenOutcome.superseded => '诊断已被替换',
      _ => result.failureHint ?? code ?? '未匹配',
    };
    if (result.outcome == StreamOpenOutcome.superseded) return;
    if (!matched) directory(null, failure);
    if (browser != null) {
      phases.add('WebView 抓页 ${browser.captureCalls}，嗅探 ${browser.sniffCalls}');
    }
    if (winner != null) phases.add('线路 $winner · 解析成功');
    emit(4, '嗅探/解析', matched ? phases.join('\n') : '跳过，未匹配章节');
    final sourceLabel = StreamSourceHealthStore.sanitizeLabel(
      rule.document.name,
      fallback: rule.document.id,
    );
    emit(
      5,
      '租约校验',
      lease != null && result.opened && winner != null
          ? '来源：$sourceLabel · 最终线路 $winner · 租约已建立，未验证播放器输出'
          : '来源：$sourceLabel · 未建立租约，$failure',
    );
  } finally {
    await lease?.release();
    source.session.closeOwnedOnce();
  }
}
