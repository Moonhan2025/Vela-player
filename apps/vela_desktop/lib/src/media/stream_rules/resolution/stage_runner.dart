import 'dart:async';
import 'dart:convert';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';
import '../../webview_media_sniffer.dart';
import '../direct_extract.dart';
import 'error_mapper.dart';
import 'media_extractor.dart';
import 'models.dart';
import 'webview_bridge.dart';

final class StreamRuleResolver {
  StreamRuleResolver({
    required this._transport,
    this.detailProbe = false,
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

  final bool detailProbe;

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
        resolutionFailure(
          StreamRuleResolutionStatus.cancelled,
          fetchStatus: StreamFetchStatus.cancelled,
        ),
      );
    }
    if (!rule.canResolve) {
      return Future<StreamRuleResolutionResult>.value(
        resolutionFailure(StreamRuleResolutionStatus.invalidRule),
      );
    }
    final internalCancel = StreamRequestCancellation();
    final detach = cancellation?.addListener(internalCancel.cancel);
    return _ResolutionRun(
      resolver: this,
      rule: rule,
      keyword: keyword,
      workMatchIndex: workMatchIndex,
      chapterSelection: chapterSelection,
      cancel: internalCancel,
      excludedMediaUrls: Set.unmodifiable(excludedMediaUrls),
      mode: detailProbe ? StreamResolutionMode.staticOnly
          : forceWebViewSniff ? StreamResolutionMode.browserRecovery : mode,
      onPhase: onPhase,
      preloadedWorkItem: preloadedWorkItem,
      preloadedChapterRoads: preloadedChapterRoads,
    ).execute().whenComplete(() => detach?.call());
  }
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

final class _FetchOutcome {
  const _FetchOutcome._({this.response, this.failure, this.captured = false});
  final bool captured;

  final StreamRuleTransportResponse? response;
  final StreamRuleResolutionResult? failure;

  bool get ok => failure == null && response != null;
}

final class _ResolutionRun {
  _ResolutionRun({
    required this.resolver,
    required this.rule,
    required this.keyword,
    required this.workMatchIndex,
    required this.chapterSelection,
    required this.cancel,
    required this.excludedMediaUrls,
    required this.mode,
    this.onPhase,
    this.preloadedWorkItem,
    this.preloadedChapterRoads,
  });

  final StreamRuleResolver resolver;
  final CompiledStreamRule rule;
  final String keyword;
  final StreamRuleWorkMatchIndex workMatchIndex;
  final StreamRuleChapterSelection chapterSelection;
  final StreamRequestCancellation cancel;
  final Set<String> excludedMediaUrls;
  late final _apiHosts = {...resolver._approvedHosts, ...rule.declaredPlayHosts};
  late final mediaValidator = MediaValidator(
    _apiHosts,
    excludedMediaUrls,
  );
  late final _bridge = ResolutionWebViewBridge(
    rule: rule,
    cancel: cancel,
    excludedMediaUrls: excludedMediaUrls,
    mediaValidator: mediaValidator,
    webViewSniffer: resolver._webViewSniffer,
    webViewTimeout: resolver._webViewTimeout,
    onWebViewChallengeRequired: resolver._onWebViewChallengeRequired,
  );
  final StreamResolutionMode mode;
  final StreamResolutionTrace? onPhase;
  final StreamRuleSearchItem? preloadedWorkItem;
  final List<StreamRuleChapterRoad>? preloadedChapterRoads;

  bool get _cancelled => cancel.isCancelled;

  bool get _canUseWebView =>
      mode != StreamResolutionMode.staticOnly &&
      resolver._webViewSniffer != null;

  StreamRuleResolutionResult _cancelledFailure() => resolutionFailure(
    StreamRuleResolutionStatus.cancelled,
    fetchStatus: StreamFetchStatus.cancelled,
  );

  StreamRuleResolutionResult _failure(StreamRuleResolutionStatus status) =>
      resolutionFailure(status);

