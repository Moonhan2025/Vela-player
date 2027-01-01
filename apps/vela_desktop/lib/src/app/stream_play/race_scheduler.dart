import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../media/remote/auth/stream_media_lease.dart';
import '../../media/remote/auth/stream_range_lease.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_rule_resolution.dart';
import '../../quality/windows_proxy_resolver.dart';
import '../stream_discovery/play_models.dart';
import '../stream_next_episode_prefetcher.dart';
import '../stream_open_budget.dart';
import 'open_handoff.dart';
import 'play_models.dart';
import 'probe_coordinator.dart';
import 'site_policy.dart';

final class StreamRace {
  StreamRace(this.request, [this.prepared]) : probes = StreamProbeCoordinator(request) {
    final manual = request.manualRuleId?.trim() ?? '';
    probes.catalog.syncRules(request.ruleSetRevision ?? catalogRulesRevision(request.originalRules));
    for (final rule in request.rules) {
      if (manual.isNotEmpty && rule.document.id != manual) continue;
      final initial = SourceItemRef(
        endpointId: 'stream-rule:${rule.document.id}',
        providerItemId:
            'pending:${streamIdentityDigest('v1|${rule.document.id}|'
            '${request.episode.resolvedSeriesId}|'
            '${request.episode.episodeKey}')}',
        kind: MediaSourceKind.communityExtension,
        seriesCanonicalId: request.episode.resolvedSeriesId,
        episodeKey: request.episode.episodeKey,
      );
      if (_bindings.containsKey(initial.key)) continue;
      final binding = RuleCandidate(request, rule, initial);
      if (prepared?.match.rule == rule) binding.cached = prepared;
      _bindings[initial.key] = binding;
      probes.order.add(binding);
    }
  }

  final StreamPlayRequest request;
  final PreparedStreamEpisode? prepared;
  final StreamProbeCoordinator probes;
  final Map<SourceItemKey, RuleCandidate> _bindings = <SourceItemKey, RuleCandidate>{};
  final List<LeaseOwnership> _leases = <LeaseOwnership>[];
  late final _handoff = StreamPlayHandoff(probes, _leases);

  List<SourceItemRef> _rank() {
    if (probes.order.length > 1) {
      final ranked = prioritizeCatalog(request, probes.catalog, probes.health,
          prepared: prepared?.match.rule, preferred: request.preferredRuleId);
      final index = {for (final (i, rule) in ranked.indexed) rule: i};
      probes.order.sort((a, b) => index[a.rule]!.compareTo(index[b.rule]!));
    }
    return [for (final binding in probes.order) binding.candidate];
  }

  Future<StreamOpenResult> open() async {
    final restore = probes.health.needsLoad;
    final candidates = restore ? [for (final b in probes.order) b.candidate] : _rank();
    final selection = SourceSelectionPolicy(identity: IdentityResolutionEngine(const <IdentityOverride>[]));
    final unloadBarrier = request.awaitUnloadBarrier;
    return openStreamWithBudget(
      lifecycle: request.lifecycle,
      rankedCandidates: restore ? probes.health.load().then((_) => _rank()) : null,
      intent: StreamOpenIntent(
        episode: request.episode,
        candidates: candidates,
        selection: selection,
        automatic: request.automatic,
        isPlaying: request.isPlaying,
      ),
      callbacks: StreamOpenCallbacks(
        elapsedBeforeOpen: request.elapsedBeforeOpen,
        probe: (candidate, control) => _withRoute(candidate, () => _probe(candidate, control)),
        trackHttpSearch: true,
        singleWinner: true,
        immediatePhases: true,
        deferPlayerAttempt: request.deferPlayerAttempt,
        hasRemainingRoad: (c) => _bindings[c.key]!.retry,
        resolve: (candidate, control) => _withRoute(candidate, () => _resolve(candidate, control)),
        open: (candidate, resolved, control) {
          for (final other in probes.order) {
            if (other.candidate.key == candidate.key) continue;
            probes.cancel(other);
            final lease = other.ownership;
            if (lease != null && !lease.transferred) unawaited(lease.release());
          }
          return _handoff.open(candidate, resolved, control);
        },
        onFeedback: request.onFeedback,
        awaitUnloadBarrier: unloadBarrier == null
            ? null
            : (candidate) async {
                await unloadBarrier(probes.finalSourceFor(candidate.key) ?? candidate);
              },
      ),
      config: request.budgetConfig,
    );
  }

  // WebView calls may wait in a shared native queue. Keep the candidate's
  // route across awaits without parsing a session ID or looking up a host.
  Future<T> _withRoute<T>(SourceItemRef source, Future<T> Function() run) {
    final policy = _bindings[source.key]!.addressPolicy;
    return runZoned(run, zoneValues: {StreamAddressPolicy: policy});
  }

  Future<bool> _verify(RuleCandidate b, StreamOpenTaskControl control, String? code) async {
    final policy = b.addressPolicy;
    final route = policy.ruleRoute;
    if (control.cancelled || b.cancel.isCancelled || route == null || !route.current) return false;
    final failure = accessFailures[code];
    if (failure == null) return false;
    StreamRuleRoute.restricted[route.id] = code!;
    control.accessFailure = failure;
    final verify = policy.manualVerification;
    if (verify == null || !canVerifyRoute(interactive: policy.allowInteractiveChallenge,
        manualRuleId: request.manualRuleId, routeId: route.id, attempted: route.verificationAttempted)) {
      return false;
    }
    route.verificationAttempted = true;
    control.pauseForVerification(true);
    try {
      final ok = await Future.any([
        verify(route), b.cancel.whenCancelled.then((_) => false),
      ]).timeout(request.webViewTimeout, onTimeout: () => false);
      if (!ok || !route.current) {
        // Verification rejection also bars fallback roads for this rule.
        probes.cancel(b);
        return false;
      }
      if (control.cancelled || b.cancel.isCancelled) return false;
      control.accessFailure = null;
      route.accessCode = null;
      StreamRuleRoute.restricted.remove(route.id);
      return true;
    } finally {
      control.pauseForVerification(false);
    }
  }

  Future<StreamProbeResult> _probe(SourceItemRef candidate, StreamOpenTaskControl control) async {
    var b = _bindings[candidate.key]!;
    if (b.cancel.isCancelled) {
      final index = probes.order.indexOf(b);
      b.session.closeOwnedOnce();
      b = RuleCandidate(request, b.rule, candidate);
      probes.order[index] = b;
      _bindings[candidate.key] = b;
      probes.matches.remove(candidate.key);
    }
    control.registerClose(() async {
      if (control.timedOut) {
        b.sniffCode = null;
        probes.report(b, false, 'probeTimeout');
      }
      probes.cancel(b);
    });
    final index = probes.order.indexOf(b);
    if (index > 0 && staggerProbe(b.rule, probes.order.first.rule)) {
      // A cached or fast incumbent gets a bounded lease head start. Never
      // queue behind a remote directory lookup or stagger HTTP APIs.
      final previous = probes.order[index - 1];
      await Future.any([previous.admitted.future, b.cancel.whenCancelled]);
      final turn = Completer<void>();
      final timer = Timer(Duration.zero, turn.complete);
      await Future.any([turn.future, b.cancel.whenCancelled]);
      timer.cancel();
      if (previous.issue.isRunning && !previous.issued.isCompleted) {
        await Future.any([previous.issued.future, b.cancel.whenCancelled])
            .timeout(StreamOpenBudgetConfig.webViewRaceDelay, onTimeout: () {});
      }
    }
    if (!b.admitted.isCompleted) b.admitted.complete();
    if (control.cancelled || b.cancel.isCancelled) {
      return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
    }
    b.directory = control;
    b.watch.start();
    probes.announce(b, '目录');
    StreamProbeResult result;
    StreamRulePageCaptureResult? capture;
    try {
      final route = b.addressPolicy.ruleRoute;
      if (route != null && route.requiresProxy) {
        await route.resolve();
        if (control.cancelled || b.cancel.isCancelled) {
          return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
        }
      }
      Future<StreamEpisodeProbeOutcome> discover() => discoverCatalog(
              probes.probeFor(b),
              b.rule,
              b.cancel,
              probes.catalog,
              control: control,
              onSource: b.directories.add,
              tls: b.tls,
              onHit: (hit) => b.catalogHit = hit,
            );
      var outcome = b.cached == null ? await discover() : StreamEpisodeProbeOutcome.matched(b.cached!.match);
      if (outcome.match == null) {
        final failure = b.catalogSource?.accessCapture ?? outcome.captureFailure;
        final code = failure?.diagnosticCode ?? b.catalogSource?.accessCode ?? route?.accessCode;
        if (await _verify(b, control, code?.split(':').first)) outcome = await discover();
      }
      if (control.cancelled || b.cancel.isCancelled) {
        return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
      }
      b.match = outcome.match;
      final match = b.match;
      if (match != null) {
        _bindHistory(b, match);
        if (_manualRoad && match.fallbackChapterSelections.isNotEmpty) {
          // A preheated automatic directory may still list alternatives.
          // Strip them before output failure can schedule another open.
          b.match = probes.probeFor(b).selectRoad(match, match.chapterSelection, remainingRoads: const []);
        } else if (match.fallbackChapterSelections.isNotEmpty) {
          final last = probes.catalog.winner(probes.workKey);
          final sticky = last != null && last.ruleId == b.rule.document.id &&
              last.revision == catalogRuleRevision(b.rule) && last.workUrl == match.selectedItem.url;
          final roads = [match.chapterSelection, ...match.fallbackChapterSelections];
          final costs = <StreamRuleChapterSelection, int>{};
          for (final selection in roads) {
            final chapter = match.chapterRoads[selection.roadIndex].episodes[selection.episodeIndex];
            final uri = chapter.url;
            costs[selection] = b.roadCost(
              selection.roadIndex,
              direct: (selection == match.chapterSelection && b.cached?.lease.isValid == true) ||
                  (uri != null && directMediaHint(uri, excludedMediaUrls: const {}) != null),
              preferred: sticky && selection.roadIndex == last.roadIndex,
            );
          }
          final ranked = roads.toList()..sort((a, b) {
            final order = costs[a]!.compareTo(costs[b]!);
            return order != 0 ? order : roads.indexOf(a).compareTo(roads.indexOf(b));
          });
          // A speculative grant belongs only to its selected road.
          if (ranked.first != match.chapterSelection) b.cached = null;
          b.match = probes.probeFor(b).selectRoad(match, ranked.first, remainingRoads: ranked.skip(1).toList());
        }
      }
      result = outcome.probe;
      capture = outcome.captureFailure;
    } catch (_) {
      result = const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport);
    }
    final accessFailure = control.accessFailure;
    if (b.match == null && accessFailure != null) {
      result = StreamProbeResult.shard(accessFailure);
      capture = b.catalogSource?.accessCapture;
    }
    b.sniffCode = capture?.diagnosticCode;
    if (b.match != null) {
      probes.matches[candidate.key] = b.match!;
      request.onProbeMatch?.call(b.match!);
    } else if (!control.cancelled) {
      final diagnostic = capture?.diagnosticCode;
      if (capture != null && diagnostic != null) {
        control.recordProbeFailure(result.shardFailure ?? StreamOpenShardFailure.probeTransport,
            diagnostic, resolutionFailureHint(capture.status!, diagnosticCode: diagnostic),
            streamIframeDepth(diagnostic));
      }
      probes.report(b, false, diagnostic ?? result.businessFailure?.name ?? result.shardFailure?.name);
    }
    return result;
  }

  bool get _manualRoad => request.manualRoadIndex != null || (request.manualRoadName?.trim().isNotEmpty ?? false);

  void _bindHistory(RuleCandidate b, StreamEpisodeProbeMatch match) {
    final work = streamIdentityDigest(match.selectedItem.url?.toString() ?? match.selectedItem.name);
    b.bindHistory(probes.catalog, '${probes.workKey}/${catalogRuleRevision(b.rule)}/$work', request.clock);
  }

  Future<AcquiredStreamPlay> _acquire(RuleCandidate b) async {
    final match = b.match!;
    final roads = [match.chapterSelection, if (!_manualRoad) ...match.fallbackChapterSelections];
    final control = b.resolution!;
    // Scoped to this road loop. Only native navigation evidence can exclude
    // a page, never timeouts, a missing media tag or a lease rejection.
    final failedPages = <String>{};
    Never finishFailure() {
      final failure = control.roadFailure;
      if (failure == null) throw const ResolveFailure(StreamRuleResolutionStatus.noMedia);
      b.sniffCode = failure.code;
      probes.report(b, false, failure.code);
      throw failure.error;
    }

    Future<AcquiredStreamPlay?> tryRoad(
      StreamRuleChapterSelection selection,
      StreamRequestCancellation cancellation,
    ) async {
      request.onRoadStart?.call(selection.roadIndex);
      // Scope newly observed access evidence to this road. Earlier verdicts
      // survive only in the ranked record, never on the next road's result.
      control.accessFailure = null;
      b.addressPolicy.ruleRoute?.accessCode = null;
      // Each road gets one discovery and at most one recovery with the
      // failed grants excluded. A stale cache entry is consumed only once.
      var recovered = false;
      final cached = b.cached;
      final prepared = cached != null && cached.lease.isValid && selection == match.chapterSelection ? cached.result : null;
      StreamResolutionMode? mode = prepared == null ? StreamResolutionMode.automatic : StreamResolutionMode.staticOnly;
      while (mode != null && !cancellation.isCancelled) {
        if (!await control.resumeStaticResolution() || cancellation.isCancelled) break;
        final route = resolutionRoute(b.rule, mode, hasBrowser: request.webViewSniffer != null);
        if (route.announceStatic) probes.announce(b, '静态解析');
        b.fastPath = route.fastPath;
        if (mode != StreamResolutionMode.staticOnly) b.sniff.start();
        final result = mode == StreamResolutionMode.staticOnly
            ? prepared!
            : await resolveStreamSelection(
                probes.probeFor(b),
                b,
                match,
                selection,
                cancellation,
                mode: mode,
                onPhase: request.onResolutionPhase,
                failedPages: failedPages,
                excluded: b.failedMedia.map((uri) => uri.toString()).toSet(),
              );
        if (cancellation.isCancelled) return null;
        b.sniff.stop();
        b.sniffCode = result.diagnosticCode ?? b.sniffCode;
        if (result.lease != null) {
          if (!await b.resolution!.resumeStaticResolution()) break;
          if (cancellation.isCancelled) break;
        }
        final primary = result.lease?.consume().grant;
        if (primary == null) {
          final code = result.diagnosticCode ?? result.status.name;
          final access = resolutionAccess(result, b.addressPolicy.ruleRoute?.accessCode);
          if (code.split(':').first != 'challenge_window_closed' && await _verify(b, control, access)) {
            mode = StreamResolutionMode.automatic;
            continue;
          }
          final shard = roadFailure(result.status, code, access);
          final challenge = shard == StreamOpenShardFailure.challengeRequired;
          final depth = streamIframeDepth(code);
          control.recordRoadFailure((
            roadIndex: selection.roadIndex, code: code, iframeDepth: depth, shard: shard,
            error: ResolveFailure(result.status, hint: resolutionFailureHint(
              result.status, diagnosticCode: code, iframeDepth: depth, episodeNumber: request.work.episodeNumber,
            )),
          ));
          if (challenge || result.status == StreamRuleResolutionStatus.cancelled) finishFailure();
          break;
        }
        for (final grant in primary.candidates) {
          if (cancellation.isCancelled) break;
          if (b.failedMedia.contains(grant.mediaUri)) continue;
          probes.announce(b, '代理租约');
          b.issue..reset()..start();
          try {
            final factory = request.leaseFactory;
            final route = b.addressPolicy.ruleRoute;
            final mediaPolicy = route == null ? b.addressPolicy : b.addressPolicy.forRule(route, mediaLease: true);
            final issued = factory == null
                ? await _defaultLeaseFactory(
                    grant,
                    transport: b.session.transport,
                    addressPolicy: mediaPolicy,
                    cancellation: cancellation,
                    resolveProxyForTesting: request.resolveProxyForTesting,
                  )
                : await factory(
                    grant,
                    transport: b.session.transport,
                    addressPolicy: mediaPolicy,
                    cancellation: cancellation,
                  );
            final ownership = LeaseOwnership(issued, onTransferredReleased: b.session.closeOwnedOnce,
                mediaRoute: mediaPolicy.mediaRoute);
            if (cancellation.isCancelled) {
              await ownership.release();
              break;
            }
            _leases.add(ownership);
            b.headerCacheHit = issued.headerCacheHit;
            b.media = grant.mediaUri;
            b.ownership = ownership;
            final selected = probes.probeFor(b).selectRoad(match, selection);
            b.match = selected;
            probes.matches[b.candidate.key] = selected;
            return (match: selected, binding: b, grant: grant, issued: issued, ownership: ownership);
          } catch (error) {
            if (cancellation.isCancelled) return null;
            b.failedMedia.add(grant.mediaUri);
            control.recordRoadFailure((
              roadIndex: selection.roadIndex, code: leaseFailureCode(error), iframeDepth: null,
              shard: StreamOpenShardFailure.leaseTransport,
              error: ResolveFailure(StreamRuleResolutionStatus.transportFailure,
                  hint: leaseFailureHint(error), leaseFailed: true),
            ));
          } finally {
            if (!cancellation.isCancelled) {
              b.issue.stop();
              if (!b.issued.isCompleted) b.issued.complete();
            }
          }
        }
        mode = recovered ? null : result.afterLeaseRejection;
        recovered = true;
      }
      return null;
    }

    // Only split roads need to sample the installed resolve deadline.
    if (roads.length > 1 && !await control.resumeStaticResolution()) {
      throw const ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    for (final (index, selection) in roads.indexed) {
      final cancellation = StreamRequestCancellation();
      final detach = b.cancel.addListener(cancellation.cancel);
      var acquired = false;
      try {
        final win = await control.runRoad<AcquiredStreamPlay>(
          remainingRoads: roads.length - index,
          manual: _manualRoad,
          cancel: cancellation.cancel,
          run: () => tryRoad(selection, cancellation),
        );
        if (win != null) {
          acquired = true;
          return win;
        }
        if (b.cancel.isCancelled || control.cancelled) throw const ResolveFailure(StreamRuleResolutionStatus.cancelled);
        if (cancellation.isCancelled) {
          control.recordRoadFailure((
            roadIndex: selection.roadIndex, code: 'webview_timeout', iframeDepth: null,
            shard: StreamOpenShardFailure.resolveTimeout,
            error: const ResolveFailure(StreamRuleResolutionStatus.timeout, hint: '嗅探超时'),
          ));
        }
        b.coolRoad(selection.roadIndex);
      } finally {
        if (!acquired) {
          detach();
          cancellation.cancel();
          b.sniff.stop();
          b.issue.stop();
        }
      }
    }
    finishFailure();
  }

  Future<StreamResolvedRequest> _resolve(SourceItemRef candidate, StreamOpenTaskControl control) async {
    var b = _bindings[candidate.key]!;
    if (b.cancel.isCancelled) {
      final old = b;
      final match = old.match;
      if (match == null || control.cancelled) throw const ResolveFailure(StreamRuleResolutionStatus.cancelled);
      old.session.closeOwnedOnce();
      b = RuleCandidate(request, old.rule, candidate)
        ..match = match
        ..catalogHit = old.catalogHit
        ..directories.addAll(old.directories);
      _bindHistory(b, match);
      b.failedMedia.addAll(old.failedMedia);
      b.copyInPlaceRetriesFrom(old);
      b.watch.start();
      b.admitted.complete();
      probes.order[probes.order.indexOf(old)] = b;
      _bindings[candidate.key] = b;
    }
    b.retry = false;
    b.resolution = control;
    control.registerClose(() async {
      if (control.timedOut) {
        final code = control.timeoutRoad?.code ?? control.accessFailure?.name ?? 'resolveTimeout';
        b.sniffCode = code;
        probes.report(b, false, code);
      }
      probes.cancel(b);
      final lease = b.ownership;
      if (lease != null && !lease.transferred) await lease.release();
    });
    try {
      final win = await _acquire(b);
      probes.announce(b, '准备播放');
      return await _handoff.prepare(candidate, win);
    } catch (_) {
      if (!control.cancelled) probes.report(b, false, 'resolve_error');
      rethrow;
    }
  }

  Future<void> releaseUntransferred() async {
    final pending = _leases.where((ownership) => !ownership.transferred).toList(growable: false);
    for (final ownership in pending) {
      await ownership.release();
    }
    _leases.clear();
  }

  void closeUntransferredOwnedTransports() {
    for (final binding in probes.order) {
      if (!binding.session.hasTransferredLease) {
        binding.session.closeOwnedOnce();
      }
    }
  }
}

