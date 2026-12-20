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

typedef StreamRuleDiagnosticProgress =
    void Function(StreamRuleDiagnosticStep step);

final class _CountingSniffer extends StreamWebViewSniffer {
  _CountingSniffer(this._inner);

  final StreamWebViewSniffer? _inner;
  int captureCalls = 0;
  int sniffCalls = 0;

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
    return inner.sniff(request);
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
    return inner.capturePage(request);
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
}) async {
  final runner = _DiagnosticRun(
    rule: rule,
    input: input,
    onProgress: onProgress,
    sniffer: _CountingSniffer(webViewSniffer),
    webViewAvailable: webViewSniffer != null,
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
  late final StreamTransportRuleHttpClient client;
  int _sessionSeq = 0;

  void _emit(int index, String title, String detail) {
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
    client = StreamTransportRuleHttpClient(transport);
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
    var selection = const StreamRuleChapterSelection(
      roadIndex: 0,
      episodeIndex: 0,
    );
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
                  'HTTP 状态：${response.statusCode}\n'
                  'WebView：${usedWebView ? '是' : '否'}',
            );
          } else {
            String? parseError;
            try {
              items = adapter.parseSearchResponse(rule, response);
            } on StreamRuleFormatException catch (error) {
              parseError = error.code;
            }
            if (items.isEmpty && rule.requiresWebview) {
              final captured = await _capturePage(
                request.uri,
                searchStage.responseFormat,
              );
              final capturedResponse = captured.response;
              if (captured.ok && capturedResponse != null) {
                try {
                  final reparsed = adapter.parseSearchResponse(
                    rule,
                    capturedResponse,
                  );
                  if (reparsed.isNotEmpty) {
                    items = reparsed;
                    usedWebView = true;
                  }
                } catch (_) {}
              }
            }
            if (items.isEmpty) {
              _emit(
                1,
                '搜索',
                '方法 ${request.method} 域名 ${request.uri.host}\n'
                    'HTTP 状态：${response.statusCode}\n'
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
                    'HTTP 状态：${response.statusCode}\n'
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
              if (match.tier != StreamMatchTier.exactAllowed)
                match.reason.name,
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
            if (roads.isEmpty && rule.requiresWebview) {
              final captured = await _capturePage(
                request.uri,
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
                } catch (_) {}
              }
            }
            if (roads.isEmpty) {
              _emit(
                3,
                '章节',
                'HTTP ${response.statusCode}；WebView：${usedWebView ? '是' : '否'}；'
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
              var chapterMatched = false;
              for (final result in roadMatches) {
                if (result.tier == StreamMatchTier.exactAllowed &&
                    result.uniqueAllowedChapterIndex != null) {
                  selection = StreamRuleChapterSelection(
                    roadIndex: result.roadIndex,
                    episodeIndex: result.uniqueAllowedChapterIndex!,
                  );
                  chapterMatched = true;
                  break;
                }
              }
              _emit(
                3,
                '章节',
                'HTTP ${response.statusCode}；WebView：${usedWebView ? '是' : '否'}\n'
                    '线路 ${roads.length} 条，集数 $episodeCount 集\n'
                    '前 3 章：${names.join(' | ')}\n'
                    '章节匹配：${chapterMatched ? '命中第 ${selection.episodeIndex + 1} 章' : '未命中'}',
              );
            }
          }
        }
      }

      if (matchedIndex < 0 || roads.isEmpty) {
        _emit(4, '嗅探/解析', '跳过：未找到匹配作品或章节');
        _emit(5, '租约校验', '跳过：无媒体候选');
        return;
      }
      final beforeCapture = sniffer.captureCalls;
      final beforeSniff = sniffer.sniffCalls;
      final resolver = StreamRuleResolver.forTransport(
        transport,
        requestTimeout: const Duration(seconds: 12),
        webViewSniffer: sniffer,
      );
      StreamRuleResolutionResult resolution;
      try {
        resolution = await resolver.resolve(
          rule: rule,
          keyword: input.title.trim(),
          workMatchIndex: StreamRuleCallbackWorkMatchIndex(
            (_) => matchedIndex,
          ),
          chapterSelection: selection,
          cancellation: cancellation,
        );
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
      _emit(5, '租约校验', await _validateLease(grant));
    } finally {
      transport.close();
    }
  }

  Future<({StreamRuleHttpResult result, bool usedWebView})> _fetchStage(
    StreamRuleTransportRequest request,
    StreamRuleResponseFormat responseFormat,
  ) async {
    var result = await client.send(request, cancellation: cancellation);
    if (!webViewAvailable || !_blocked(result)) {
      return (result: result, usedWebView: false);
    }
    final captured = await _capturePage(request.uri, responseFormat);
    if (captured.ok && captured.response != null) {
      return (result: captured, usedWebView: true);
    }
    return (result: result, usedWebView: false);
  }

  Future<StreamRuleHttpResult> _capturePage(
    Uri url,
    StreamRuleResponseFormat responseFormat,
  ) async {
    final captured = await captureStreamRulePage(
      sniffer: sniffer,
      url: url,
      approvedHosts: approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: const <String, String>{},
      timeout: const Duration(seconds: 30),
      cancel: cancellation,
      sessionId: 'diag-${rule.document.id}-${++_sessionSeq}',
    );
    if (captured.ok && captured.response != null) {
      return StreamRuleHttpResult.success(captured.response!);
    }
    return StreamRuleHttpResult.failure(
      captured.fetchStatus ?? StreamFetchStatus.protocolError,
    );
  }

  bool _blocked(StreamRuleHttpResult result) {
    if (result.ok && result.response != null) {
      final response = result.response!;
      if (response.statusCode == 403 || response.statusCode == 503) {
        return true;
      }
      return streamRuleLooksLikeChallenge(response.headers, response.bodyText);
    }
    final code = result.statusCode;
    return code == 403 || code == 503;
  }

  Future<String> _validateLease(StreamMediaLeaseGrant grant) async {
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
            return 'HLS 租约成功（manifest 已建立）';
          } on StreamMediaLeaseException catch (error) {
            return 'HLS 租约失败：StreamMediaLeaseError.${error.error.name}'
                '（${error.safeMessage}）'
                '${error.detailCode == null ? '' : '；detail=${error.detailCode}'}';
          } catch (error) {
            return 'HLS 租约失败：${_safeError(error)}';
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
            return 'Range 租约成功（固定 MP4 已通过探测）';
          } on StreamRangeLeaseException catch (error) {
            return 'Range 租约失败：StreamRangeLeaseError.${error.reason.name}'
                '（${error.safeMessage}）';
          } catch (error) {
            return 'Range 租约失败：${_safeError(error)}';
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
    for (final template in <String?>[stage.urlTemplate, stage.itemUrlTemplate]) {
      if (template == null) continue;
      final match = RegExp(
        r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)',
      ).firstMatch(template.trim());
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
