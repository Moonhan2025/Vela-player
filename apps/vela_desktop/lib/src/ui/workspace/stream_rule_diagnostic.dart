import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../media/remote/auth/stream_media_lease.dart';
import '../../media/remote/auth/stream_range_lease.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_episode_match.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../../media/webview_media_sniffer.dart';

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
  _CountingSniffer(this._inner);

  final StreamWebViewSniffer? _inner;
  int captureCalls = 0;
  int sniffCalls = 0;
  Map<String, Object> metrics = const {};
  WebViewPageResult? lastPage;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired =>
      _inner?.challengeRequired ?? const Stream<WebViewChallengeEvent>.empty();

  @override
  Stream<String> get challengeWindowClosed =>
      _inner?.challengeWindowClosed ?? const Stream<String>.empty();

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    sniffCalls += 1;
    final inner = _inner;
    if (inner == null) {
      return const WebViewSniffResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode,
      );
    }
    final result = await inner.sniff(request);
    metrics = result.diagnostics;
    return result;
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    captureCalls += 1;
    final inner = _inner;
    if (inner == null) {
      return const WebViewPageResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode,
      );
    }
    return lastPage = await inner.capturePage(request);
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    return await _inner?.showChallengeWindow(sessionId) ?? false;
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    await _inner?.hideChallengeWindow(sessionId);
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    await _inner?.cancelSession(sessionId);
  }
}

Future<void> runStreamRuleDiagnostic({
  required CompiledStreamRule rule,
  required StreamRuleDiagnosticInput input,
  required StreamRuleDiagnosticProgress onProgress,
  StreamWebViewSniffer? webViewSniffer,
  StreamRuleHttpClient? httpClient,
}) async {
  final runner = _DiagnosticRun(
    rule: rule,
    input: input,
    onProgress: onProgress,
    sniffer: _CountingSniffer(webViewSniffer),
    webViewAvailable: webViewSniffer != null,
    httpClient: httpClient,
  );
  await runner.run();
}

final class _DiagnosticRun {
  _DiagnosticRun({
    required this.rule,
    required this.input,
    required this.onProgress,
    required this.sniffer,
    required this.webViewAvailable,
    this.httpClient,
  });

  final CompiledStreamRule rule;
  final StreamRuleDiagnosticInput input;
  final StreamRuleDiagnosticProgress onProgress;
  final _CountingSniffer sniffer;
  final bool webViewAvailable;
  final StreamRequestCancellation cancellation = StreamRequestCancellation();
  final StreamRuleAdapter adapter = const StreamRuleAdapter();
  late final Set<String> approvedHosts;
  late final StreamTransport transport;
  final StreamRuleHttpClient? httpClient;
  late final StreamRuleHttpClient client;
  final notes = <String>[];

  List<StreamRuleSearchItem> _parseSearch(
    StreamRuleTransportResponse response,
  ) => adapter.parseSearchResponse(
    rule,
    response,
    onStats: (stats) {
      notes.add(
        '列表节点 ${stats.nodes}，缺名称 ${stats.missingName}，缺链接 ${stats.missingLink}，安全校验丢弃 ${stats.unsafe}',
      );
    },
  );

  String _http(int? code) => code == null || code == 0 ? '未知' : '$code';

  void _emit(int index, String title, String detail) {
    if (index == 4 && sniffer.metrics.isNotEmpty) {
      notes.add(
        sniffer.metrics.entries.map((e) => '${e.key}=${e.value}').join(' '),
      );
    }
    if (notes.isNotEmpty) {
      detail = [detail, ...notes].join('\n');
      notes.clear();
    }
    onProgress(
      StreamRuleDiagnosticStep(index: index, title: title, detail: detail),
    );
  }