Future<StreamPlayIssuedLease> _defaultLeaseFactory(
  StreamMediaLeaseGrant grant, {
  required StreamTransport transport,
  required StreamAddressPolicy addressPolicy,
  required StreamRequestCancellation cancellation,
  Future<ResolvedProxy> Function()? resolveProxyForTesting,
}) async {
  final policy = leaseHostPolicy(addressPolicy, grant.mediaUri);
  final mediaTransport = StreamTransport(
    allowedHosts: policy == StreamTransportHostPolicy.publicHttpsMediaOnly ? const <String>{} : <String>{grant.mediaUri.host},
    addressPolicy: addressPolicy,
    hostPolicy: policy,
    resolveProxyForTesting: resolveProxyForTesting,
  );
  StreamRangeLeaseManager? rangeManager;
  try {
    switch (grant.kind) {
      case StreamMediaKind.hls:
        final lease = await StreamMediaLease.start(
          transport: mediaTransport,
          sourceUri: grant.mediaUri,
          headers: grant.headers,
          cancellation: cancellation,
        );
        return StreamPlayIssuedLease(
          uri: lease.manifestUri,
          headerCacheHit: lease.headerCacheHit,
          release: () async {
            try {
              await lease.release();
            } finally {
              mediaTransport.close();
            }
          },
        );
      case StreamMediaKind.mp4:
        final manager = StreamRangeLeaseManager(transport: mediaTransport, addressPolicy: addressPolicy);
        rangeManager = manager;
        final lease = await manager.open(sourceUri: grant.mediaUri, headers: grant.headers, cancellation: cancellation);
        final strongEtag = lease.validatedStrongEtag;
        final evidence = strongEtag == null
            ? null
            : StreamPlayAssetEvidence(
                strongEtag: strongEtag,
                etagOrigin: grant.mediaUri.origin,
                etagResourcePath: grant.mediaUri.path,
              );
        return StreamPlayIssuedLease(
          uri: lease.uri,
          headerCacheHit: lease.headerCacheHit,
          evidence: evidence,
          release: () async {
            try {
              await lease.release();
            } finally {
              try {
                await manager.close();
              } finally {
                mediaTransport.close();
              }
            }
          },
        );
    }
  } catch (_) {
    final managerToClose = rangeManager;
    if (managerToClose != null) {
      try {
        await managerToClose.close();
      } catch (_) {}
    }
    mediaTransport.close();
    rethrow;
  }
}