  Future<StreamRuleResolutionResult> execute() async {
    final adapter = resolver._adapter;
    var invalidResponse = false;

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
        return mapRuleError(error);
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
      final searchStatusFailure = checkHttpStatus(searchResponse.statusCode);
      if (searchStatusFailure != null) return searchStatusFailure;
      if (_cancelled) return _cancelledFailure();

      var searchItems = <StreamRuleSearchItem>[];
      try {
        searchItems = adapter.parseSearchResponse(
          rule,
          _ruleParserResponse(searchResponse),
          onInvalidResponse: () => invalidResponse = true,
        );
      } on StreamRuleFormatException catch (error) {
        return mapRuleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (searchItems.isEmpty && !searchOutcome.captured &&
          _canUseWebView &&
          rule.requiresWebview &&
          searchRequest.method == 'GET') {
        final captured = await _captureStagePage(
          searchRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.search]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
        if (captured.failure?.status case StreamRuleResolutionStatus.challengeDetected ||
            StreamRuleResolutionStatus.siteBlocked || StreamRuleResolutionStatus.cancelled) {
          return captured.failure!;
        }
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
          } on StreamRuleFormatException catch (error) {
            return mapRuleError(error);
          } catch (_) {
            return _failure(StreamRuleResolutionStatus.parseFailed);
          }
        } else if (capturedResponse != null) {
          return checkHttpStatus(capturedResponse.statusCode)!;
        }
      }
      if (searchItems.isEmpty) {
        return _emptyDirectory(invalidResponse,StreamRuleResolutionStatus.noWorkMatch);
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

    invalidResponse = false;
    StreamRuleTransportRequest? chapterRequestCache;
    StreamRuleTransportRequest chapterPage() => chapterRequestCache ??=
        adapter.buildChapterRequest(rule, source: selected.source,
            detailUrl: selected.url, keyword: keyword);
    final preloadedRoads = preloadedChapterRoads;
    var roads = <StreamRuleChapterRoad>[];
    if (preloadedRoads != null && preloadedRoads.any((r) => r.episodes.isNotEmpty)) {
      roads = preloadedRoads;
    } else {
      final StreamRuleTransportRequest chapterRequest;
      try {
        chapterRequest = chapterPage();
      } on StreamRuleFormatException catch (error) {
        return mapRuleError(error);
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
      final chapterStatusFailure = checkHttpStatus(chapterResponse.statusCode);
      if (chapterStatusFailure != null) return chapterStatusFailure;
      if (_cancelled) return _cancelledFailure();

      try {
        roads = adapter.parseChapterRoadsResponse(
          rule,
          _ruleParserResponse(chapterResponse),
          preserveExplicitRoads: !rule.requiresWebview,
          onInvalidResponse: () => invalidResponse = true,
        );
      } on StreamRuleFormatException catch (error) {
        return mapRuleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (roads.isEmpty && !chapterOutcome.captured &&
          _canUseWebView &&
          rule.requiresWebview &&
          chapterRequest.method == 'GET') {
        final captured = await _captureStagePage(
          chapterRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
        if (captured.failure?.status case StreamRuleResolutionStatus.challengeDetected ||
            StreamRuleResolutionStatus.siteBlocked || StreamRuleResolutionStatus.cancelled) {
          return captured.failure!;
        }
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
          } on StreamRuleFormatException catch (error) {
            return mapRuleError(error);
          } catch (_) {
            return _failure(StreamRuleResolutionStatus.parseFailed);
          }
        } else if (capturedResponse != null) {
          return checkHttpStatus(capturedResponse.statusCode)!;
        }
      }
      if (roads.isEmpty) {
        return _emptyDirectory(invalidResponse,StreamRuleResolutionStatus.noChapters);
      }
    }
    final selectedRoad = roads.where((r) => r.index == chapterSelection.roadIndex).firstOrNull;
    if (chapterSelection.roadIndex < 0 ||
        chapterSelection.episodeIndex < 0 ||
        selectedRoad == null) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final road = selectedRoad;
    if (chapterSelection.episodeIndex >= road.episodes.length) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final chapter = road.episodes[chapterSelection.episodeIndex];

    final playStage = rule.stages[StreamRuleStageKind.play];
    final chapterStage = rule.stages[StreamRuleStageKind.chapter];
    late final Map<String, String> variables;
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
          variables = _playVariables(selected, road, chapter);
          pageRequest = adapter.buildRequest(
            rule,
            StreamRuleStageKind.play,
            variables,
          );
        }
      } on StreamRuleFormatException catch (error) {
        return mapRuleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
    } else {
      final layout = chapterStage?.chapterConfig?.layout;
      final pageFromChapterUrl =
          layout == null ||
          layout == StreamRuleChapterLayout.itemList ||
          layout == StreamRuleChapterLayout.xpathRoads ||
          chapterStage?.chapterConfig?.episodeUrlTemplate != null;
      if (!pageFromChapterUrl || chapter.url == null) {
        return _failure(StreamRuleResolutionStatus.invalidRule);
      }
      final StreamRuleTransportRequest expanded;
      try {
        expanded = chapterPage();
      } on StreamRuleFormatException catch (error) {
        return mapRuleError(error);
      }
      pageRequest = StreamRuleTransportRequest(
        stage: StreamRuleStageKind.play,
        format: StreamRuleRequestFormat.xpath,
        method: 'GET',
        uri: chapter.url!,
        headers: expanded.headers,
      );
    }