  Future<void> run() async {
    approvedHosts = _approvedHosts(rule);
    transport = StreamTransport(
      allowedHosts: approvedHosts,
      addressPolicy: const StreamAddressPolicy.desktop(),
    );
    client = httpClient ?? StreamTransportRuleHttpClient(transport);
    final work = StreamEpisodeQuery(
      aliases: <String>[input.title.trim()],
      seasonNumber: input.season,
      kind: StreamEpisodeKind.episode,
      episodeNumber: input.episode,
      seasonEpisodeNumber: input.seasonEpisode,
    );
    var matchedIndex = -1;
    int? confirmedSeasonNumber;
    var items = <StreamRuleSearchItem>[];
    var roads = <StreamRuleChapterRoad>[];
    StreamRuleChapterSelection? selection;
    try {
      final searchStage = rule.stages[StreamRuleStageKind.search];
      if (searchStage == null) {
        _emit(1, '搜索', '失败：规则缺少搜索阶段');
      } else {
        StreamRuleTransportRequest? request;
        try {
          request = adapter.buildSearchRequest(
            rule,
            keyword: input.title.trim(),
          );
        } catch (error) {
          _emit(1, '搜索', '构建请求失败：${_safeError(error)}');
        }
        if (request != null) {
          var usedWebView = false;
          final fetched = await _fetchStage(
            request,
            searchStage.responseFormat,
          );
          usedWebView = usedWebView || fetched.usedWebView;
          final response = fetched.result.response;
          if (!fetched.result.ok || response == null) {
            _emit(
              1,
              '搜索',
              '方法 ${request.method} 域名 ${request.uri.host}\n'
                  'HTTP 请求失败：${fetched.result.status.name}'
                  '${fetched.result.statusCode == null ? '' : ' (${fetched.result.statusCode})'}\n'
                  'WebView：${usedWebView ? '是' : '否'}',
            );
          } else if (response.statusCode < 200 || response.statusCode >= 300) {
            _emit(
              1,
              '搜索',
              '方法 ${request.method} 域名 ${request.uri.host}\n'
                  'HTTP 状态：${_http(response.statusCode)}\n'
                  'WebView：${usedWebView ? '是' : '否'}',
            );
          } else {
            String? parseError;
            try {
              items = _parseSearch(response);
            } on StreamRuleFormatException catch (error) {
              parseError = error.code;
            }
            if (items.isEmpty &&
                !usedWebView &&
                request.method == 'GET' &&
                rule.requiresWebview &&
                webViewAvailable) {
              notes.add('回退原因 ${parseError ?? "空列表"}');
              usedWebView = true;
              final captured = await _capturePage(
                request,
                searchStage.responseFormat,
              );
              final capturedResponse = captured.response;
              if (captured.ok && capturedResponse != null) {
                try {
                  final reparsed = _parseSearch(capturedResponse);
                  if (reparsed.isNotEmpty) {
                    items = reparsed;
                    usedWebView = true;
                  }
                } catch (error) {
                  parseError = _safeError(error);
                  notes.add('二次解析失败 $parseError');
                }
              }
            }
            if (items.isEmpty) {
              _emit(
                1,
                '搜索',
                '方法 ${request.method} 域名 ${request.uri.host}\n'
                    'HTTP 状态：${_http(response.statusCode)}\n'
                    'WebView：${usedWebView ? '是' : '否'}\n'
                    '格式：${searchStage.responseFormat.name}；抠出 0 条'
                    '${parseError == null ? '' : '；解析错误：$parseError'}',
              );
            } else {
              final titles = items
                  .take(3)
                  .map((item) => item.name.trim().isEmpty ? '(无标题)' : item.name)
                  .toList();
              _emit(
                1,
                '搜索',
                '方法 ${request.method} 域名 ${request.uri.host}\n'
                    'HTTP 状态：${_http(response.statusCode)}\n'
                    'WebView：${usedWebView ? '是' : '否'}\n'
                    '格式：${searchStage.responseFormat.name}；抠出 ${items.length} 条\n'
                    '前 3 条：${titles.join(' | ')}',
              );
            }
          }
        }
      }

      if (items.isEmpty) {
        _emit(2, '匹配', '未匹配：搜索结果为空');
      } else {
        final matchResult = matchStreamSearchResults(
          work: work,
          candidates: <StreamSearchCandidate>[
            for (final item in items) StreamSearchCandidate(title: item.name),
          ],
        );
        final index = matchResult.uniqueAllowedIndex;
        if (matchResult.tier == StreamMatchTier.exactAllowed && index != null) {
          matchedIndex = index;
          final parsedSeason = matchResult.matches[index].parsedSeasonNumber;
          confirmedSeasonNumber =
              parsedSeason ?? (input.season == 1 ? 1 : null);
          _emit(
            2,
            '匹配',
            '命中：第 ${index + 1} 条「${items[index].name}」'
                '（exactAllowed；季=${parsedSeason ?? '未标注'}）',
          );
        } else {
          final reasons = <String>{
            for (final match in matchResult.matches)
              if (match.tier != StreamMatchTier.exactAllowed) match.reason.name,
          };
          _emit(
            2,
            '匹配',
            '未放行：${matchResult.tier.name}'
                '${reasons.isEmpty ? '' : '；原因：${reasons.join(', ')}'}',
          );
        }
      }

      if (matchedIndex < 0 ||
          !rule.stages.containsKey(StreamRuleStageKind.chapter)) {
        _emit(3, '章节', '跳过：未找到匹配作品或规则缺少章节阶段');
      } else {
        final selected = items[matchedIndex];
        final chapterStage = rule.stages[StreamRuleStageKind.chapter]!;
        StreamRuleTransportRequest? request;
        try {
          request = adapter.buildChapterRequest(
            rule,
            source: selected.source,
            detailUrl: selected.url,
            keyword: input.title.trim(),
          );
        } catch (error) {
          _emit(3, '章节', '构建请求失败：${_safeError(error)}');
        }
        if (request != null) {
          var usedWebView = false;
          final fetched = await _fetchStage(
            request,
            chapterStage.responseFormat,
          );
          usedWebView = usedWebView || fetched.usedWebView;
          final response = fetched.result.response;
          if (!fetched.result.ok ||
              response == null ||
              response.statusCode < 200 ||
              response.statusCode >= 300) {
            _emit(
              3,
              '章节',
              'HTTP 失败：${response?.statusCode ?? fetched.result.status.name}'
                  '${usedWebView ? '（WebView）' : ''}',
            );
          } else {
            String? parseError;
            try {
              roads = adapter.parseChapterRoadsResponse(rule, response);
            } on StreamRuleFormatException catch (error) {
              parseError = error.code;
            }
            if (roads.isEmpty &&
                !usedWebView &&
                request.method == 'GET' &&
                rule.requiresWebview &&
                webViewAvailable) {
              notes.add('回退原因 ${parseError ?? "空列表"}');
              usedWebView = true;
              final captured = await _capturePage(
                request,
                chapterStage.responseFormat,
              );
              final capturedResponse = captured.response;
              if (captured.ok && capturedResponse != null) {
                try {
                  final reparsed = adapter.parseChapterRoadsResponse(
                    rule,
                    capturedResponse,
                  );
                  if (reparsed.isNotEmpty) {
                    roads = reparsed;
                    usedWebView = true;
                  }
                } catch (error) {
                  parseError = _safeError(error);
                  notes.add('二次解析失败 $parseError');
                }
              }
            }
            if (roads.isEmpty) {
              _emit(
                3,
                '章节',
                'HTTP ${_http(response.statusCode)}；WebView：${usedWebView ? '是' : '否'}；'
                    '抠出 0 条线路'
                    '${parseError == null ? '' : '；解析错误：$parseError'}',
              );
            } else {
              final episodeCount = roads.fold<int>(
                0,
                (sum, road) => sum + road.episodes.length,
              );
              final names = <String>[
                for (final road in roads)
                  for (final episode in road.episodes) episode.name,
              ].take(3).toList();
              final chapterRoads = <StreamChapterRoad>[
                for (var i = 0; i < roads.length; i++)
                  StreamChapterRoad(
                    roadIndex: i,
                    roadNumber: roads[i].number,
                    roadName: roads[i].name,
                    chapterNames: <String>[
                      for (final episode in roads[i].episodes) episode.name,
                    ],
                  ),
              ];
              final roadMatches = matchStreamChapterRoads(
                work: work,
                roads: chapterRoads,
                confirmedSeasonNumber: confirmedSeasonNumber,
              );
              for (final result in roadMatches) {
                if (result.tier == StreamMatchTier.exactAllowed &&
                    result.uniqueAllowedChapterIndex != null) {
                  selection = StreamRuleChapterSelection(
                    roadIndex: result.roadIndex,
                    episodeIndex: result.uniqueAllowedChapterIndex!,
                  );
                  break;
                }
              }
              _emit(
                3,
                '章节',
                'HTTP ${_http(response.statusCode)}；WebView：${usedWebView ? '是' : '否'}\n'
                    '线路 ${roads.length} 条，集数 $episodeCount 集\n'
                    '前 3 章：${names.join(' | ')}\n'
                    '章节匹配：${selection != null ? '命中第 ${selection.episodeIndex + 1} 章' : '未命中'}',
              );
            }
          }
        }
      }

      if (matchedIndex < 0 || roads.isEmpty || selection == null) {
        _emit(4, '嗅探/解析', '跳过：未找到匹配作品或章节');
        _emit(5, '租约校验', '跳过：无媒体候选');
        return;
      }
      final beforeCapture = sniffer.captureCalls;
      final beforeSniff = sniffer.sniffCalls;
      final selectedChapter = selection;
      Future<StreamRuleResolutionResult> resolve(bool sniff) =>
          StreamRuleResolver(
            transport: client,
            approvedHosts: approvedHosts,
            adapter: const StreamRuleAdapter(preferDirectMedia: true),
            requestTimeout: rule.requiresWebview
                ? const Duration(milliseconds: 2500)
                : const Duration(seconds: 10),
            webViewSniffer: sniff ? sniffer : null,
          ).resolve(
            rule: rule,
            keyword: input.title.trim(),
            workMatchIndex: StreamRuleCallbackWorkMatchIndex(
              (_) => matchedIndex,
            ),
            chapterSelection: selectedChapter,
            preloadedWorkItem: items[matchedIndex],
            preloadedChapterRoads: roads,
            forceWebViewSniff: sniff,
            cancellation: cancellation,
          );
      StreamRuleResolutionResult resolution;
      try {
        resolution = await resolve(false);
        if (!resolution.ok && rule.requiresWebview && webViewAvailable) {
          notes.add('静态解析 ${resolution.status.name}，回退 WebView');
          resolution = await resolve(true);
        }
      } catch (error) {
        _emit(4, '嗅探/解析', '解析异常：${_safeError(error)}');
        _emit(5, '租约校验', '跳过：未获得媒体候选');
        return;
      }
      final captureDelta = sniffer.captureCalls - beforeCapture;
      final sniffDelta = sniffer.sniffCalls - beforeSniff;
      final webViewTriggered = captureDelta > 0 || sniffDelta > 0;
      final lease = resolution.lease;
      if (!resolution.ok || lease == null) {
        _emit(
          4,
          '嗅探/解析',
          'WebView 触发：${webViewTriggered ? '是（页面 $captureDelta / 嗅探 $sniffDelta）' : '否'}\n'
              '结果：${resolution.status.name}'
              '${resolution.fetchStatus == null ? '' : '；fetch=${resolution.fetchStatus!.name}'}'
              '${resolution.diagnosticCode == null ? '' : '；code=${resolution.diagnosticCode}'}',
        );
        _emit(5, '租约校验', '跳过：未获得媒体解析结果');
        return;
      }
      final consumption = lease.consume();
      final grant = consumption.grant;
      if (!consumption.granted || grant == null) {
        _emit(4, '嗅探/解析', '媒体租约消费失败：${consumption.status.name}');
        _emit(5, '租约校验', '跳过：媒体租约未授予');
        return;
      }
      _emit(
        4,
        '嗅探/解析',
        'WebView 触发：${webViewTriggered ? '是（页面 $captureDelta / 嗅探 $sniffDelta）' : '否'}\n'
            '媒体类型：${grant.kind.name}\n'
            '媒体特征：${_sanitizeUri(grant.mediaUri)}',
      );
      final checks = <String>[];
      for (final candidate in grant.candidates) {
        final result = await _validateLease(candidate);
        checks.add(result.message);
        if (result.ok) break;
      }
      _emit(5, '租约校验', checks.join('\n'));
    } finally {
      transport.close();
    }
  }

