part of '../stream_rule_resolution.dart';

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
  List<WebViewSniffResult> _alternatives = const [];
  final StreamResolutionMode mode;
  final StreamResolutionTrace? onPhase;
  final StreamRuleSearchItem? preloadedWorkItem;
  final List<StreamRuleChapterRoad>? preloadedChapterRoads;

  bool get _cancelled => cancel.isCancelled;

  bool get _canUseWebView =>
      mode != StreamResolutionMode.staticOnly && resolver._webViewSniffer != null;

  StreamRuleResolutionResult _cancelledFailure() => resolver._failure(
    StreamRuleResolutionStatus.cancelled,
    fetchStatus: StreamFetchStatus.cancelled,
  );

  StreamRuleResolutionResult _failure(StreamRuleResolutionStatus status) =>
      resolver._failure(status);

  Future<StreamRuleResolutionResult> execute() async {
    final adapter = resolver._adapter;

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
        return _ruleError(error);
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
      final searchStatusFailure = _checkHttpStatus(searchResponse.statusCode);
      if (searchStatusFailure != null) return searchStatusFailure;
      if (_cancelled) return _cancelledFailure();

      var searchItems = <StreamRuleSearchItem>[];
      try {
        searchItems = adapter.parseSearchResponse(
          rule,
          _ruleParserResponse(searchResponse),
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (searchItems.isEmpty &&
          _canUseWebView &&
          rule.requiresWebview &&
          searchRequest.method == 'GET') {
        final captured = await _captureStagePage(
          searchRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.search]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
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
            return _ruleError(error);
          } catch (_) {
            return _failure(StreamRuleResolutionStatus.parseFailed);
          }
        } else if (capturedResponse != null) {
          return _checkHttpStatus(capturedResponse.statusCode)!;
        }
      }
      if (searchItems.isEmpty) {
        return _failure(StreamRuleResolutionStatus.noWorkMatch);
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

    final preloadedRoads = preloadedChapterRoads;
    var roads = <StreamRuleChapterRoad>[];
    if (preloadedRoads != null && preloadedRoads.isNotEmpty) {
      roads = preloadedRoads;
    } else {
      final StreamRuleTransportRequest chapterRequest;
      try {
        chapterRequest = adapter.buildChapterRequest(
          rule,
          source: selected.source,
          detailUrl: selected.url,
          keyword: keyword,
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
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
      final chapterStatusFailure = _checkHttpStatus(chapterResponse.statusCode);
      if (chapterStatusFailure != null) return chapterStatusFailure;
      if (_cancelled) return _cancelledFailure();

      try {
        roads = adapter.parseChapterRoadsResponse(
          rule,
          _ruleParserResponse(chapterResponse),
        );
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
      if (_cancelled) return _cancelledFailure();
      if (roads.isEmpty &&
          _canUseWebView &&
          rule.requiresWebview &&
          chapterRequest.method == 'GET') {
        final captured = await _captureStagePage(
          chapterRequest,
          responseFormat:
              rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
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
            return _ruleError(error);
          } catch (_) {
            return _failure(StreamRuleResolutionStatus.parseFailed);
          }
        } else if (capturedResponse != null) {
          return _checkHttpStatus(capturedResponse.statusCode)!;
        }
      }
    }
    if (roads.isEmpty) {
      return _failure(StreamRuleResolutionStatus.noChapters);
    }
    if (chapterSelection.roadIndex < 0 ||
        chapterSelection.episodeIndex < 0 ||
        chapterSelection.roadIndex >= roads.length) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final road = roads[chapterSelection.roadIndex];
    if (chapterSelection.episodeIndex >= road.episodes.length) {
      return _failure(StreamRuleResolutionStatus.invalidSelection);
    }
    final chapter = road.episodes[chapterSelection.episodeIndex];

    final playStage = rule.stages[StreamRuleStageKind.play];
    final chapterStage = rule.stages[StreamRuleStageKind.chapter];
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
          pageRequest = adapter.buildRequest(
            rule,
            StreamRuleStageKind.play,
            _playVariables(selected, road, chapter),
          );
        }
      } on StreamRuleFormatException catch (error) {
        return _ruleError(error);
      } catch (_) {
        return _failure(StreamRuleResolutionStatus.parseFailed);
      }
    } else {
      final layout = chapterStage?.chapterConfig?.layout;
      final pageFromChapterUrl =
          layout == null ||
          layout == StreamRuleChapterLayout.itemList ||
          layout == StreamRuleChapterLayout.xpathRoads;
      if (!pageFromChapterUrl || chapter.url == null) {
        return _failure(StreamRuleResolutionStatus.invalidRule);
      }
      pageRequest = StreamRuleTransportRequest(
        stage: StreamRuleStageKind.play,
        format: StreamRuleRequestFormat.xpath,
        method: 'GET',
        uri: chapter.url!,
        headers: Map<String, String>.unmodifiable(
          chapterStage?.headers ??
              rule.stages[StreamRuleStageKind.search]?.headers ??
              const <String, String>{},
        ),
      );
    }

    // Validate even browser-only retries. A POST or policy rejection must
    // never be replayed as an unrestricted GET.
    final invalid = _validateOutbound(pageRequest);
    if (invalid != null) return invalid;
    StreamRuleTransportResponse? pageResponse;
    _MediaCandidate? media;
    var mediaHeaders = _mediaGrantHeaders();

    Future<StreamRuleResolutionResult?> staticPage() async {
      final outcome = await _fetch(pageRequest);
      if (!outcome.ok) return outcome.failure!;
      pageResponse = outcome.response!;
      final httpError = _checkHttpStatus(pageResponse!.statusCode);
      if (httpError != null) return httpError;
      if (_cancelled) return _cancelledFailure();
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
          return _ruleError(error);
        } catch (_) {
          return _failure(StreamRuleResolutionStatus.parseFailed);
        }
        if (lines.isNotEmpty) {
          final baseUri = _mediaBaseUri(pageBody, pageRequest.uri);
          if (baseUri == null) {
            return _failure(StreamRuleResolutionStatus.unsafeMedia);
          } else {
            for (final line in lines) {
              final validation = _validateMediaUri(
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
          return resolver._failure(
            StreamRuleResolutionStatus.transportFailure,
            fetchStatus: StreamFetchStatus.responseTooLarge,
          );
        }
        final challenge = _looksLikeChallenge(
          pageBody.headers,
          pageBody.bodyText,
        );
        if (challenge) {
          return resolver._failure(
            StreamRuleResolutionStatus.challengeDetected,
            diagnosticCode: 'challenge_detected',
          );
        }
        final staticTags = _extractStaticMediaTags(pageBody.bodyText);
        final direct = adapter.preferDirectMedia
            ? adapter.directMediaUri(pageBody, baseUri: pageRequest.uri)
            : null;
        final tags = [
          if (direct != null) _StaticMediaTag(src: direct.toString()),
          ...staticTags,
          ..._extractInlinePlayerMediaUrls(pageBody.bodyText),
        ];
        if (tags.isNotEmpty) {
          final baseUri = _mediaBaseUri(pageBody, pageRequest.uri);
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
              final validation = _validateMediaUri(
                tag.src,
                baseUri: baseUri,
                declaredType: tag.type,
              );
              if (validation.candidate != null) {
                final candidate = validation.candidate!;
                if (media == null) {
                  media = candidate;
                } else if (candidate.uri != media!.uri &&
                    !_alternatives.any((e) => e.mediaUri == candidate.uri)) {
                  _alternatives = [
                    ..._alternatives,
                    WebViewSniffResult.found(
                      mediaUrl: candidate.uri.toString(),
                      mediaKind: candidate.kind,
                      headers: mediaHeaders,
                    ),
                  ];
                  if (_alternatives.length >= 11) break;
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

    final replayable = _canUseWebView && pageRequest.method == 'GET';
    if (mode == StreamResolutionMode.browserRecovery && !replayable) {
      return _failure(StreamRuleResolutionStatus.noMedia);
    }
    if (mode != StreamResolutionMode.browserRecovery) {
      final failure = await staticPage();
      onPhase?.call(
        StreamResolutionPhase.staticPage,
        failure?.status ?? StreamRuleResolutionStatus.ok,
        failure?.httpStatusCode ?? pageResponse?.statusCode,
        failure?.fetchStatus,
        failure?.diagnosticCode,
      );
      if (failure != null && (!replayable || !_mayObserve(failure))) {
        return failure;
      }
    }
    if (_cancelled) return _cancelledFailure();
    if (media == null) {
      final sniffed = await _sniffWebView(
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
    final lease = StreamRuleMediaLease._(
      mediaUri: candidate.uri,
      alternatives: List.unmodifiable(_alternatives),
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
    );
    return StreamRuleResolutionResult._(
      status: StreamRuleResolutionStatus.ok,
      safeMessage: StreamRuleResolutionStatus.ok.safeMessage,
      lease: lease,
      afterLeaseRejection: switch (mode) {
        StreamResolutionMode.staticOnly => StreamResolutionMode.automatic,
        StreamResolutionMode.automatic when replayable && rule.requiresWebview =>
          StreamResolutionMode.browserRecovery,
        _ => null,
      },
    );
  }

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
    if (capture.ok) return _FetchOutcome._(response: capture.response!);
    return _FetchOutcome._(
      failure: resolver._failure(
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
      return _looksLikeChallenge(response.headers, response.bodyText);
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

  Future<_WebViewSniffOutcome> _sniffWebView(Uri pageUri) async {
    if (_cancelled) {
      return _WebViewSniffOutcome.failure(_cancelledFailure());
    }
    final sniffer = resolver._webViewSniffer!;
    final sessionId = resolver._nextWebViewSessionId(rule);
    final request = WebViewSniffRequest(
      sessionId: sessionId,
      url: pageUri,
      excludedUrls: excludedMediaUrls,
      headers: _mediaGrantHeaders(),
      timeoutMs: resolver._webViewTimeout.inMilliseconds,
      interactiveChallengeAllowed: true,
    );
    final completer = Completer<_WebViewSniffOutcome>();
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

    void completeWith(_WebViewSniffOutcome outcome) {
      if (completer.isCompleted) return;
      disposeListeners();
      completer.complete(outcome);
    }

    challengeSubscription = sniffer.challengeRequired.listen((event) {
      if (event.sessionId != sessionId || completer.isCompleted) return;
      final callback = resolver._onWebViewChallengeRequired;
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
        _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
            diagnosticCode: 'challenge_window_closed',
          ),
        ),
      );
    }, onError: (Object _) {});
    if (sniffer is! BudgetedWebViewSniffer) {
      timeoutTimer = Timer(resolver._webViewTimeout, () {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(
          _WebViewSniffOutcome.failure(
            resolver._failure(
              StreamRuleResolutionStatus.timeout,
              fetchStatus: StreamFetchStatus.timeout,
              diagnosticCode: 'webview_timeout',
            ),
          ),
        );
      });
    }
    unawaited(
      cancel.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(_WebViewSniffOutcome.failure(_cancelledFailure()));
      }),
    );
    unawaited(() async {
      try {
        final result = await sniffer.sniff(request);
        if (completer.isCompleted) return;
        if (_cancelled) {
          cancelRemote();
          completeWith(_WebViewSniffOutcome.failure(_cancelledFailure()));
          return;
        }
        final outcome = _mapSniffResult(result, pageUri);
        if (!outcome.ok) cancelRemote();
        completeWith(outcome);
      } catch (_) {
        if (completer.isCompleted) return;
        cancelRemote();
        completeWith(
          _WebViewSniffOutcome.failure(
            resolver._failure(
              StreamRuleResolutionStatus.browserFailure,
              diagnosticCode: 'webview_sniff_failed',
            ),
          ),
        );
      }
    }());
    return completer.future;
  }

  _WebViewSniffOutcome _mapSniffResult(WebViewSniffResult result, Uri pageUri) {
    if (result.found) {
      final choices = <WebViewSniffResult>[];
      var unsafe = false;
      for (final option in [result, ...result.alternatives.take(11)]) {
        final raw = option.mediaUrl;
        final kind = option.mediaKind;
        if (raw == null || kind == null) continue;
        final validation = _validateMediaUri(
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
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            unsafe
                ? StreamRuleResolutionStatus.unsafeMedia
                : StreamRuleResolutionStatus.noMedia,
            diagnosticCode: 'webview_invalid_media_url',
          ),
        );
      }
      _alternatives = List.unmodifiable(choices.skip(1));
      final first = choices.first;
      return _WebViewSniffOutcome.success(
        _MediaCandidate(uri: first.mediaUri!, kind: first.mediaKind!),
        first.headers,
      );
    }
    final code = result.errorCode ?? 'no_media';
    switch (code) {
      case 'cancelled':
        return _WebViewSniffOutcome.failure(_cancelledFailure());
      case 'timeout':
        final depth = result.iframeDepth;
        final timeoutCode = depth != null && depth > 0
            ? 'webview_timeout:iframe:$depth'
            : 'webview_timeout';
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.timeout,
            fetchStatus: StreamFetchStatus.timeout,
            diagnosticCode: timeoutCode,
          ),
        );
      case 'challenge_detected':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.challengeDetected,
            diagnosticCode: 'challenge_detected',
          ),
        );
      case 'site_blocked':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.siteBlocked,
            diagnosticCode: 'site_blocked',
          ),
        );
      case 'challenge_window_closed':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.cancelled,
            fetchStatus: StreamFetchStatus.cancelled,
            diagnosticCode: 'challenge_window_closed',
          ),
        );
      case kWebViewRuntimeMissingErrorCode:
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: kWebViewRuntimeMissingErrorCode,
          ),
        );
      case 'no_media':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.noMedia,
            diagnosticCode: 'webview_no_media',
          ),
        );
      case 'invalid_media_url':
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.unsafeMedia,
            diagnosticCode: 'webview_invalid_media_url',
          ),
        );
      default:
        return _WebViewSniffOutcome.failure(
          resolver._failure(
            StreamRuleResolutionStatus.browserFailure,
            diagnosticCode: code,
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
    final merged = Map<String, String>.from(_mediaGrantHeaders());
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

  Map<String, String> _mediaGrantHeaders() {
    String? referer;
    String? userAgent;
    for (final stage in rule.stages.values) {
      for (final entry in stage.headers.entries) {
        final lower = entry.key.toLowerCase();
        if (lower == 'referer' && referer == null) referer = entry.value;
        if (lower == 'user-agent' && userAgent == null) userAgent = entry.value;
      }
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

  Map<String, String> _playVariables(
    StreamRuleSearchItem selected,
    StreamRuleChapterRoad road,
    StreamRuleChapter chapter,
  ) {
    final chapterUrl = chapter.url?.toString() ?? chapter.rawUrl ?? '';
    final rawUrl = chapter.rawUrl ?? chapterUrl;
    return <String, String>{
      'source': selected.source ?? selected.id ?? '',
      'url': chapterUrl,
      'detailUrl': chapterUrl,
      'chapterUrl': chapterUrl,
      'chapterPath': chapter.url?.path ?? '',
      'episodeUrl': rawUrl,
      'roadNumber': '${road.number}',
      'roadIndex': '${road.index}',
    };
  }

  StreamRuleResolutionResult _ruleError(StreamRuleFormatException error) {
    final code = error.code;
    final status = switch (code) {
      'challenge_detected' => StreamRuleResolutionStatus.challengeDetected,
      'http_status' => StreamRuleResolutionStatus.httpError,
      'stage_not_compiled' => StreamRuleResolutionStatus.invalidRule,
      _ => StreamRuleResolutionStatus.parseFailed,
    };
    return resolver._failure(status, diagnosticCode: code);
  }

  StreamRuleResolutionResult? _checkHttpStatus(int statusCode) {
    if (statusCode >= 200 && statusCode < 300) return null;
    return resolver._failure(
      StreamRuleResolutionStatus.httpError,
      httpStatusCode: statusCode,
    );
  }

  StreamRuleResolutionResult? _validateOutbound(
    StreamRuleTransportRequest request,
  ) {
    if (request.method != 'GET' && request.method != 'POST') {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final uri = request.uri;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.schemeNotAllowed,
      );
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri) ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.invalidRequest,
      );
    }
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !resolver._approvedHosts.contains(host)) {
      return resolver._failure(
        StreamRuleResolutionStatus.transportFailure,
        fetchStatus: StreamFetchStatus.hostNotAllowed,
      );
    }
    for (final entry in request.headers.entries) {
      try {
        StreamRuleSafety.validateHeader(entry.key, entry.value);
      } on StreamRuleFormatException {
        return resolver._failure(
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
          failure: resolver._failure(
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
        completer.complete(_mapHttpResult(result));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          _FetchOutcome._(
            failure: resolver._failure(
              StreamRuleResolutionStatus.transportFailure,
              fetchStatus: StreamFetchStatus.protocolError,
            ),
          ),
        );
      },
    );
    return completer.future;
  }

  _FetchOutcome _mapHttpResult(StreamRuleHttpResult result) {
    final response = result.response;
    if (result.ok && response != null) {
      final uri = response.finalUri;
      if (uri != null &&
          (!StreamRuleUrlGuard.isSafeUri(uri) ||
              uri.hasFragment ||
              uri.userInfo.isNotEmpty ||
              !{'http', 'https'}.contains(uri.scheme) ||
              !resolver._approvedHosts.contains(uri.host.toLowerCase()))) {
        return _FetchOutcome._(
          failure: resolver._failure(
            StreamRuleResolutionStatus.unsafeMedia,
            fetchStatus: StreamFetchStatus.blockedRedirect,
          ),
        );
      }
      return _FetchOutcome._(response: response);
    }
    final fetchStatus = result.status;
    final status = switch (fetchStatus) {
      StreamFetchStatus.cancelled => StreamRuleResolutionStatus.cancelled,
      StreamFetchStatus.timeout => StreamRuleResolutionStatus.timeout,
      StreamFetchStatus.httpError => StreamRuleResolutionStatus.httpError,
      _ => StreamRuleResolutionStatus.transportFailure,
    };
    return _FetchOutcome._(
      failure: resolver._failure(
        status,
        fetchStatus: fetchStatus,
        httpStatusCode: result.statusCode,
      ),
    );
  }

  bool _isApprovedUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (uri.hasFragment || uri.userInfo.isNotEmpty) return false;
    if (!StreamRuleUrlGuard.isSafeUri(uri)) return false;
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !resolver._approvedHosts.contains(host)) {
      return false;
    }
    final raw = uri.toString();
    if (StreamRuleSafety.containsSecretValue(raw) ||
        StreamRuleSafety.containsDangerousValue(raw)) {
      return false;
    }
    return true;
  }

  bool _isPublicMediaUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') ||
        host == 'localhost' ||
        host.endsWith('.localhost')) {
      return false;
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (!StreamAddressPolicy.isPublicAddress(literal)) return false;
    } else {
      if (host.contains(':')) return false;
      final label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
      if (host.length > 253 ||
          host.split('.').any((part) => !label.hasMatch(part))) {
        return false;
      }
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri)) return false;
    final raw = uri.toString();
    if (StreamRuleSafety.containsSecretValue(raw.split("?").first) ||
        StreamRuleSafety.containsDangerousValue(raw)) {
      return false;
    }
    return true;
  }

  Uri? _mediaBaseUri(StreamRuleTransportResponse response, Uri requestUri) {
    final finalUri = response.finalUri;
    if (finalUri != null) {
      return _isApprovedUri(finalUri) ? finalUri : null;
    }
    return _isApprovedUri(requestUri) ? requestUri : null;
  }

  _MediaValidation _validateMediaUri(
    String raw, {
    required Uri baseUri,
    required String? declaredType,
    bool allowMismatchedExtension = false,
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const _MediaValidation.unsafe();
    final Uri resolved;
    try {
      resolved = StreamRuleUrlGuard.resolveMediaUrl(trimmed, baseUri: baseUri);
    } on StreamRuleFormatException {
      return const _MediaValidation.unsafe();
    }
    if (excludedMediaUrls.contains(resolved.toString())) {
      return const _MediaValidation.unsupported();
    }
    if (!_isPublicMediaUri(resolved)) {
      return const _MediaValidation.unsafe();
    }
    final kind = _mediaKindFor(
      resolved,
      declaredType,
      allowMismatchedExtension: allowMismatchedExtension,
    );
    if (kind == null) return const _MediaValidation.unsupported();
    return _MediaValidation.valid(_MediaCandidate(uri: resolved, kind: kind));
  }
}
