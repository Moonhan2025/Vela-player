import 'dart:async';
import 'dart:convert';

import '../../remote/auth/stream_transport.dart';
import '../../stream_rule_adapter.dart';
import '../../webview_media_sniffer.dart';
import '../direct_extract.dart';
import 'error_mapper.dart';
import 'media_extractor.dart';
import 'models.dart';
import 'tls_fallback.dart';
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
  }) : _approvedHosts = normalizeApprovedHosts(approvedHosts),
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

  Future<StreamRuleResolutionResult> resolve({
    required CompiledStreamRule rule,
    required String keyword,
    required StreamRuleWorkMatchIndex workMatchIndex,
    required StreamRuleChapterSelection chapterSelection,
    StreamRequestCancellation? cancellation,
    StreamTlsFallbackState? tls,
    Set<String>? failedPages,
    Set<String> excludedMediaUrls = const {},
    bool forceWebViewSniff = false,
    bool tryStaticFirst = false,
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
    final policy = Zone.current[StreamAddressPolicy] as StreamAddressPolicy?;
    final state = tls ?? StreamTlsFallbackState(rule, policy?.ruleRoute);
    return _ResolutionRun(
      tls: state,
      tryStaticFirst: tryStaticFirst,
      failedPages: failedPages,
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
    ).execute().whenComplete(() {
      detach?.call();
      if (tls == null) state.clear();
    });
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
  const _FetchOutcome._({this.response, this.failure, this.captured = false, this.tlsRetry = false});
  final bool captured, tlsRetry;

  final StreamRuleTransportResponse? response;
  final StreamRuleResolutionResult? failure;

  bool get ok => failure == null && response != null;
}

final class _ResolutionRun {
  _ResolutionRun({
    required this.resolver,
    required this.tls,
    required this.tryStaticFirst,
    required this.failedPages,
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
  final StreamTlsFallbackState tls;
  final bool tryStaticFirst;
  final Set<String>? failedPages;
  final _elapsed = Stopwatch()..start();
  Duration get _remaining {
    final limit = resolver._webViewTimeout;
    if (resolver._webViewSniffer is BudgetedWebViewSniffer) return limit;
    final left = resolver._requestTimeout - _elapsed.elapsed;
    return left < limit ? left : limit;
  }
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

  bool get _cancelled => cancel.isCancelled || !tls.current || !identical(tls.rule, rule);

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
    if (_cancelled) return _cancelledFailure();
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

      if (searchOutcome.tlsRetry) tls.confirmBrowser(searchRequest.uri);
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
      if (chapterOutcome.tlsRetry) tls.confirmBrowser(chapterRequest.uri);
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
    _bridge.expandedHeaders = pageRequest.headers;
    var mediaHeaders = _bridge.mediaGrantHeaders();
    String pageKey(Uri uri) => browserPageKey(uri, pageRequest.method, mediaHeaders);
    if (!rule.preferHttpApi && failedPages?.contains(pageKey(pageRequest.uri)) == true) {
      return _failure(StreamRuleResolutionStatus.browserFailure);
    }
    StreamRuleTransportResponse? pageResponse;
    MediaCandidate? media;
    var capturedApi = false;

    Future<StreamRuleResolutionResult?> fetchPage() async {
      var step = playStage;
      while (true) {
        final outcome = rule.preferHttpApi
            ? await _fetchStage(pageRequest, responseFormat: StreamRuleResponseFormat.api, apiStep: step)
            : await _fetch(pageRequest);
        capturedApi = outcome.tlsRetry;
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
          if (capturedApi) tls.confirmBrowser(pageRequest.uri);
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
      return null;
    }

    StreamRuleResolutionResult? parsePage({bool tlsPage = false}) {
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
          if (capturedApi) tls.confirmBrowser(pageRequest.uri);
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
      }
      if (!declarativeLines || tlsPage && media == null) {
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
        final direct = adapter.preferDirectMedia || tlsPage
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
        !rule.preferHttpApi && _canUseWebView && StreamTlsFallbackState.readOnly(pageRequest);
    if (mode == StreamResolutionMode.browserRecovery && !replayable) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    }
    // A validated browser-only GET needs no speculative player-shell fetch.
    // POST, HTTP APIs, static prefetch and callers without a browser stay HTTP.
    final known = replayable && tls.prefersBrowser(pageRequest.uri);
    final denied = known ? tls.rejection(pageRequest, available: true) : null;
    final prefer = known && denied == null;
    var tlsSniff = prefer;
    final directBrowser = replayable && (rule.requiresWebview && !tryStaticFirst || prefer);
    if (!rule.preferHttpApi && pageRequest.method == 'GET' &&
        RegExp(r'\.(mp4|m3u8)$', caseSensitive: false).hasMatch(pageRequest.uri.path)) {
      final hint = directMediaHint(pageRequest.uri, excludedMediaUrls: excludedMediaUrls);
      if (hint == null) return _failure(StreamRuleResolutionStatus.unsafeMedia);
      media = mediaValidator.validateMediaUri(hint.toString(), baseUri: hint, declaredType: null).candidate;
      if (media == null) return _failure(StreamRuleResolutionStatus.unsafeMedia);
    } else if (denied != null && (directBrowser || mode == StreamResolutionMode.browserRecovery)) {
      return _tlsRejected(pageRequest, denied);
    } else if (resolver.detailProbe && !rule.preferHttpApi &&
        (pageRequest.method != 'GET' || declarativeLines ||
            RegExp(r'\.(?:m4v|webm|mkv|mov|flv|ts|m4s|mpd)$', caseSensitive: false).hasMatch(pageRequest.uri.path))) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    } else if (mode != StreamResolutionMode.browserRecovery && !directBrowser) {
      final failure = await fetchPage() ?? parsePage();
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
      if (failure?.fetchStatus == StreamFetchStatus.tlsError && !rule.preferHttpApi &&
          mode != StreamResolutionMode.staticOnly) {
        final code = tls.rejection(pageRequest, available: _canUseWebView);
        if (code != null) return _tlsRejected(pageRequest, code);
        tlsSniff = true;
      }
      if (failure != null && (!replayable || !_mayObserve(failure))) {
        return failure;
      }
    }
    if (_cancelled) return _cancelledFailure();
    if (media == null && mode == StreamResolutionMode.staticOnly) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    }
    void reportBrowser(Uri page, StreamRuleResolutionResult? failure) {
      onPhase?.call(StreamResolutionPhase.browser, failure?.status ?? StreamRuleResolutionStatus.ok,
          failure?.httpStatusCode, failure?.fetchStatus, failure?.diagnosticCode);
      final code = failure?.diagnosticCode?.split(':').first;
      if (failure?.status == StreamRuleResolutionStatus.browserFailure &&
          (code == 'webview_iframe_failed' || code == 'navigation_failed' ||
              code?.startsWith('navigation_failed(') == true)) {
        failedPages?.addAll([pageKey(pageRequest.uri), pageKey(page)]);
      }
    }

    if (media == null && denied != null) return _tlsRejected(pageRequest, denied);
    if (media == null && tlsSniff) {
      (prefer ? StreamBrowserEvent.reuseTls : StreamBrowserEvent.retryTls).report(pageRequest.stage);
      final capture = await _captureStagePage(
        pageRequest, responseFormat: StreamRuleResponseFormat.xpath, tlsRetry: true,
      );
      if (_cancelled) return _cancelledFailure();
      if (!capture.ok) {
        reportBrowser(pageRequest.uri, capture.failure);
        return capture.failure!;
      }
      // Only the protected capture proves a same-origin HTTPS final URL.
      pageResponse = capture.response!;
      tls.confirmBrowser(pageRequest.uri);
      final failure = parsePage(tlsPage: true);
      if (failure?.status != StreamRuleResolutionStatus.noMedia) {
        reportBrowser(pageRequest.uri, failure);
        if (failure != null) return failure;
      }
    }
    if (media == null) {
      if (tlsSniff && _remaining <= Duration.zero) return _failure(StreamRuleResolutionStatus.timeout);
      final page = _pageUriForSniff(pageResponse, pageRequest);
      if (failedPages?.contains(pageKey(page)) == true) return _failure(StreamRuleResolutionStatus.browserFailure);
      final sniffed = await _bridge.sniffWebView(
        page, timeout: tlsSniff ? _remaining : null,
      );
      if (_cancelled) return _cancelledFailure();
      final failure = sniffed.failure;
      reportBrowser(page, failure);
      if (failure != null) {
        if (!tlsSniff || failure.fetchStatus != null) return failure;
        return resolutionFailure(failure.status, fetchStatus: StreamFetchStatus.tlsError,
            diagnosticCode: failure.diagnosticCode);
      }
      if (_cancelled) return _cancelledFailure();
      media = sniffed.candidate;
      if (sniffed.headers != null) mediaHeaders = sniffed.headers!;
    }
    if (_cancelled) return _cancelledFailure();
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

  StreamRuleResolutionResult _tlsRejected(StreamRuleTransportRequest request, String code) {
    StreamTlsFallbackState.reportRejection(request.stage, code);
    return resolutionFailure(StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.tlsError, diagnosticCode: code);
  }

  Future<_FetchOutcome> _fetchStage(
    StreamRuleTransportRequest request, {
    required StreamRuleResponseFormat responseFormat,
    CompiledStreamRuleStage? apiStep,
  }) async {
    final invalid = _validateOutbound(request);
    if (invalid != null) return _FetchOutcome._(failure: invalid);
    if (_cancelled) return _FetchOutcome._(failure: _cancelledFailure());
    String? rejection() => tls.rejection(request, available: _canUseWebView, apiStep: apiStep);
    final reuse = _canUseWebView && tls.prefersBrowser(request.uri) && rejection() == null;
    if (!reuse) {
      final initial = await _fetch(request);
      if (_cancelled) return _FetchOutcome._(failure: _cancelledFailure());
      if (mode == StreamResolutionMode.staticOnly) return initial;
      if (initial.failure?.fetchStatus != StreamFetchStatus.tlsError) {
        if (apiStep != null || !_canUseWebView || !_stageBlocked(initial, request)) return initial;
        return _captureStagePage(request, responseFormat: responseFormat);
      }
      final code = rejection();
      if (code != null) return _FetchOutcome._(failure: _tlsRejected(request, code));
    }
    (reuse ? StreamBrowserEvent.reuseTls : StreamBrowserEvent.retryTls).report(request.stage);
    return _captureStagePage(request, responseFormat: responseFormat, tlsRetry: true);
  }

  Future<_FetchOutcome> _captureStagePage(
    StreamRuleTransportRequest request, {
    required StreamRuleResponseFormat responseFormat,
    bool tlsRetry = false,
  }) async {
    if (_cancelled || !StreamTlsFallbackState.readOnly(request)) {
      return _FetchOutcome._(failure: _cancelledFailure());
    }
    final timeout = tlsRetry ? _remaining : resolver._webViewTimeout;
    if (timeout <= Duration.zero) return _FetchOutcome._(failure: _failure(StreamRuleResolutionStatus.timeout));
    final capture = await captureStreamRulePage(
      sniffer: resolver._webViewSniffer,
      url: request.uri,
      approvedHosts: tlsRetry ? {request.uri.host} : resolver._approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: request.headers,
      tlsRetry: tlsRetry,
      timeout: timeout,
      cancel: cancel,
      sessionId: nextPageCaptureSessionId(rule),
      onChallengeRequired: resolver._onWebViewChallengeRequired,
    );
    if (_cancelled) return _FetchOutcome._(failure: _cancelledFailure());
    if (tlsRetry) {
      (capture.ok ? StreamBrowserEvent.verified : StreamBrowserEvent.failure(capture.status)).report(request.stage);
    }
    if (capture.ok) return _FetchOutcome._(response: capture.response!, captured: true, tlsRetry: tlsRetry);
    return _FetchOutcome._(
      failure: resolutionFailure(
        capture.status ?? StreamRuleResolutionStatus.transportFailure,
        fetchStatus: capture.fetchStatus ?? (tlsRetry ? StreamFetchStatus.tlsError : null),
        diagnosticCode: capture.diagnosticCode,
      ),
    );
  }

  bool _mayObserve(StreamRuleResolutionResult failure) =>
      switch (failure.status) {
        StreamRuleResolutionStatus.noMedia ||
        StreamRuleResolutionStatus.challengeDetected => true,
        StreamRuleResolutionStatus.parseFailed => rule.requiresWebview,
        StreamRuleResolutionStatus.timeout => false,
        StreamRuleResolutionStatus.httpError => fallbackHttpStatus(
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
      if (fallbackHttpStatus(response.statusCode)) {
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
    if (finalUri != null && !finalUri.hasFragment && StreamRuleUrlGuard.isSafeUri(finalUri)) {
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

  StreamRuleResolutionResult? _validateOutbound(StreamRuleTransportRequest request) {
    final invalid = validateRuleOutbound(request, resolver._approvedHosts, _apiHosts);
    return invalid == null ? null :
        resolutionFailure(StreamRuleResolutionStatus.transportFailure, fetchStatus: invalid);
  }

  Future<_FetchOutcome> _fetch(StreamRuleTransportRequest request) async {
    if (_cancelled) return _FetchOutcome._(failure: _cancelledFailure());
    final limit = resolver._requestTimeout;
    final bounded = rule.preferHttpApi && _canUseWebView && resolver._webViewSniffer is! BudgetedWebViewSniffer;
    final timeout = bounded ? limit - _elapsed.elapsed : limit;
    if (timeout <= Duration.zero) return _FetchOutcome._(failure: _failure(StreamRuleResolutionStatus.timeout));
    final result = await fetchRuleHttp(resolver._transport, request, cancel, timeout);
    return _mapHttpResult(result, request.uri);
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