  Future<({StreamRuleHttpResult result, bool usedWebView})> _fetchStage(
    StreamRuleTransportRequest request,
    StreamRuleResponseFormat responseFormat,
  ) async {
    final result = await client.send(request, cancellation: cancellation);
    final code = result.response?.statusCode ?? result.statusCode;
    notes.add('首轮 HTTP ${_http(code)}（${result.status.name}）');
    if (!webViewAvailable || request.method != 'GET' || !_blocked(result)) {
      return (result: result, usedWebView: false);
    }
    notes.add(
      '回退原因 ${result.ok && code == 200 ? "页面验证" : code ?? result.status.name}',
    );
    final captured = await _capturePage(request, responseFormat);
    return (result: captured, usedWebView: true);
  }

  Future<StreamRuleHttpResult> _capturePage(
    StreamRuleTransportRequest request,
    StreamRuleResponseFormat responseFormat,
  ) async {
    sniffer.lastPage = null;
    final captured = await captureStreamRulePage(
      sniffer: sniffer,
      url: request.uri,
      approvedHosts: approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: request.headers,
      timeout: const Duration(seconds: 30),
      cancel: cancellation,
      sessionId: nextPageCaptureSessionId(rule),
    );
    final page = sniffer.lastPage;
    notes.add(
      'WebView HTTP ${_http(page?.statusCode)}，htmlLength=${page?.htmlLength ?? "未知"}，truncated=${page?.truncated ?? false}',
    );
    if (!captured.ok) {
      notes.add('抓页失败 ${captured.diagnosticCode ?? captured.status?.name}');
    }
    if (captured.ok && captured.response != null) {
      return StreamRuleHttpResult.success(captured.response!);
    }
    return StreamRuleHttpResult.failure(
      captured.fetchStatus ?? StreamFetchStatus.protocolError,
    );
  }