    // Validate even browser-only retries. A POST or policy rejection must
    // never be replayed as an unrestricted GET.
    final invalid = _validateOutbound(pageRequest);
    if (invalid != null) return invalid;
    StreamRuleTransportResponse? pageResponse;
    MediaCandidate? media;
    _bridge.expandedHeaders = pageRequest.headers;
    var mediaHeaders = _bridge.mediaGrantHeaders();

    Future<StreamRuleResolutionResult?> staticPage() async {
      var step = playStage;
      while (true) {
        final outcome = await _fetch(pageRequest);
        if (!outcome.ok) return outcome.failure!;
        pageResponse = outcome.response!;
        final httpError = checkHttpStatus(pageResponse!.statusCode);
        if (httpError != null) return httpError;
        if (_cancelled) return _cancelledFailure();
        if (!rule.preferHttpApi) break;
        final body = pageResponse!;
        if (utf8.encode(body.bodyText).length > resolver._maxPageBytes) {
          return resolutionFailure(
            StreamRuleResolutionStatus.transportFailure,
            fetchStatus: StreamFetchStatus.responseTooLarge,
          );
        }
        final base = mediaValidator.mediaBaseUri(body, pageRequest.uri);
        if (base == null || StreamRuleSafety.hasCredentials(base)) {
          return _failure(StreamRuleResolutionStatus.unsafeMedia);
        }
        if (body.finalUri == null) {
          pageResponse = StreamRuleTransportResponse(
            statusCode: body.statusCode,
            headers: body.headers,
            bodyText: body.bodyText,
            finalUri: base,
          );
        }
        final next = step?.nextPlayStage;
        if (next == null) break;
        try {
          final values = adapter.parsePlayApiValues(step!, body);
          if (values.containsKey('nextUrl')) {
            values['nextUrl'] = StreamRuleUrlGuard.resolveUrl(
              values['nextUrl']!,
              baseUri: base,
            ).toString();
          }
          variables.addAll(values);
          pageRequest = adapter.buildStageRequest(rule, next, variables);
          _bridge.expandedHeaders = pageRequest.headers;
          mediaHeaders = _bridge.mediaGrantHeaders();
          step = next;
        } on StreamRuleFormatException catch (error) {
          return mapRuleError(error);
        } catch (_) {
          return _failure(StreamRuleResolutionStatus.parseFailed);
        }
      }
      var sawUnsafe = false;
      if (declarativeLines) {
        final pageBody = pageResponse!;
        final List<StreamRulePlayLine> lines;
        try {
          lines = adapter.parsePlayResponse(
            rule,
            _ruleParserResponse(pageBody),
          );
        } on StreamRuleFormatException catch (error) {
          return mapRuleError(error);
        } catch (_) {
          return _failure(StreamRuleResolutionStatus.parseFailed);
        }
        if (lines.isNotEmpty) {
          final baseUri = mediaValidator.mediaBaseUri(
            pageBody,
            pageRequest.uri,
          );
          if (baseUri == null) {
            return _failure(StreamRuleResolutionStatus.unsafeMedia);
          } else {
            for (final line in lines) {
              final validation = mediaValidator.validateMediaUri(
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
          return resolutionFailure(
            StreamRuleResolutionStatus.transportFailure,
            fetchStatus: StreamFetchStatus.responseTooLarge,
          );
        }
        final block = streamRuleBlockCode(pageBody.headers, pageBody.bodyText,
            statusCode: pageBody.statusCode);
        if (block != null) return mapRuleError(StreamRuleFormatException(block));
        if (resolver.detailProbe) {
          final base = mediaValidator.mediaBaseUri(pageBody, pageRequest.uri);
          if (base == null) return _failure(StreamRuleResolutionStatus.unsafeMedia);
          final hint = extractDirectMedia(pageBody.bodyText, base, playerOnly: true);
          if (hint == null) return _failure(StreamRuleResolutionStatus.noMedia);
          media = mediaValidator.validateMediaUri(hint.toString(), baseUri: base, declaredType: null).candidate;
          return media == null ? _failure(StreamRuleResolutionStatus.unsafeMedia) : null;
        }
        final staticTags = extractStaticMediaTags(pageBody.bodyText);
        final direct = adapter.preferDirectMedia
            ? adapter.directMediaUri(pageBody, baseUri: pageRequest.uri)
            : null;
        final tags = [
          if (direct != null) StaticMediaTag(src: direct.toString()),
          ...staticTags,
          ...extractInlinePlayerMediaUrls(pageBody.bodyText),
        ];
        if (tags.isNotEmpty) {
          final baseUri = mediaValidator.mediaBaseUri(
            pageBody,
            pageRequest.uri,
          );
          if (baseUri == null) {
            return _failure(StreamRuleResolutionStatus.unsafeMedia);
          } else {
            for (final tag in tags) {
              // A raw rule preview can supply markup with no network origin.
              // Only playback or a fetched page with an approved final URI
              // provides a runtime context for credentials in static tags.
              if (!adapter.preferDirectMedia &&
                  pageBody.finalUri == null &&
                  StreamRuleSafety.containsSecretValue(tag.src)) {
                sawUnsafe = true;
                continue;
              }
              final validation = mediaValidator.validateMediaUri(
                tag.src,
                baseUri: baseUri,
                declaredType: tag.type,
              );
              if (validation.candidate != null) {
                final candidate = validation.candidate!;
                if (media == null) {
                  media = candidate;
                } else if (candidate.uri != media!.uri &&
                    !_bridge.alternatives.any(
                      (e) => e.mediaUri == candidate.uri,
                    )) {
                  _bridge.alternatives = [
                    ..._bridge.alternatives,
                    WebViewSniffResult.found(
                      mediaUrl: candidate.uri.toString(),
                      mediaKind: candidate.kind,
                      headers: mediaHeaders,
                    ),
                  ];
                  if (_bridge.alternatives.length >= 11) break;
                }
              }
              if (validation.unsafe) sawUnsafe = true;
            }
          }
        }
      }
      if (media != null) return null;
      return _failure(
        sawUnsafe
            ? StreamRuleResolutionStatus.unsafeMedia
            : StreamRuleResolutionStatus.noMedia,
      );
    }

    final replayable =
        !rule.preferHttpApi && _canUseWebView && pageRequest.method == 'GET';
    if (mode == StreamResolutionMode.browserRecovery && !replayable) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    }
    // A validated browser-only GET needs no speculative player-shell fetch.
    // POST, HTTP APIs, static prefetch and callers without a browser stay HTTP.
    final directBrowser = replayable && rule.requiresWebview;
    if (!rule.preferHttpApi && pageRequest.method == 'GET' &&
        RegExp(r'\.(mp4|m3u8)$', caseSensitive: false).hasMatch(pageRequest.uri.path)) {
      final hint = directMediaHint(pageRequest.uri, excludedMediaUrls: excludedMediaUrls);
      if (hint == null) return _failure(StreamRuleResolutionStatus.unsafeMedia);
      media = mediaValidator.validateMediaUri(hint.toString(), baseUri: hint, declaredType: null).candidate;
      if (media == null) return _failure(StreamRuleResolutionStatus.unsafeMedia);
    } else if (resolver.detailProbe && !rule.preferHttpApi &&
        (pageRequest.method != 'GET' || declarativeLines ||
            RegExp(r'\.(?:m4v|webm|mkv|mov|flv|ts|m4s|mpd)$', caseSensitive: false).hasMatch(pageRequest.uri.path))) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    } else if (mode != StreamResolutionMode.browserRecovery && !directBrowser) {
      final failure = await staticPage();
      onPhase?.call(
        StreamResolutionPhase.staticPage,
        failure?.status ?? StreamRuleResolutionStatus.ok,
        failure?.httpStatusCode ?? pageResponse?.statusCode,
        failure?.fetchStatus,
        failure?.diagnosticCode,
      );
      // An explicit manual choice owns the visible verification flow. Do
      // not obscure HTTP challenge evidence with a second headless attempt.
      final policy = Zone.current[StreamAddressPolicy] as StreamAddressPolicy?;
      if (failure != null && policy?.manualVerification != null && policy?.ruleRoute?.rule == rule &&
          (failure.status == StreamRuleResolutionStatus.challengeDetected ||
           failure.status == StreamRuleResolutionStatus.siteBlocked ||
           failure.httpStatusCode == 403)) {
        return failure;
      }
      if (failure != null && (!replayable || !_mayObserve(failure))) {
        return failure;
      }
    }
    if (_cancelled) return _cancelledFailure();
    if (media == null && mode == StreamResolutionMode.staticOnly) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    }
    if (media == null) {
      final sniffed = await _bridge.sniffWebView(
        _pageUriForSniff(pageResponse, pageRequest),
      );
      final failure = sniffed.failure;
      onPhase?.call(
        StreamResolutionPhase.browser,
        failure?.status ?? StreamRuleResolutionStatus.ok,
        failure?.httpStatusCode,
        failure?.fetchStatus,
        failure?.diagnosticCode,
      );
      if (failure != null) return failure;
      media = sniffed.candidate;
      if (sniffed.headers != null) mediaHeaders = sniffed.headers!;
    }
    final candidate = media;
    if (candidate == null) return _failure(StreamRuleResolutionStatus.noMedia);
    final now = resolver._clock();
    return resolutionSuccess(
      mediaUri: candidate.uri,
      alternatives: List.unmodifiable(_bridge.alternatives),
      kind: candidate.kind,
      workName: selected.name,
      roadName: road.name.trim().isEmpty
          ? '线路 ${road.number}'
          : road.name.trim(),
      chapterName: chapter.name,
      headers: mediaHeaders,
      createdAt: now,
      expiresAt: now.add(resolver._leaseTtl),
      clock: resolver._clock,
      afterLeaseRejection: switch (mode) {
        StreamResolutionMode.staticOnly => StreamResolutionMode.automatic,
        StreamResolutionMode.automatic
            when replayable && rule.requiresWebview =>
          StreamResolutionMode.browserRecovery,
        _ => null,
      },
    );
  }

  StreamRuleResolutionResult _emptyDirectory(bool invalidResponse, StreamRuleResolutionStatus empty) =>
      invalidResponse
          ? resolutionFailure(StreamRuleResolutionStatus.parseFailed,
              diagnosticCode: 'unexpected_api_response')
          : _failure(empty);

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
    if (capture.ok) return _FetchOutcome._(response: capture.response!, captured: true);
    return _FetchOutcome._(
      failure: resolutionFailure(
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

  bool _mayObserve(StreamRuleResolutionResult failure) =>
      switch (failure.status) {
        StreamRuleResolutionStatus.noMedia ||
        StreamRuleResolutionStatus.challengeDetected => true,
        StreamRuleResolutionStatus.parseFailed ||
        StreamRuleResolutionStatus.timeout => rule.requiresWebview,
        StreamRuleResolutionStatus.httpError => _isWebViewFallbackHttpStatus(
          failure.httpStatusCode ?? 0,
        ),
        StreamRuleResolutionStatus.transportFailure =>
          failure.fetchStatus == StreamFetchStatus.tlsError ||
              failure.fetchStatus == StreamFetchStatus.unreachable ||
              failure.fetchStatus == StreamFetchStatus.protocolError,
        _ => false,
      };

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
      return streamRuleLooksLikeChallenge(response.headers, response.bodyText,
          statusCode: response.statusCode);
    }
    final failure = outcome.failure;
    return failure != null &&
        failure.status != StreamRuleResolutionStatus.timeout &&
        _mayObserve(failure);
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

  Map<String, String> _playVariables(
    StreamRuleSearchItem selected,
    StreamRuleChapterRoad road,
    StreamRuleChapter chapter,
  ) {
    return <String, String>{
      ...resolver._adapter.episodeVariables(selected.source ?? selected.id ?? '',chapter),
      'roadNumber': '${road.number}',
      'roadIndex': '${road.index}',
    };
  }

  StreamRuleResolutionResult? _validateOutbound(
    StreamRuleTransportRequest request,
  ) {
    if (request.method != 'GET' && request.method != 'POST') {
      return resolutionFailure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final uri = request.uri;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return resolutionFailure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.schemeNotAllowed,
      );
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri) ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return resolutionFailure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final host = uri.host.toLowerCase();
    final hosts = request.stage == StreamRuleStageKind.play && scheme == 'https'
        ? _apiHosts : resolver._approvedHosts;
    if (host.endsWith('.') || !hosts.contains(host)) {
      return resolutionFailure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.hostNotAllowed,
      );
    }
    for (final entry in request.headers.entries) {
      try {
        StreamRuleSafety.validateHeader(entry.key, entry.value);
      } on StreamRuleFormatException {
        return resolutionFailure(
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
      return Future<_FetchOutcome>.value(_FetchOutcome._(failure: validation));
    }
    final local = StreamRequestCancellation();
    final completer = Completer<_FetchOutcome>();
    late final Timer timer;
    timer = Timer(resolver._requestTimeout, () {
      if (completer.isCompleted) return;
      completer.complete(
        _FetchOutcome._(
          failure: resolutionFailure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
          ),
        ),
      );
      local.cancel();
    });
    unawaited(
      cancel.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        local.cancel();
        timer.cancel();
        completer.complete(_FetchOutcome._(failure: _cancelledFailure()));
      }),
    );
    Future<StreamRuleHttpResult>.sync(
      () => resolver._transport.send(request, cancellation: local),
    ).then(
      (StreamRuleHttpResult result) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(_mapHttpResult(result, request.uri));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          _FetchOutcome._(
            failure: resolutionFailure(
              StreamRuleResolutionStatus.transportFailure,
              fetchStatus: StreamFetchStatus.protocolError,
            ),
          ),
        );
      },
    );
    return completer.future;
  }

  _FetchOutcome _mapHttpResult(StreamRuleHttpResult result, Uri requested) {
    final response = result.response;
    if (result.ok && response != null) {
      final uri = response.finalUri;
      if (uri != null &&
          (!StreamRuleUrlGuard.isSafeUri(uri) ||
              (requested.scheme == 'https' && uri.scheme != 'https') ||
              StreamRuleSafety.hasCredentials(uri) ||
              uri.hasFragment ||
              uri.userInfo.isNotEmpty ||
              !{'http', 'https'}.contains(uri.scheme) ||
              !(resolver._approvedHosts.contains(uri.host.toLowerCase()) ||
                uri.origin == requested.origin && _apiHosts.contains(uri.host)))) {
        return _FetchOutcome._(
          failure: resolutionFailure(
            StreamRuleResolutionStatus.unsafeMedia,
            fetchStatus: StreamFetchStatus.blockedRedirect,
          ),
        );
      }
      if (response.statusCode >= 400) {
        final block = streamRuleBlockCode(response.headers, response.bodyText,
            statusCode: response.statusCode);
        if (block != null) {
          return _FetchOutcome._(failure: mapRuleError(StreamRuleFormatException(block)));
        }
      }
      return _FetchOutcome._(response: response);
    }
    if (result.blockCode case final block?) {
      return _FetchOutcome._(failure: mapRuleError(StreamRuleFormatException(block)));
    }
    final fetchStatus = result.status;
    final status = switch (fetchStatus) {
      StreamFetchStatus.cancelled => StreamRuleResolutionStatus.cancelled,
      StreamFetchStatus.timeout => StreamRuleResolutionStatus.timeout,
      StreamFetchStatus.httpError => StreamRuleResolutionStatus.httpError,
      _ => StreamRuleResolutionStatus.transportFailure,
    };
    return _FetchOutcome._(
      failure: resolutionFailure(
        status,
        fetchStatus: fetchStatus,
        httpStatusCode: result.statusCode,
      ),
    );
  }
}
