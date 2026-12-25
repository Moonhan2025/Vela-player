import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:vela_core/vela_core.dart';

import '../stream_directory_discovery.dart';
import '../stream_open_budget.dart';
import '../stream_play_request.dart';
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

  Future<void> run(CompiledStreamRule rule, StreamRuleDiagnosticInput input,
      StreamRuleDiagnosticProgress onProgress) => runZoned(
    () => runStreamRuleDiagnostic(
      rule: rule, input: input, onProgress: onProgress, webViewSniffer: _browser,
    ),
    zoneValues: {
      MethodChannelWebViewSniffer: _browser,
      StreamRuleRoute: StreamRuleRoute(rule),
    },
  );

  Future<void> dispose() => _browser.dispose();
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
  Map<String, Object> metrics = const {};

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
    final result = await _inner.sniff(request);
    metrics = result.diagnostics;
    return result;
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
  List<String> notes() =>
      stage == StreamRuleStageKind.search ? search : chapters;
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
            'WebView HTTP ${page.statusCode}，htmlLength=${page.htmlLength ?? 0}，truncated=${page.truncated}',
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
  StreamPlayOpenHandoff? lease;
  try {
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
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
              phase.name,
              status.name,
              if (http != null) 'HTTP $http',
              if (fetch != null) 'fetch=${fetch.name}',
              if (code != null && RegExp(r'^[a-z_0-9:]{1,64}$').hasMatch(code))
                'code=$code',
            ].join(' '),
          );
        },
        onStartupTiming: (timing) => reason = timing.failureCode,
        open: (handoff) async {
          lease = handoff;
          return true;
        },
      ),
    );
    final raw = result.failureHint ?? reason ?? '未匹配';
    final depth = RegExp(r':iframe:([0-9]+)$').firstMatch(raw)?[1];
    final failure = depth == null ? raw : '播放器位于第$depth层页面';
    if (!matched) directory(null, failure);
    if (browser != null) {
      phases.add('WebView 抓页 ${browser.captureCalls}，嗅探 ${browser.sniffCalls}');
      phases.addAll(browser.metrics.entries.map((e) => '${e.key}=${e.value}'));
    }
    emit(4, '嗅探/解析', matched ? phases.join('\n') : '跳过，未匹配章节');
    final sourceLabel = StreamSourceHealthStore.sanitizeLabel(
      rule.document.name,
      fallback: rule.document.id,
    );
    emit(
      5,
      '租约校验',
      lease != null
          ? '来源：$sourceLabel · 租约已建立，未验证播放器输出'
          : '来源：$sourceLabel · 未建立租约，$failure',
    );
  } finally {
    await lease?.release();
    source.session.closeOwnedOnce();
  }
}