  bool _blocked(StreamRuleHttpResult result) {
    final response = result.response;
    final code = response?.statusCode ?? result.statusCode;
    return const {403, 429, 503, 520, 521, 522, 525}.contains(code) ||
        (response != null &&
            streamRuleLooksLikeChallenge(
              response.headers,
              response.bodyText,
            )) ||
        const {
          StreamFetchStatus.tlsError,
          StreamFetchStatus.unreachable,
          StreamFetchStatus.protocolError,
        }.contains(result.status);
  }

  Future<({bool ok, String message})> _validateLease(
    StreamMediaLeaseGrant grant,
  ) async {
    final mediaTransport = StreamTransport(
      allowedHosts: const <String>{},
      addressPolicy: const StreamAddressPolicy.desktop(),
      hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
    );
    try {
      switch (grant.kind) {
        case StreamMediaKind.hls:
          StreamMediaLease? mediaLease;
          try {
            mediaLease = await StreamMediaLease.start(
              transport: mediaTransport,
              sourceUri: grant.mediaUri,
              headers: grant.headers,
            );
            return (ok: true, message: 'HLS 租约成功（manifest 已建立）');
          } on StreamMediaLeaseException catch (error) {
            return (
              ok: false,
              message:
                  'HLS 租约失败：StreamMediaLeaseError.${error.error.name}'
                  '（${error.safeMessage}）'
                  '${error.detailCode == null ? '' : '；detail=${error.detailCode}'}',
            );
          } catch (error) {
            return (ok: false, message: 'HLS 租约失败：${_safeError(error)}');
          } finally {
            await mediaLease?.release();
          }
        case StreamMediaKind.mp4:
          StreamRangeLeaseManager? manager;
          StreamRangeLease? rangeLease;
          try {
            manager = StreamRangeLeaseManager(
              transport: mediaTransport,
              addressPolicy: const StreamAddressPolicy.desktop(),
            );
            rangeLease = await manager.open(
              sourceUri: grant.mediaUri,
              headers: grant.headers,
              cancellation: cancellation,
            );
            return (ok: true, message: 'Range 租约成功（固定 MP4 已通过探测）');
          } on StreamRangeLeaseException catch (error) {
            return (
              ok: false,
              message:
                  'Range 租约失败：StreamRangeLeaseError.${error.reason.name}'
                  '（${error.safeMessage}）',
            );
          } catch (error) {
            return (ok: false, message: 'Range 租约失败：${_safeError(error)}');
          } finally {
            await rangeLease?.release();
            await manager?.close();
          }
      }
    } finally {
      mediaTransport.close();
    }
  }

  String _sanitizeUri(Uri uri) {
    final extMatch = RegExp(r'(\.[A-Za-z0-9]{2,5})$').firstMatch(uri.path);
    final ext = extMatch?.group(1) ?? '无扩展名';
    return '${uri.scheme}://${uri.host} 路径特征：*$ext'
        '${uri.hasQuery ? '（含查询参数，已隐藏）' : ''}';
  }

  String _safeError(Object error) {
    if (error is StreamRuleFormatException) return error.code;
    return error.runtimeType.toString();
  }
}

Set<String> _approvedHosts(CompiledStreamRule rule) {
  final hosts = <String>{};
  final baseUri = rule.baseUri;
  if (baseUri != null && baseUri.host.isNotEmpty) {
    hosts.add(baseUri.host.toLowerCase());
  }
  for (final stage in rule.stages.values) {
    for (final template in <String?>[
      stage.urlTemplate,
      stage.itemUrlTemplate,
    ]) {
      if (template == null) continue;
      final match = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)')
          .firstMatch(template.trim());
      if (match == null) continue;
      final scheme = match.group(1)!.toLowerCase();
      if (scheme != 'http' && scheme != 'https') continue;
      final authority = match.group(2)!;
      if (authority.contains('@') || authority.contains('{')) continue;
      final colon = authority.indexOf(':');
      final host = colon >= 0 ? authority.substring(0, colon) : authority;
      if (host.isNotEmpty) hosts.add(host.toLowerCase());
    }
  }
  return Set<String>.unmodifiable(hosts);
}
